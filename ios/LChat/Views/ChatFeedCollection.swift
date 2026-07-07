import LChatCore
import SwiftUI
import UIKit

// 🤖 The UIKit feed container (the ThreadListCollection pattern, applied to the
// chat stream). Why UIKit: the hitch log showed SwiftUI's ScrollView running
// the feed at 60Hz on a 120Hz screen, stalling ~125ms on scrollTo-at-open
// (layout of everything between the estimated position and the bottom in one
// transaction) and 70-90ms materialising rows mid-scroll with no cell reuse.
// A UICollectionView gives cell reuse, honest self-sizing, ProMotion, exact
// contentOffset control (bottom-pinning with no sentinel/settle machinery,
// prepend anchoring by height delta) and UIKit's interactive keyboard. The
// cells still host the SHARED SwiftUI MessageBubble via UIHostingConfiguration
// — the container changed, not the visuals.

// Per-gesture UI state the visible cells observe (a class, so drags don't
// re-render the whole screen — only the cells that watch it).
@MainActor
final class FeedUIState: ObservableObject {
    @Published var timesReveal: CGFloat = 0
    @Published var replyDrag: [Int64: CGFloat] = [:]
    @Published var videoDownload: (id: String, progress: Double)?
    @Published var typingLabel: String??  // nil = hidden; .some(nil) = bubble, no label (DM)
    var replyArmed = false
    static let timesGutter: CGFloat = 48
}

// Everything a row needs from the screen/model — plain closures, captured once.
struct FeedRowContext {
    let isGroup: Bool
    let canEdit: (ChatFeedModel.Message) -> Bool
    let blobSource: (Attachment) -> AvatarSource?
    let onImageTap: (Attachment, PlatformImage, CGRect) -> Void
    let onVideoTap: (Attachment) -> Void
    let onReply: (ChatFeedModel.Message) -> Void
    let onEdit: (ChatFeedModel.Message) -> Void
    let onDelete: (Int64) -> Void
    let onReact: (Int64, String) -> Void
    let unfurl: (URL) async -> LinkPreview?
    let peekUnfurl: (URL) -> LinkPreview??
    let onJump: (Int64) -> Void
}

/// The screen's handle on the live controller (jump-to-reply, explicit pins).
@MainActor
final class FeedControllerBox {
    weak var controller: ChatFeedController?
}

struct ChatFeedCollection: UIViewControllerRepresentable {
    var messages: [ChatFeedModel.Message]
    var typingVisible: Bool
    // The feed runs FULL-BLEED (behind the glass header and composer); SwiftUI
    // hands the real safe-area insets in (header + composer + keyboard) and
    // the controller applies them as content insets — messages scroll behind
    // the glass but rest clear of it.
    // Measured chrome, passed separately so the controller can compose them
    // with the keyboard (which IT tracks — SwiftUI's proxy under-reports):
    // top = status/header band; bottomSafe = home indicator; bottomBar = the
    // composer cluster's measured height.
    var topInset: CGFloat
    var bottomSafe: CGFloat
    var bottomBar: CGFloat
    let ui: FeedUIState
    let context: FeedRowContext
    let box: FeedControllerBox
    let onLoadOlder: () -> Void

    func makeUIViewController(context ctx: Context) -> ChatFeedController {
        let c = ChatFeedController()
        c.ui = ui
        c.rowContext = context
        c.onLoadOlder = onLoadOlder
        box.controller = c
        return c
    }

    func updateUIViewController(_ c: ChatFeedController, context ctx: Context) {
        c.rowContext = context
        c.setChrome(top: topInset, bottomSafe: bottomSafe, bottomBar: bottomBar)
        c.update(messages: messages, typingVisible: typingVisible)
    }
}

