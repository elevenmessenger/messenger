#if DEBUG
import Combine
import LChatCore
import SwiftUI
import UIKit

// The "completely fresh pane" (Paul, 2026-07-20): a from-scratch, STOCK,
// UNFLIPPED UICollectionView over the same ChatFeedModel, wearing none of the
// chat screen's clothes — no header glass, no composer glass, no
// ignoresSafeArea, no transforms, no gestures, no insets of ours. The UIKit
// dump proved every feed cell renders at full alpha with nothing layered
// above, so the wash must be born somewhere in what THIS pane leaves out. If
// this pane is crisp, the suspect pool is exactly the difference list, added
// back one at a time; if it's washed too, the cause sits below both (rows /
// hosting / app root).
//
// Rows follow the feed-lab ladder (/feedlab N); at the full experience (0)
// this pane shows rung 3 — real MessageBubbles, inert — so theme fills
// actually render. Opened with /freshpane from any chat. Read-only, Debug
// builds only.
struct FreshChatPane: View {
    let model: ChatFeedModel
    let hooks: FeedHooks
    let interaction: FeedInteraction
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            FreshList(model: model, hooks: hooks, interaction: interaction)
                .navigationTitle("Fresh pane")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }
}

private struct FreshList: UIViewRepresentable {
    let model: ChatFeedModel
    let hooks: FeedHooks
    let interaction: FeedInteraction

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model, hooks: hooks, interaction: interaction)
    }

    func makeUIView(context: Context) -> UICollectionView { context.coordinator.build() }

    func updateUIView(_ uiView: UICollectionView, context: Context) {
        context.coordinator.hooks = hooks
    }

    @MainActor
    final class Coordinator {
        let model: ChatFeedModel
        var hooks: FeedHooks
        let interaction: FeedInteraction
        private var cv: UICollectionView!
        private var dataSource: UICollectionViewDiffableDataSource<Int, Int64>!
        private var current: [ChatFeedModel.Message] = []
        private var cancellables = Set<AnyCancellable>()
        private var pinnedOnce = false

        init(model: ChatFeedModel, hooks: FeedHooks, interaction: FeedInteraction) {
            self.model = model
            self.hooks = hooks
            self.interaction = interaction
        }

        func build() -> UICollectionView {
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                              heightDimension: .estimated(60))
            let item = NSCollectionLayoutItem(layoutSize: size)
            let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
            let layout = UICollectionViewCompositionalLayout(
                section: NSCollectionLayoutSection(group: group))
            let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
            cv.allowsSelection = false
            self.cv = cv

            let registration = UICollectionView.CellRegistration<UICollectionViewCell, Int64> {
                [weak self] cell, _, id in
                guard let self, let idx = self.index(of: id) else {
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
                    // The top rungs IN the stock container: the full
                    // interactive row (gestures, overlays, image loading,
                    // long-press menu at 0) — the rows-vs-dressing bisect.
                    // Media taps act on the chat screen behind this cover;
                    // that's fine for a lab.
                    cell.contentConfiguration = UIHostingConfiguration {
                        FeedMessageRow(message: m, previous: prev,
                                       hooks: self.hooks, interaction: self.interaction,
                                       includeActions: level == 0)
                            .id(m.id)
                    }.margins(.all, 0)
                }
            }
            dataSource = UICollectionViewDiffableDataSource<Int, Int64>(collectionView: cv) {
                cv, indexPath, id in
                cv.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
            }

            model.$messages
                .removeDuplicates()
                .sink { [weak self] in self?.set($0) }
                .store(in: &cancellables)
            NotificationCenter.default.publisher(for: FeedLab.changed)
                .sink { [weak self] _ in self?.reconfigureAll() }
                .store(in: &cancellables)
            return cv
        }

        private func index(of id: Int64) -> Int? {
            var lo = 0, hi = current.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if current[mid].id == id { return mid }
                if current[mid].id < id { lo = mid + 1 } else { hi = mid - 1 }
            }
            return nil
        }

        private func set(_ new: [ChatFeedModel.Message]) {
            current = new
            var snap = NSDiffableDataSourceSnapshot<Int, Int64>()
            snap.appendSections([0])
            snap.appendItems(new.map(\.id)) // natural order: oldest at the top
            dataSource.apply(snap, animatingDifferences: false)
            // One stock bottom-scroll on first content — this pane makes no
            // other scroll decisions, ever.
            if !pinnedOnce, !new.isEmpty {
                pinnedOnce = true
                let last = IndexPath(item: new.count - 1, section: 0)
                DispatchQueue.main.async { [weak self] in
                    self?.cv.scrollToItem(at: last, at: .bottom, animated: false)
                }
            }
        }

        private func reconfigureAll() {
            var snap = dataSource.snapshot()
            snap.reconfigureItems(snap.itemIdentifiers)
            dataSource.apply(snap, animatingDifferences: false)
        }
    }
}
#endif
