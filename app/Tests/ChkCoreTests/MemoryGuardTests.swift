import Foundation
import Testing

@testable import ChkCore

@Suite struct MemoryGuardTests {
    @Test func theReasonNamesTheBudgetOrTheFloor() {
        #expect(MemoryGuard.reason(resident: 1, available: 8, budget: 6, floor: 1.5) == nil)
        #expect(MemoryGuard.reason(resident: 6.5, available: 8, budget: 6, floor: 1.5)?.contains("over the budget of 6.0 GB") == true)
        #expect(MemoryGuard.reason(resident: 1, available: 1.0, budget: 6, floor: 1.5)?.contains("only 1.0 GB") == true)
    }

    @Test func theEnvironmentSetsBudgetAndFloor() {
        #expect(MemoryGuard.env("CHK_MEM_GB", default: 6, ["CHK_MEM_GB": "3.5"]) == 3.5)
        #expect(MemoryGuard.env("CHK_MEM_GB", default: 6, ["CHK_MEM_GB": "junk"]) == 6)
        #expect(MemoryGuard.env("CHK_MIN_FREE_GB", default: 1.5, [:]) == 1.5)
    }

    @Test func theSystemReadersReturnPlausibleNumbers() {
        #expect(MemoryGuard.residentGB() > 0.001 && MemoryGuard.residentGB() < 64)
        #expect(MemoryGuard.availableGB() > 0)
    }

    @Test func aWatchdogTripsAndTheLoopStops() async throws {
        final class Box: @unchecked Sendable { var low = false }
        let box = Box()
        let w = try MemoryWatchdog(job: "t", interval: 0.01, grace: 60, sample: { box.low ? "only 0.5 GB of memory is available" : nil })
        try w.check()
        box.low = true
        var stopped = false
        for _ in 0..<200 {
            do { try w.check() } catch let e as MemoryAbort {
                stopped = e.message.contains("only 0.5 GB")
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(stopped)
    }

    @Test func aWatchdogRefusesToStartWhenMemoryIsAlreadyShort() {
        #expect(throws: MemoryAbort.self) { try MemoryWatchdog(job: "t", sample: { "only 0.1 GB of memory is available" }) }
    }

    /// The hard exit is for a loop that does not react; one that finished (or stopped the watchdog) must not be killed.
    @Test func theHardExitFollowsATripUnlessTheJobStoppedTheWatchdog() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func bump() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }
        let low = Counter()  // above zero: memory is short
        let ignored = Counter(), stopped = Counter()
        let a = try MemoryWatchdog(
            job: "a", interval: 0.01, grace: 0.1, sample: { low.value > 0 ? "low" : nil }, onExpire: { ignored.bump() })
        let b = try MemoryWatchdog(
            job: "b", interval: 0.01, grace: 0.1, sample: { low.value > 0 ? "low" : nil }, onExpire: { stopped.bump() })
        low.bump()
        try await Task.sleep(nanoseconds: 50_000_000)
        b.stop()  // reacted and finished before the grace period ended
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(ignored.value == 1)  // nobody reacted: the process would have exited
        #expect(stopped.value == 0)
        withExtendedLifetime(a) {}
    }
}
