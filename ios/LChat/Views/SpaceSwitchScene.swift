import LChatCore
import SwiftUI

// 🤖 Switching spaces fades through the brand's smoke-and-motes scene instead
// of flashing a spinner: the current chat list fades out under the scene, the
// store swap happens at full cover, the smoke plays while the new space's
// chats load (a small spinner joins only if that takes a while), and the new
// list fades back in as the scene dissolves. The scene itself is
// SmokeSceneView (LChatCore) — web bootscene.js's native twin.
@MainActor
final class SpaceSwitchModel: ObservableObject {
    @Published private(set) var active = false   // scene mounted at all
    @Published private(set) var covered = false  // overlay at full opacity
    @Published private(set) var spinner = false  // the slow-load spinner, over the scene

    // The choreography: a quick fade in, hold the smoke at least the minimum
    // beat once covered (so an instant load still reads as one crossfade
    // through smoke, not a flash), spinner only past ~2s, and a hard cap so a
    // hung load can never trap anyone in smoke — past it the reveal happens
    // regardless and whatever loading/empty state exists today shows beneath.
    // Timings tuned on device with Paul, twice: the first cut (0.3/0.35/0.75)
    // read as sluggish, the second (0.18/0.25/0.4) still sat too long — the
    // switch is a quick BLINK of smoke, not a scene to watch.
    static let cover = 0.12
    static let reveal = 0.18
    static let minBeat = 0.15
    static let spinnerAfter = 2.0
    static let maxWait = 10.0

    private var run: Task<Void, Never>?

    /// Start the transition. `swap` performs the actual instance switch and
    /// returns the fresh store to watch — called only once the scene fully
    /// covers the old list, so the outgoing space visibly fades into smoke
    /// rather than being yanked out from under the fade.
    func begin(swap: @escaping @MainActor () -> ThreadStore?) {
        run?.cancel()
        spinner = false
        // A re-select while a transition is still up keeps the cover it has
        // (resetting to transparent would flash the half-loaded list).
        let alreadyCovered = active && covered
        active = true
        run = Task { @MainActor [weak self] in
            guard let self else { return }
            if !alreadyCovered {
                // Mount at opacity 0 for a tick first, or the fade-in is skipped.
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: Self.cover)) { self.covered = true }
                try? await Task.sleep(for: .seconds(Self.cover))
                guard !Task.isCancelled else { return }
            }

            let began = Date()
            let store = swap()
            // "Settled" = the new store's refresh ran and finished (loading
            // rose then fell), errored before it could start, or rows landed —
            // failure settles too, so the empty/error state is reachable.
            var sawLoading = false
            while !Task.isCancelled {
                let elapsed = Date().timeIntervalSince(began)
                if let store {
                    if store.loading { sawLoading = true }
                }
                let settled = store == nil
                    || store!.loadError != nil
                    || (sawLoading && !store!.loading)
                    || !store!.threads.isEmpty
                if !self.spinner, !settled, elapsed >= Self.spinnerAfter {
                    withAnimation(.easeInOut(duration: 0.25)) { self.spinner = true }
                }
                if (settled && elapsed >= Self.minBeat) || elapsed >= Self.maxWait { break }
                try? await Task.sleep(for: .milliseconds(40))
            }
            guard !Task.isCancelled else { return }

            withAnimation(.easeInOut(duration: Self.reveal)) {
                self.covered = false
                self.spinner = false
            }
            try? await Task.sleep(for: .seconds(Self.reveal))
            if !Task.isCancelled { self.active = false }
        }
    }
}

/// The full-screen transition surface RootView overlays on the chat list: an
/// opaque background (so nothing beneath flashes) carrying the smoke scene,
/// plus the sanctioned late-load spinner — it sits on a transition surface,
/// never over content someone is reading. Reduce Motion drops the drifting
/// particles and keeps the plain crossfade.
struct SpaceSwitchOverlay: View {
    @ObservedObject var model: SpaceSwitchModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if model.active {
            ZStack {
                Color(.systemBackground).ignoresSafeArea()
                // Well under full strength: the shared AmbientField is tuned
                // for the create-space stage, where the scene IS the show —
                // as a transition it should barely be there.
                if !reduceMotion { SmokeSceneView().opacity(0.45) }
                if model.spinner {
                    ProgressView()
                        .accessibilityLabel("Loading chats")
                }
            }
            .opacity(model.covered ? 1 : 0)
            // Inert the moment the reveal starts, so the incoming list is
            // immediately tappable under the dissolving smoke.
            .allowsHitTesting(model.covered)
        }
    }
}
