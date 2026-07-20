import XCTest
@testable import LChatCore

// 🤖 The refresh gate's contract: overlapping calls collapse into exactly
// one trailing rerun (not zero — a frame that arrives mid-pass must still
// produce a fresh pass; not N — the stampede was the bug), and sequential
// calls each run.
@MainActor
final class CoalescedRunnerTests: XCTestCase {
    func testSequentialCallsEachRun() async {
        let runner = CoalescedRunner()
        var passes = 0
        await runner.run { passes += 1 }
        await runner.run { passes += 1 }
        XCTAssertEqual(passes, 2)
    }

    func testOverlappingCallsCollapseToOneTrailingRerun() async {
        let runner = CoalescedRunner()
        var passes = 0
        var blocked = false
        var release: CheckedContinuation<Void, Never>?
        // First pass blocks inside the runner so the overlapping calls below
        // genuinely arrive mid-pass; the trailing rerun (same closure) must
        // not block again.
        let first = Task { @MainActor in
            await runner.run {
                passes += 1
                if !blocked {
                    blocked = true
                    await withCheckedContinuation { release = $0 }
                }
            }
        }
        while release == nil { await Task.yield() }
        // Three calls while the pass is running — all coalesce into ONE rerun.
        for _ in 0..<3 {
            await runner.run { passes += 1 }
        }
        XCTAssertEqual(passes, 1, "mid-pass calls must return immediately, not run")
        release?.resume()
        _ = await first.value
        XCTAssertEqual(passes, 2, "exactly one trailing rerun after the pass ends")
    }
}