// A plain flow layout with EXACT, PRE-MEASURED heights — no self-sizing, no
// estimates, therefore no "catch-up": every row's frame is final before it
// ever appears, and the feed scrolls as one rigid piece. Heights come from
// the controller's measuring UIHostingController (cached per message+width).
final class ChatFlowLayout: UICollectionViewFlowLayout {
    override init() {
        super.init()
        minimumLineSpacing = 0
        minimumInteritemSpacing = 0
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class FeedCell: UICollectionViewCell {
    override func layoutSubviews() {
        UIView.performWithoutAnimation { super.layoutSubviews() }
    }
}

final class FeedCollectionView: UICollectionView {
    override func layoutSubviews() {
        UIView.performWithoutAnimation { super.layoutSubviews() }
    }
}

final class ChatFeedController: UIViewController, UICollectionViewDelegate,
                                UICollectionViewDelegateFlowLayout {
    private enum Section { case main }
    static let typingID: Int64 = -1

    var ui: FeedUIState!
    var rowContext: FeedRowContext!
    var onLoadOlder: (() -> Void)?

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, Int64>!
    private var messagesByID: [Int64: ChatFeedModel.Message] = [:]
    private var previousByID: [Int64: Int64] = [:]
    private var orderedIDs: [Int64] = []
    // Latest data handed over before viewDidLoad built the collection.
    private var pendingUpdate: ([ChatFeedModel.Message], Bool)?
    private var contentSizeObservation: NSKeyValueObservation?
    private var gluePending = false
    // The first non-empty apply lands at the bottom, unanimated.
    private var initialScrollPending = true

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView = FeedCollectionView(frame: view.bounds,
                                            collectionViewLayout: ChatFlowLayout())
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.allowsSelection = false
        collectionView.keyboardDismissMode = .interactive
        // NB: selfSizingInvalidation stays ENABLED — disabling it left reused
        // cells with their previous occupant's height (phantom gaps). The
        // spring "catch-up" came from animated snapshot applies, now gone.
        // Insets come from SwiftUI (setInsets) — UIKit must not stack its own
        // safe-area adjustment on top.
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.delegate = self
        view.addSubview(collectionView)

        let cell = UICollectionView.CellRegistration<FeedCell, Int64> {
            [weak self] cell, _, id in
            guard let self else { return }
            // List cells default to an OPAQUE systemBackground — clear it, or
            // the full-bleed feed reads as slabs behind the glass chrome.
            cell.backgroundConfiguration = .clear()
            if id == Self.typingID {
                cell.contentConfiguration = UIHostingConfiguration {
                    FeedTypingRow(ui: self.ui)
                }.margins(.all, 0)
            } else if let m = self.messagesByID[id] {
                let prev = self.previousByID[id].flatMap { self.messagesByID[$0] }
                cell.contentConfiguration = UIHostingConfiguration {
                    FeedRow(message: m, previous: prev, ui: self.ui, context: self.rowContext)
                }.margins(.all, 0)
            }
        }
        dataSource = UICollectionViewDiffableDataSource<Section, Int64>(collectionView: collectionView) {
            cv, indexPath, id in
            cv.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardFrameChanged),
            name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        applyInsets()
        // Self-sizing settles AFTER our landing pass — when content grows
        // while the reader rests at the tail (and isn't touching), keep the
        // last message flush. CRITICAL: contentSize changes arrive from INSIDE
        // the layout pass — mutating the offset there recursed
        // _updateVisibleCellsNow into a UIKit assertion (the crash). Glue is
        // deferred to the next runloop and coalesced.
        contentSizeObservation = collectionView.observe(\.contentSize, options: [.old, .new]) {
            [weak self] _, change in
            guard let self,
                  let old = change.oldValue?.height, let new = change.newValue?.height,
                  new != old, !gluePending else { return }
            gluePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                gluePending = false
                guard let cv = collectionView,
                      !cv.isTracking, !cv.isDragging, !cv.isDecelerating,
                      isNearBottom else { return }
                UIView.performWithoutAnimation { self.setOffsetToBottom() }
            }
        }
        if let (messages, typing) = pendingUpdate {
            pendingUpdate = nil
            update(messages: messages, typingVisible: typing)
        }
    }

    // ---- exact heights: measured once per (message, width) -----------------

    private let measuringHost = UIHostingController<AnyView>(rootView: AnyView(EmptyView()))
    private var heightCache: [Int64: CGFloat] = [:]
    private var lastLayoutWidth: CGFloat = 0

