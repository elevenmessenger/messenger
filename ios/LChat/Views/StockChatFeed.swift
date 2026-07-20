import Combine
import LChatCore
import SwiftUI
import UIKit

// The iOS feed container, promoted from the /freshpane experiment
// (2026-07-20): a STOCK, UNFLIPPED UICollectionView in natural order —
// oldest at the top, newest at the bottom — with standard safe-area
// behaviour and no transforms. The flipped container (FlippedChatFeed) was
// architecturally right about one thing — UIKit owns the scroll — but its
// flip bought bug classes (mirrored animations, counter-flip cells,
// inset algebra) that the field test rejected, while this shape scrolled
// silky on device. What the flip gave structurally, this container does
// explicitly, in four small rules:
//
// - OPEN lands at the bottom on the first real layout (offset math inside
//   layoutSubviews — never scrollToItem there; forcing layout from inside a
//   layout pass is the recursion crash the flipped round hit).
// - ARRIVALS: appends never move the viewport in an unflipped list; when
//   you're at the bottom (or it's your own send / you're composing) we
//   scroll to reveal, otherwise you're reading and nothing yanks.
// - SCROLL-BACK prepends compensate the offset by the REAL laid-out height
//   delta in the same pass — and while a fling is live, pages buffer and
//   flush when the scroll settles, so the compensation write never kills
//   deceleration (the "locked scroll" feel the flipped rounds fought).
// - The KEYBOARD/composer are SwiftUI safe areas; a height change keeps the
//   bottom edge anchored iff you were at it.
//
// Rows are the same FeedMessageRow/FeedLab ladder the flipped container
// hosts; /feedlab and /freshpane stay as Debug diagnostics.
struct StockChatFeed: UIViewRepresentable {
    let model: ChatFeedModel
    let interaction: FeedInteraction
    let controller: FeedScrollController
    let hooks: FeedHooks
    // The header/composer glass the feed extends beneath (screen-measured);
    // they come back as content insets so content RESTS between them.
    let topOverlay: CGFloat
    let bottomOverlay: CGFloat
    let composerFocused: Bool
    let unreadCutoff: Int64?
    let onJumpVisible: (Bool) -> Void
    let onFirstLayout: (Int) -> Void

