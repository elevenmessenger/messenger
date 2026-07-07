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
    var topInset: CGFloat
    var bottomInset: CGFloat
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
        c.setInsets(top: topInset, bottom: bottomInset)
        c.update(messages: messages, typingVisible: typingVisible)
    }
}

final class ChatFeedController: UIViewController, UICollectionViewDelegate {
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
    // The first non-empty apply lands at the bottom, unanimated.
    private var initialScrollPending = true

    override func viewDidLoad() {
        super.viewDidLoad()
        var config = UICollectionLayoutListConfiguration(appearance: .plain)
        config.showsSeparators = false
        config.backgroundColor = .clear
        collectionView = UICollectionView(
            frame: view.bounds,
            collectionViewLayout: UICollectionViewCompositionalLayout.list(using: config))
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.allowsSelection = false
        collectionView.keyboardDismissMode = .interactive
        // Hosted SwiftUI cells default to ANIMATED self-sizing — every cell
        // settling from its estimated height played a spring "catch-up",
        // a cascade of them at open. Size silently instead.
        collectionView.selfSizingInvalidation = .disabled
        // Insets come from SwiftUI (setInsets) — UIKit must not stack its own
        // safe-area adjustment on top.
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.delegate = self
        view.addSubview(collectionView)

        let cell = UICollectionView.CellRegistration<UICollectionViewListCell, Int64> {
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

        if let (messages, typing) = pendingUpdate {
            pendingUpdate = nil
            update(messages: messages, typingVisible: typing)
        }
    }

    func update(messages: [ChatFeedModel.Message], typingVisible: Bool) {
        guard isViewLoaded, dataSource != nil else {
            pendingUpdate = (messages, typingVisible)
            return
        }
        var ids = messages.map(\.id)
        if typingVisible { ids.append(Self.typingID) }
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
            // place. The scroll to the new bottom still animates.
            UIView.performWithoutAnimation {
                dataSource.apply(snap, animatingDifferences: false)
            }
            if stick, !ids.isEmpty {
                scrollToBottom(animated: !initialScrollPending)
                if initialScrollPending, !messages.isEmpty { initialScrollPending = false }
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

    // SwiftUI's safe-area insets (header + composer + KEYBOARD — its avoidance
    // animates the bottom inset frame by frame). When the reader is at the
    // tail, the offset shifts by exactly the inset delta each frame, so the
    // feed stays glued to the composer through the whole keyboard ride.
    private var currentTop: CGFloat = 0
    private var currentBottom: CGFloat = 0

    func setInsets(top: CGFloat, bottom: CGFloat) {
        guard isViewLoaded, top != currentTop || bottom != currentBottom else { return }
        let bottomDelta = bottom - currentBottom
        let wasNearBottom = isNearBottom
        currentTop = top
        currentBottom = bottom
        collectionView.contentInset = UIEdgeInsets(top: top + 6, left: 0,
                                                   bottom: bottom + 6, right: 0)
        collectionView.verticalScrollIndicatorInsets = UIEdgeInsets(top: top, left: 0,
                                                                    bottom: bottom, right: 0)
        if wasNearBottom, bottomDelta > 0 {
            collectionView.contentOffset.y += bottomDelta
        }
    }

    // Scroll-back: nearing the top asks for the previous page (the model
    // self-gates with its ready/cooldown/exhausted flags).
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !initialScrollPending, !orderedIDs.isEmpty,
              scrollView.contentOffset.y < 700 else { return }
        onLoadOlder?()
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
                          unfurl: context.unfurl)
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