    private func rowHeight(for id: Int64) -> CGFloat {
        let width = collectionView.bounds.width
        guard width > 0 else { return 60 }
        if let hit = heightCache[id] { return hit }
        let row: AnyView
        if id == Self.typingID {
            row = AnyView(FeedTypingRow(ui: ui))
        } else if let m = messagesByID[id] {
            let prev = previousByID[id].flatMap { messagesByID[$0] }
            row = AnyView(FeedRow(message: m, previous: prev, ui: ui, context: rowContext))
        } else {
            return 0
        }
        measuringHost.rootView = row
        let h = ceil(measuringHost.sizeThatFits(
            in: CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        heightCache[id] = h
        return h
    }

    func collectionView(_ collectionView: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        guard let id = dataSource.itemIdentifier(for: indexPath) else {
            return CGSize(width: collectionView.bounds.width, height: 60)
        }
        return CGSize(width: collectionView.bounds.width, height: rowHeight(for: id))
    }

    // Width is the measurement's foundation: the first REAL width unblocks
    // any deferred data (items sized against a zero-width first pass bunched
    // and overlapped at the top), and later changes (rotation, pane resize)
    // flush every cached height and re-lay the whole feed.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = collectionView.bounds.width
        guard width > 0, width != lastLayoutWidth else { return }
        lastLayoutWidth = width
        heightCache.removeAll()
        collectionView.collectionViewLayout.invalidateLayout()
        if let (messages, typing) = pendingUpdate {
            pendingUpdate = nil
            update(messages: messages, typingVisible: typing)
        }
    }

    // Device insets land once the view attaches — re-derive then (deferred:
    // this fires mid-layout, and inset mutation inside the pass recurses it).
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        DispatchQueue.main.async { [weak self] in self?.applyInsets() }
    }

    // The render window: flow layout sizes EVERY item it knows about up
    // front, so a 200-message page meant 200 synchronous SwiftUI measurements
    // at open — the delay-before-scroll. Only the newest slice renders
    // initially; scroll-back widens the window from the already-loaded array
    // (no network) before the model fetches older pages.
    private var windowSize = 60
    private var allMessages: [ChatFeedModel.Message] = []
    private var lastTypingVisible = false

