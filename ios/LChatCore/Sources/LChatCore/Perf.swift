import Foundation

// 🤖 DEBUG breadcrumb sink for the hitch hunt: core code notes what it runs on
// the main thread (and how long it took) into whatever the app installs —
// on iOS that's HitchLogger, whose display link stamps every dropped frame
// with the notes that preceded it. No sink (every release build) = no-op:
// labels are @autoclosure, so not even the strings are built.
public enum Perf {
    /// Installed by the app target in DEBUG (LChatApp → HitchLogger.note).
    /// Main-thread only — everything noted here runs on the main actor.
    public static var sink: ((String) -> Void)?

    @MainActor public static func note(_ message: @autoclosure () -> String) {
        sink?(message())
    }

    /// Run `body` on the main actor, noting its duration when a sink is on.
    @MainActor
    @discardableResult
    public static func timed<T>(_ label: @autoclosure () -> String, _ body: () -> T) -> T {
        guard let sink else { return body() }
        let t0 = CFAbsoluteTimeGetCurrent()
        let out = body()
        sink("\(label()) \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000))ms")
        return out
    }
}
