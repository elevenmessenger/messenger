import SwiftUI

// 🤖 The brand smoke-and-motes scene as a standalone, self-driving surface —
// the same scene as web's bootscene.js (the home loader / ambient haze). The
// particle system itself lives in CreateSpaceView.swift (AmbientField +
// AmbientCanvas, "home's bootscene, the quiet sibling"); this wrapper adds
// only a driver so any transition can drop the scene in without borrowing the
// create-space model. First use: iOS's space switch fades through it while
// the next space's chats load. The Mac could adopt it later (its sidebar +
// detail switch is a different shape).
public struct SmokeSceneView: View {
    @StateObject private var driver = SmokeSceneDriver()

    public init() {}

    public var body: some View {
        // Measured full-bleed so motes genuinely rise from below the physical
        // screen edge (the same lesson as CreateSpaceView's stage sizing).
        GeometryReader { geo in
            AmbientCanvas(field: driver.field, tick: driver.tick)
                .onAppear {
                    driver.size = geo.size
                    driver.start()
                }
                .onChange(of: geo.size) { _, s in driver.size = s }
                .onDisappear { driver.stop() }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

/// The scene's 60Hz heartbeat. An explicit Timer, not TimelineView(.animation),
/// for the same reason CreateSpaceModel drives its sim with one: TimelineView
/// silently stopped ticking on device and the smoke froze. The published tick
/// is what forces the Canvas to redraw (the field is a class — an identical
/// reference frame-to-frame would skip the redraw).
@MainActor
final class SmokeSceneDriver: ObservableObject {
    @Published private(set) var tick = 0
    let field = AmbientField()
    var size: CGSize = .zero
    private var timer: Timer?
    private var lastT: TimeInterval?

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Date().timeIntervalSinceReferenceDate
                let dt = min(0.1, max(0, now - (self.lastT ?? now)))
                self.lastT = now
                self.field.step(dt: dt, size: self.size)
                self.tick &+= 1
            }
        }
        // .common so the scene keeps drifting through any gesture tracking.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        lastT = nil
    }
}