    func update(messages: [ChatFeedModel.Message], typingVisible: Bool) {
        // No layout before the width is real — zero-width sizing produced
        // garbage frames that lingered as overlapping cells.
        guard isViewLoaded, dataSource != nil, collectionView.bounds.width > 0 else {
            pendingUpdate = (messages, typingVisible)
            return
        }
        // A prependful of older history must not shrink the visible window.
        if allMessages.count > 0, messages.count > allMessages.count,
           messages.first?.id != allMessages.first?.id {
            windowSize += messages.count - allMessages.count
        }
        allMessages = messages
        lastTypingVisible = typingVisible
        let visible = Array(messages.suffix(windowSize))
        var ids = visible.map(\.id)
        if typingVisible { ids.append(Self.typingID) }
        let messages = visible
        guard ids != orderedIDs || contentChanged(messages) else { return }

        let oldIDs = Set(orderedIDs)
        let oldFirstMessage = orderedIDs.first(where: { $0 != Self.typingID })
        let oldLastMessage = orderedIDs.last(where: { $0 != Self.typingID })

        // Rows whose CONTENT changed (edits, reactions) or whose run/separator
        // context changed (a prepend gives the old first row a `previous`).
        var reconfigure: [Int64] = []
        var newPrevious: [Int64: Int64] = [:]
        var previousID: Int64?
        for m in messages {
            if let p = previousID { newPrevious[m.id] = p }
            if oldIDs.contains(m.id) {
                if messagesByID[m.id] != m || previousByID[m.id] != newPrevious[m.id] {
                    reconfigure.append(m.id)
                }
            }
            previousID = m.id
        }
        messagesByID = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        previousByID = newPrevious
        // Changed content re-measures; and rows with a link prefetch their
        // unfurl, then re-measure once the card is known (measurement can only
        // see resolved cards — the peek path).
        for id in reconfigure { heightCache.removeValue(forKey: id) }
        for m in messages where !oldIDs.contains(m.id) {
            guard let link = firstLink(m.text), youtubeId(link) == nil else { continue }
            let id = m.id
            Task { [weak self] in
                guard let self, await rowContext.unfurl(link) != nil else { return }
                heightCache.removeValue(forKey: id)
                var snap = dataSource.snapshot()
                guard snap.itemIdentifiers.contains(id) else { return }
                snap.reconfigureItems([id])
                UIView.performWithoutAnimation {
                    self.dataSource.apply(snap, animatingDifferences: false)
                    self.collectionView.collectionViewLayout.invalidateLayout()
                }
            }
        }

        let isPrepend = oldFirstMessage != nil && messages.first?.id != oldFirstMessage
            && messages.contains { $0.id == oldFirstMessage }
        let appendedMine = oldLastMessage != nil && messages.last?.id != oldLastMessage
            && messages.last?.mine == true
        let stick = initialScrollPending || isNearBottom || appendedMine
        orderedIDs = ids

        var snap = NSDiffableDataSourceSnapshot<Section, Int64>()
        snap.appendSections([.main])
        snap.appendItems(ids, toSection: .main)
        if !reconfigure.isEmpty { snap.reconfigureItems(reconfigure) }

        if isPrepend {
            // Anchor the viewport across the prepend: apply unanimated, then
            // shift the offset by exactly the height the new rows added.
            let beforeHeight = collectionView.contentSize.height
            let beforeOffset = collectionView.contentOffset.y
            dataSource.apply(snap, animatingDifferences: false)
            collectionView.layoutIfNeeded()
            let delta = collectionView.contentSize.height - beforeHeight
            collectionView.contentOffset.y = beforeOffset + delta
        } else {
            // No diff animation: the web feed doesn't animate arrivals either,
            // and diffable's insert animation read as bubbles springing into
            // place.
            UIView.performWithoutAnimation {
                dataSource.apply(snap, animatingDifferences: false)
            }
            if stick, !ids.isEmpty {
                if initialScrollPending {
                    scrollToBottom(animated: false)
                    if !messages.isEmpty { initialScrollPending = false }
                } else if appendedMine {
                    // Your own send earns the one animated scroll.
                    scrollToBottom(animated: true)
                } else {
                    // Arrivals/typing toggles while at the tail: flush without
                    // ceremony — the constant animated scrolls read as
                    // springy scrolling.
                    UIView.performWithoutAnimation {
                        collectionView.layoutIfNeeded()
                        setOffsetToBottom()
                    }
                }
            }
        }
    }

    private func contentChanged(_ messages: [ChatFeedModel.Message]) -> Bool {
        messages.contains { messagesByID[$0.id] != $0 }
    }

    private var isNearBottom: Bool {
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height
            - collectionView.adjustedContentInset.bottom
        return collectionView.contentSize.height - visibleBottom < 220
    }

    func scrollToBottom(animated: Bool) {
        guard let last = orderedIDs.last, let ip = dataSource.indexPath(for: last) else { return }
        if animated {
            collectionView.scrollToItem(at: ip, at: .bottom, animated: true)
            return
        }
        // Unanimated lands by direct offset (cheaper than scrollToItem's
        // attribute walk), with one corrective pass after cells realise their
        // true heights.
        UIView.performWithoutAnimation {
            collectionView.layoutIfNeeded()
            setOffsetToBottom()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            UIView.performWithoutAnimation { self.setOffsetToBottom() }
        }
    }

    private func setOffsetToBottom() {
        let target = collectionView.contentSize.height + collectionView.contentInset.bottom
            - collectionView.bounds.height
        collectionView.contentOffset.y = max(-collectionView.contentInset.top, target)
    }

    func jump(to id: Int64) {
        guard let ip = dataSource.indexPath(for: id) else { return }
        collectionView.scrollToItem(at: ip, at: .centeredVertically, animated: true)
    }