    enum FeedItem: Hashable {
        case message(Int64)
        case typing
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, interaction: interaction, hooks: hooks,
                    unreadCutoff: unreadCutoff)
    }

    func makeUIView(context: Context) -> UICollectionView {
        let coordinator = context.coordinator
        coordinator.hooks = hooks
        coordinator.composerFocused = composerFocused
        coordinator.onJumpVisible = onJumpVisible
        coordinator.onFirstLayout = onFirstLayout
        let cv = coordinator.build()
        controller.target = coordinator
        coordinator.setOverlays(top: topOverlay, bottom: bottomOverlay)
        coordinator.subscribe()
        return cv
    }

    func updateUIView(_ cv: UICollectionView, context: Context) {
        let coordinator = context.coordinator
        coordinator.hooks = hooks
        coordinator.composerFocused = composerFocused
        coordinator.onJumpVisible = onJumpVisible
        coordinator.onFirstLayout = onFirstLayout
        coordinator.setOverlays(top: topOverlay, bottom: bottomOverlay)
        let key = ConfigKey(themeName: hooks.themeName, fontSize: hooks.chatFontSize,
                            isGroup: hooks.isGroup)
        if coordinator.configKey != key {
            coordinator.configKey = key
            coordinator.reconfigureAll()
        }
    }

    struct ConfigKey: Equatable {
        var themeName: String
        var fontSize: CGFloat
        var isGroup: Bool
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate, FeedScrolling {
        let model: ChatFeedModel
        let interaction: FeedInteraction
        var hooks: FeedHooks
        var composerFocused = false
        var configKey = ConfigKey(themeName: "", fontSize: 0, isGroup: false)
        var onJumpVisible: ((Bool) -> Void)?
        var onFirstLayout: ((Int) -> Void)?

        private(set) var collectionView: StockFeedCollectionView!
        private var dataSource: UICollectionViewDiffableDataSource<Int, FeedItem>!
        private var current: [ChatFeedModel.Message] = []
        private var typingNames: [String] = []
        private var cancellables = Set<AnyCancellable>()
        private var firstApplyDone = false
        fileprivate var needsInitialAnchor = false
        private var unreadCutoff: Int64?
        private var jumpVisible = false
        // The stick-to-bottom latch: from the moment a chat opens (or the
        // reader pins to the latest) until they scroll away, every layout
        // pass re-lands the bottom. This is the stock container's version of
        // the flip's structural promise — estimated row heights settle to
        // real ones for several passes after open (worst with images), and
        // without the latch the "bottom" drifts out from under the offset.
        private var stickToBottom = false
        // True while an animated pin is in flight — the latch must not snap
        // the animation to its end mid-frame.
        private var animatingPin = false
        // A publish with prepends held back while a fling is live — flushed
        // when the scroll settles (or the reader reaches the loaded top).
        private var pendingMessages: [ChatFeedModel.Message]?
        private var lastPairs: [Int64: (msg: ChatFeedModel.Message, prevID: Int64?)] = [:]

        init(model: ChatFeedModel, interaction: FeedInteraction, hooks: FeedHooks,
             unreadCutoff: Int64?) {
            self.model = model
            self.interaction = interaction
            self.hooks = hooks
            self.unreadCutoff = unreadCutoff
        }

        // ---- construction ---------------------------------------------------

        func build() -> UICollectionView {
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                              heightDimension: .estimated(60))
            let item = NSCollectionLayoutItem(layoutSize: size)
            let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
            let layout = UICollectionViewCompositionalLayout(
                section: NSCollectionLayoutSection(group: group))

            let cv = StockFeedCollectionView(frame: .zero, collectionViewLayout: layout)
            cv.coordinator = self
            cv.backgroundColor = .clear
            cv.allowsSelection = false
            cv.keyboardDismissMode = .interactive
            // The screen measures the glass overlays and we inset for them
            // deterministically (plus the status/home bars from the window);
            // automatic adjustment sees nothing useful once the container
            // safe areas are ignored.
            cv.contentInsetAdjustmentBehavior = .never
            cv.delegate = self
            collectionView = cv
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyboardWillShow),
                name: UIResponder.keyboardWillShowNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(keyboardWillHide),
                name: UIResponder.keyboardWillHideNotification, object: nil)

            let registration = UICollectionView.CellRegistration<UICollectionViewCell, FeedItem> {
                [weak self] cell, _, item in
                guard let self else { return }
                switch item {
                case .typing:
                    let label = self.configKey.isGroup ? typingSummary(self.typingNames) : nil
                    cell.contentConfiguration = UIHostingConfiguration {
                        FeedTypingRow(label: label, themeName: self.hooks.themeName,
                                      chatFontSize: self.hooks.chatFontSize)
                    }.margins(.all, 0)
                case .message(let id):
                    guard let idx = self.index(of: id) else {
                        cell.contentConfiguration = nil
                        return
                    }
                    let m = self.current[idx]
                    let prev = idx > 0 ? self.current[idx - 1] : nil
                    let level = FeedLab.level
                    if (1...3).contains(level) {
                        cell.contentConfiguration = UIHostingConfiguration {
                            FeedLabRow(message: m, previous: prev,
                                       hooks: self.hooks, level: level)
                                .id(m.id)
                        }.margins(.all, 0)
                    } else {
                        cell.contentConfiguration = UIHostingConfiguration {
                            FeedMessageRow(message: m, previous: prev,
                                           hooks: self.hooks, interaction: self.interaction,
                                           includeActions: level == 0)
                                // Identity pins to the message so cell reuse
                                // mounts fresh instead of morph-animating one
                                // message's tree into another's.
                                .id(m.id)
                        }.margins(.all, 0)
                    }
                }
            }
            dataSource = UICollectionViewDiffableDataSource<Int, FeedItem>(collectionView: cv) {
                cv, indexPath, item in
                cv.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: item)
            }
            return cv
        }

        func subscribe() {
            model.$messages
                .removeDuplicates()
                .sink { [weak self] in self?.setMessages($0) }
                .store(in: &cancellables)
            model.$typing
                .removeDuplicates()
                .sink { [weak self] in self?.setTyping($0) }
                .store(in: &cancellables)
            model.$senderNames.removeDuplicates().map { _ in () }
                .merge(with: model.$mutedPeople.removeDuplicates().map { _ in () })
                .merge(with: model.$revealedMuted.removeDuplicates().map { _ in () })
                .dropFirst(3)
                .sink { [weak self] in self?.reconfigureAll() }
                .store(in: &cancellables)
            NotificationCenter.default.publisher(for: FeedLab.changed)
                .sink { [weak self] _ in self?.reconfigureAll() }
                .store(in: &cancellables)
            // An empty chat has no first layout to anchor — end the mount
            // measurement when the (empty) history lands instead.
            model.$ready
                .filter { $0 }
                .prefix(1)
                .sink { [weak self] _ in
                    guard let self, !self.firstApplyDone, self.current.isEmpty else { return }
                    let cb = self.onFirstLayout
                    DispatchQueue.main.async { cb?(0) }
                }
                .store(in: &cancellables)
        }

        // ---- data -----------------------------------------------------------

        private func index(of id: Int64) -> Int? {
            var lo = 0, hi = current.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if current[mid].id == id { return mid }
                if current[mid].id < id { lo = mid + 1 } else { hi = mid - 1 }
            }
            return nil
        }

        private func items(for list: [ChatFeedModel.Message]) -> [FeedItem] {
            var out: [FeedItem] = list.map { .message($0.id) } // oldest → newest
            if !typingNames.isEmpty { out.append(.typing) }    // below the newest
            return out
        }

        private func setMessages(_ new: [ChatFeedModel.Message]) {
            // Prepends compensate the offset, and an offset write kills a live
            // fling — so while one is in flight, a prepend-carrying publish
            // waits. Appends/edits flow through unchanged applies regardless
            // (they never move the viewport here).
            if let cv = collectionView, cv.isDecelerating,
               let newOldest = new.first?.id, let oldOldest = current.first?.id,
               newOldest < oldOldest {
                pendingMessages = new
                return
            }
            pendingMessages = nil
            applyMessages(new)
        }

        fileprivate func flushPending() {
            guard let pending = pendingMessages else { return }
            pendingMessages = nil
            applyMessages(pending)
        }

        private func applyMessages(_ new: [ChatFeedModel.Message]) {
            let oldNewest = current.last?.id
            let oldOldest = current.first?.id
            current = new
            let newestChanged = new.last?.id != oldNewest
            let newestIsMine = new.last?.mine == true
            let prepended = new.first?.id ?? Int64.max
            apply(hasPrepends: oldOldest.map { prepended < $0 } ?? false,
                  newestChanged: newestChanged, newestIsMine: newestIsMine)
        }

        private func setTyping(_ names: [String]) {
            let appeared = typingNames.isEmpty && !names.isEmpty
            let changed = typingNames.isEmpty != names.isEmpty
            typingNames = names
            if changed {
                apply(hasPrepends: false, newestChanged: appeared, newestIsMine: false)
            } else if !names.isEmpty {
                var snap = dataSource.snapshot()
                if snap.itemIdentifiers.contains(.typing) {
                    snap.reconfigureItems([.typing])
                    dataSource.apply(snap, animatingDifferences: false)
                }
            }
        }

        // Non-animated applies throughout — the flipped rounds proved batch
        // animations under frequent applies strand cells mid-fade and mirror
        // directions; reveals are done by scrolling, not by item animation.
        private func apply(hasPrepends: Bool, newestChanged: Bool, newestIsMine: Bool) {
            guard dataSource != nil else { return }
            let old = dataSource.snapshot().itemIdentifiers
            var snap = NSDiffableDataSourceSnapshot<Int, FeedItem>()
            snap.appendSections([0])
            let new = items(for: current)
            snap.appendItems(new)
            let oldSet = Set(old)
            var pairs: [Int64: (msg: ChatFeedModel.Message, prevID: Int64?)] = [:]
            pairs.reserveCapacity(current.count)
            var changed: [FeedItem] = []
            for (i, m) in current.enumerated() {
                let pair = (msg: m, prevID: i > 0 ? current[i - 1].id : nil)
                pairs[m.id] = pair
                if oldSet.contains(.message(m.id)), let last = lastPairs[m.id],
                   last.msg != pair.msg || last.prevID != pair.prevID {
                    changed.append(.message(m.id))
                }
            }
            lastPairs = pairs
            snap.reconfigureItems(changed)

            guard firstApplyDone else {
                dataSource.apply(snap, animatingDifferences: false)
                if !current.isEmpty {
                    firstApplyDone = true
                    needsInitialAnchor = true
                    collectionView.setNeedsLayout()
                }
                return
            }

            let wasAtBottom = gapFromBottom() < 44
            if hasPrepends {
                // Older history above: keep the reader's rows exactly where
                // they are — apply, lay out REAL heights, shift by the true
                // content growth. (Buffered while decelerating, so this write
                // never fights a live fling.)
                let beforeH = collectionView.contentSize.height
                dataSource.apply(snap, animatingDifferences: false)
                collectionView.layoutIfNeeded()
                let delta = collectionView.contentSize.height - beforeH
                if delta > 0 {
                    collectionView.contentOffset.y += delta
                }
                return
            }
            dataSource.apply(snap, animatingDifferences: false)
            if newestChanged, wasAtBottom || newestIsMine || composerFocused {
                // Reveal the new bottom: your own send from anywhere, any
                // growth while composing, and ordinary arrivals only when the
                // reader is already at the tail — reading history never yanks.
                pinToBottom(animated: !UIAccessibility.isReduceMotionEnabled)
            }
        }

        func reconfigureAll() {
            guard dataSource != nil else { return }
            var snap = dataSource.snapshot()
            snap.reconfigureItems(snap.itemIdentifiers)
            dataSource.apply(snap, animatingDifferences: false)
        }

        // ---- scrolling ------------------------------------------------------

        private func gapFromBottom() -> CGFloat {
            guard let cv = collectionView else { return 0 }
            let bottom = cv.contentSize.height + cv.adjustedContentInset.bottom
            return bottom - (cv.contentOffset.y + cv.bounds.height)
        }

        func pinToBottom(animated: Bool) {
            guard let cv = collectionView else { return }
            stickToBottom = true
            if animated { animatingPin = true }
            let target = max(-cv.adjustedContentInset.top,
                             cv.contentSize.height + cv.adjustedContentInset.bottom
                                 - cv.bounds.height)
            cv.setContentOffset(CGPoint(x: 0, y: target), animated: animated)
        }

        func scrollTo(id: Int64) {
            stickToBottom = false
            guard let ip = dataSource.indexPath(for: .message(id)) else { return }
            // Animated only for NEAR jumps; far targets snap (estimated rows
            // recalibrate on the way and animated long hops land rough).
            let count = collectionView.numberOfItems(inSection: 0)
            collectionView.scrollToItem(at: ip, at: .centeredVertically,
                                        animated: count - ip.item <= 60)
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let show = gapFromBottom() > 400
            if show != jumpVisible {
                jumpVisible = show
                let cb = onJumpVisible
                DispatchQueue.main.async { cb?(show) }
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            // The reader took the wheel: nothing holds the bottom against
            // their finger.
            stickToBottom = false
            animatingPin = false
        }

        func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
            animatingPin = false
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scrollSettled() }
        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
            if !willDecelerate { scrollSettled() }
        }

        private func scrollSettled() {
            flushPending()
            // Coming to rest on the tail re-arms the latch — the bottom is
            // sticky when you're on it (iMessage feel), free when you're not.
            if gapFromBottom() < 44 { stickToBottom = true }
        }

        // Scroll-back: nearing the top of the loaded rows pages more in (the
        // model's cooldown paces it). A buffered page flushes as the reader
        // arrives, momentum or not — a blank top is worse than a settle.
        func collectionView(_ collectionView: UICollectionView,
                            willDisplay cell: UICollectionViewCell,
                            forItemAt indexPath: IndexPath) {
            guard firstApplyDone else { return }
            if indexPath.item < 8 {
                if pendingMessages != nil { flushPending() }
                let model = model
                Task { await model.loadOlder() }
            }
        }

        // ---- first layout ---------------------------------------------------

        // Runs INSIDE the first real layout pass: offset writes only (the
        // no-forced-layout contract from the flipped container's crash).
        fileprivate func performInitialAnchor() {
            needsInitialAnchor = false
            guard let cv = collectionView else { return }
            if let cutoff = unreadCutoff,
               let target = current.first(where: { $0.at > cutoff && !$0.mine }),
               let ip = dataSource.indexPath(for: .message(target.id)) {
                // First unread at the TOP — reading continues where it left
                // off. Estimated frames are fine for the first beat; one
                // exact correction lands after the pass.
                if let attr = cv.layoutAttributesForItem(at: ip) {
                    let maxY = max(-cv.adjustedContentInset.top,
                                   cv.contentSize.height + cv.adjustedContentInset.bottom
                                       - cv.bounds.height)
                    cv.contentOffset.y = min(max(attr.frame.minY - cv.adjustedContentInset.top,
                                                 -cv.adjustedContentInset.top), maxY)
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          let ip = self.dataSource.indexPath(for: .message(target.id))
                    else { return }
                    self.collectionView.scrollToItem(at: ip, at: .top, animated: false)
                }
            } else {
                // The latch (see stickToBottom) keeps re-landing the bottom
                // as estimated heights settle to real ones over the next
                // passes — the one-shot pin this replaced drifted on
                // image-heavy threads and opens landed short of the tail.
                pinToBottom(animated: false)
            }
            unreadCutoff = nil
            let count = current.count
            let cb = onFirstLayout
            DispatchQueue.main.async { cb?(count) }
        }

        // ---- insets ---------------------------------------------------------

        private var topOverlay: CGFloat = 0
        private var bottomOverlay: CGFloat = 0
        private var keyboardUp = false

        fileprivate func setOverlays(top: CGFloat, bottom: CGFloat) {
            guard top != topOverlay || bottom != bottomOverlay else { return }
            topOverlay = top
            bottomOverlay = bottom
            updateInsets()
        }

        fileprivate func windowChanged() { updateInsets() }

        // Rest insets: status bar + header glass above, composer glass (+ the
        // home bar, which the keyboard replaces when up) below. SwiftUI still
        // owns the keyboard-driven FRAME shrink; these only place content's
        // resting positions inside the extended view.
        private func updateInsets() {
            guard let cv = collectionView else { return }
            let safeTop = cv.window?.safeAreaInsets.top ?? 0
            let safeBottom = cv.window?.safeAreaInsets.bottom ?? 0
            let inset = UIEdgeInsets(top: safeTop + topOverlay, left: 0,
                                     bottom: bottomOverlay + (keyboardUp ? 0 : safeBottom),
                                     right: 0)
            guard inset != cv.contentInset else { return }
            let keepBottom = stickToBottom || atBottomNow
            cv.contentInset = inset
            if keepBottom, !cv.isTracking {
                pinToBottom(animated: false)
            }
        }

        @objc private func keyboardWillShow() {
            keyboardUp = true
            updateInsets()
        }

        @objc private func keyboardWillHide() {
            keyboardUp = false
            updateInsets()
        }

        fileprivate func boundsHeightChanged(wasAtBottom: Bool) {
            // The keyboard/composer resize the feed via safe areas; keep the
            // bottom edge anchored only if the reader was on it.
            if wasAtBottom, !collectionView.isTracking {
                pinToBottom(animated: false)
            }
        }

        // The latch's per-layout landing: offset write only, skipped while
        // the reader (or an animated pin) is steering.
        fileprivate func stickPinIfNeeded() {
            guard stickToBottom, !animatingPin, let cv = collectionView,
                  !cv.isTracking, !cv.isDecelerating else { return }
            let target = max(-cv.adjustedContentInset.top,
                             cv.contentSize.height + cv.adjustedContentInset.bottom
                                 - cv.bounds.height)
            if abs(cv.contentOffset.y - target) > 0.5 {
                cv.contentOffset.y = target
            }
        }

        fileprivate var atBottomNow: Bool { gapFromBottom() < 44 }
    }

    // The stock collection view: initial-anchor timing + keep-bottom across
    // height changes, nothing else. No transforms anywhere.
    final class StockFeedCollectionView: UICollectionView {
        weak var coordinator: Coordinator?
        private var lastSize: CGSize = .zero
        private var wasAtBottomBeforeResize = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // The window's safe areas feed the rest insets; they only exist
            // once attached.
            coordinator?.windowChanged()
        }

        override func layoutSubviews() {
            if bounds.size != lastSize, lastSize != .zero {
                wasAtBottomBeforeResize = coordinator?.atBottomNow ?? false
            }
            // Cell placement must NEVER animate on ambient transactions: a
            // layout pass reached from inside a SwiftUI animated update (the
            // glass overlays' measurement probes, safe-area changes, any
            // withAnimation upstream) inherits that CA transaction, and
            // materialising cells visibly BOUNCE into place instead of just
            // being a scrolling list. Deliberate motion here is scroll
            // animation (contentOffset), which this does not touch.
            UIView.performWithoutAnimation {
                super.layoutSubviews()
            }
            if bounds.size != lastSize {
                let hadSize = lastSize != .zero
                lastSize = bounds.size
                if hadSize {
                    coordinator?.boundsHeightChanged(wasAtBottom: wasAtBottomBeforeResize)
                }
            }
            if bounds.height > 0, coordinator?.needsInitialAnchor == true {
                coordinator?.performInitialAnchor()
            }
            coordinator?.stickPinIfNeeded()
        }
    }
}
