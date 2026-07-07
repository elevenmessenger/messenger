import SwiftUI

// 🤖 The jump wave, shared by both platforms: the message a quote-tap or a
// search hit landed on asks for attention like ONE minion in a crowd of
// minions — a small tiptoe and a gentle wag, not a performance. Every row
// runs the animator on the shared tick; non-targets wave by zero.
public struct JumpWave: ViewModifier {
    let on: Bool
    let tick: Int

    public init(on: Bool, tick: Int) {
        self.on = on
        self.tick = tick
    }

    struct Pose {
        var angle = 0.0
        var scale = 1.0
    }

    public func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: Pose(), trigger: tick) { view, pose in
                view
                    .rotationEffect(.degrees(on ? pose.angle : 0), anchor: .bottom)
                    .scaleEffect(x: 1, y: on ? pose.scale : 1, anchor: .bottom)
            } keyframes: { _ in
                KeyframeTrack(\.angle) {      // a gentle wag that settles
                    CubicKeyframe(0, duration: 0.10)
                    CubicKeyframe(2.2, duration: 0.14)
                    CubicKeyframe(-2.2, duration: 0.16)
                    CubicKeyframe(1.6, duration: 0.16)
                    CubicKeyframe(-1.0, duration: 0.16)
                    CubicKeyframe(0, duration: 0.22)
                }
                KeyframeTrack(\.scale) {      // barely on tiptoes
                    CubicKeyframe(1.015, duration: 0.16)
                    CubicKeyframe(1.015, duration: 0.52)
                    CubicKeyframe(1.0, duration: 0.24)
                }
            }
    }
}

extension View {
    /// Wave when `on` (this row is the jump target) and `tick` bumps.
    public func jumpWave(on: Bool, tick: Int) -> some View {
        modifier(JumpWave(on: on, tick: tick))
    }
}