    // Content insets = measured chrome + the keyboard (tracked HERE via
    // frame notifications — SwiftUI's safe-area proxy under-reported both
    // the composer and the keyboard). When the reader is at the tail, the
    // offset shifts by the inset delta so the feed stays glued to the
    // composer through the keyboard ride.
    private var chromeTop: CGFloat = 0
    private var chromeBottomSafe: CGFloat = 0
    private var chromeBottomBar: CGFloat = 0
    private var keyboardOverlap: CGFloat = 0

    func setChrome(top: CGFloat, bottomSafe: CGFloat, bottomBar: CGFloat) {
        guard top != chromeTop || bottomSafe != chromeBottomSafe
                || bottomBar != chromeBottomBar else { return }
        chromeTop = top
        chromeBottomSafe = bottomSafe
        chromeBottomBar = bottomBar
        applyInsets()
    }

    @objc private func keyboardFrameChanged(_ note: Notification) {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              isViewLoaded else { return }
        // Keyboard frames arrive in SCREEN coordinates — compare against the
        // screen, no window needed (the old window guard silently dropped
        // every keyboard event: the view wasn't attached yet when it fired).
        let screenMaxY = view.window?.screen.bounds.maxY ?? UIScreen.main.bounds.maxY
        let overlap = max(0, screenMaxY - end.minY)
        guard overlap != keyboardOverlap else { return }
        keyboardOverlap = overlap
        let duration = note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        UIView.animate(withDuration: duration) { self.applyInsets() }
    }

    private func applyInsets() {
        guard isViewLoaded, collectionView != nil else { return }
        // Device bottom inset from UIKit itself — the SwiftUI proxy reported 0
        // for it (the telemetry's safe=0), leaving bubbles ~34pt under the
        // composer with no way to scroll clear.
        let deviceBottom = max(chromeBottomSafe, view.safeAreaInsets.bottom)
        // The composer floats above whichever is taller: home indicator or
        // keyboard.
        let bottom = chromeBottomBar + max(deviceBottom, keyboardOverlap)
        #if DEBUG
        HitchLogger.shared.note("insets top=\(Int(chromeTop)) safe=\(Int(deviceBottom)) "
            + "bar=\(Int(chromeBottomBar)) kb=\(Int(keyboardOverlap)) "
            + "frameH=\(Int(view.bounds.height)) winH=\(Int(view.window?.bounds.height ?? -1))")
        #endif
        let current = collectionView.contentInset.bottom
        let wasNearBottom = isNearBottom
        collectionView.contentInset = UIEdgeInsets(top: chromeTop + 6, left: 0,
                                                   bottom: bottom + 6, right: 0)
        collectionView.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: chromeTop, left: 0, bottom: bottom, right: 0)
        let delta = (bottom + 6) - current
        if wasNearBottom, delta > 0 {
            collectionView.contentOffset.y += delta
        }
    }

    // Scroll-back: nearing the top first WIDENS the render window over
    // already-loaded messages (instant, anchored like any prepend); only once
    // the window covers everything loaded does the model fetch older pages.
    // THROTTLED: didScroll fires per frame, and unguarded expansion prepended
    // +60 rows per frame — stacked offset shifts mid-pan that bunched the top
    // of the feed into overlapping cells.
    private var lastWindowExpansion = CFAbsoluteTimeGetCurrent()

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !initialScrollPending, !orderedIDs.isEmpty,
              scrollView.contentOffset.y < 700 else { return }
        if windowSize < allMessages.count {
            let now = CFAbsoluteTimeGetCurrent()
            guard now - lastWindowExpansion > 0.3 else { return }
            lastWindowExpansion = now
            windowSize += 60
            update(messages: allMessages, typingVisible: lastTypingVisible)
        } else {
            onLoadOlder?()
        }
    }
}

// One message row — the SwiftUI body carried over verbatim from the old
// LazyVStack feed: separators, action lines, the shared MessageBubble, the
// reply-swipe reveal and the times peek.
private struct FeedRow: View {
    let message: ChatFeedModel.Message
    let previous: ChatFeedModel.Message?
    @ObservedObject var ui: FeedUIState
    let context: FeedRowContext

    var body: some View {
        let sep = timeSeparator(at: message.at, previous: previous?.at)
        let startsRun = sep != nil || previous?.name != message.name
        VStack(spacing: 0) {
            if let sep {
                separator(sep, at: message.at)
            }
            if message.action {
                Text(message.text)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 14)
            } else {
                bubbleRow(startsRun: startsRun)
            }
        }
    }

    @ViewBuilder private func bubbleRow(startsRun: Bool) -> some View {
        let m = message
        HStack(spacing: 0) {
            if m.mine { Spacer(minLength: 40) }
            MessageBubble(message: m, showSender: context.isGroup && startsRun,
                          onJump: context.onJump,
                          blobSource: context.blobSource,
                          onImageTap: context.onImageTap,
                          onVideoTap: { att, _ in context.onVideoTap(att) },
                          downloading: ui.videoDownload,
                          actions: MessageActions(
                              canEdit: context.canEdit(m),
                              onReply: { context.onReply(m) },
                              onEdit: { context.onEdit(m) },
                              onDelete: { context.onDelete(m.id) },
                              onCopy: { UIPasteboard.general.string = m.text },
                              onReact: { context.onReact(m.id, $0) }),
                          unfurl: context.unfurl,
                          peekUnfurl: context.peekUnfurl)
                // Anchored to the BUBBLE's leading edge (it rides along as the
                // bubble slides), not the screen edge — matters for your own
                // right-aligned bubbles.
                .overlay(alignment: .leading) {
                    let drag = ui.replyDrag[m.id] ?? 0
                    if drag > 0 {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(drag >= 40 ? AnyShapeStyle(.tint)
                                                        : AnyShapeStyle(.tertiary))
                            .opacity(Double(min(1, drag / 44)))
                            .scaleEffect(drag >= 40 ? 1 : 0.7 + 0.3 * min(1, drag / 40))
                            .offset(x: -34)
                            .allowsHitTesting(false)
                    }
                }
            if !m.mine { Spacer(minLength: 40) }
        }
        .padding(EdgeInsets(top: startsRun ? 10 : 3, leading: 12, bottom: 3, trailing: 12))
        .offset(x: (ui.replyDrag[m.id] ?? 0) - (m.mine ? ui.timesReveal : 0))
        .overlay(alignment: .trailing) {
            Text(chatTime(m.at))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize()
                .padding(.trailing, 10)
                .offset(x: max(0, FeedUIState.timesGutter - ui.timesReveal))
                .opacity(ui.timesReveal / FeedUIState.timesGutter)
                .allowsHitTesting(false)
        }
        .simultaneousGesture(rowSwipe(m))
        .clipped()
    }

    private func rowSwipe(_ m: ChatFeedModel.Message) -> some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { v in
                guard abs(v.translation.width) > abs(v.translation.height) * 1.6 else { return }
                if v.translation.width > 0 {
                    let drag = min(72, v.translation.width * 0.6)
                    ui.replyDrag[m.id] = drag
                    if drag >= 40, !ui.replyArmed {
                        ui.replyArmed = true
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                } else {
                    ui.timesReveal = min(FeedUIState.timesGutter, -v.translation.width)
                }
            }
            .onEnded { _ in
                if (ui.replyDrag[m.id] ?? 0) >= 40 { context.onReply(m) }
                ui.replyArmed = false
                withAnimation(.spring(response: 0.35, dampingFraction: 0.72)) {
                    ui.replyDrag[m.id] = 0
                    ui.timesReveal = 0
                }
            }
    }

    private func separator(_ sep: TimeSeparator, at seconds: Int64) -> some View {
        Group {
            if sep == .dated {
                Text(chatDayLabel(seconds)).bold() + Text(" \(chatTime(seconds))")
            } else {
                Text(chatTime(seconds))
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.top, 18)
        .padding(.bottom, 8)
    }
}

private struct FeedTypingRow: View {
    @ObservedObject var ui: FeedUIState

    var body: some View {
        if case .some(let label) = ui.typingLabel {
            HStack(spacing: 0) {
                TypingBubble(theme: .classic, label: label)
                Spacer(minLength: 40)
            }
            .padding(EdgeInsets(top: 8, leading: 12, bottom: 2, trailing: 12))
        }
    }
}
