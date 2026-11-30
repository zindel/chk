import Darwin
import Foundation

/// Memory budget of a model job (the Swift twin of `python/chk/memguard.py`; same environment): `CHK_MEM_GB` (default 6) is
/// the MLX memory limit and the ceiling of the process's resident size, `CHK_MIN_FREE_GB` (default 1.5) the floor of
/// the system's available memory (free + inactive + speculative pages). A kernel panic on 2026-11-29 came from a
/// 12 GB model job next to a VM on a 16 GB Mac.
public enum MemoryGuard {
    public static let gib = Double(1 << 30)

    public static func env(_ name: String, default value: Double, _ environment: [String: String] = ProcessInfo.processInfo.environment) -> Double {
        environment[name].flatMap(Double.init) ?? value
    }

    public static var budgetGB: Double { env("CHK_MEM_GB", default: 6) }
    public static var minFreeGB: Double { env("CHK_MIN_FREE_GB", default: 1.5) }
    public static var budgetBytes: Int { Int(budgetGB * gib) }

    /// The MLX buffer cache: `CHK_CACHE_MB` (default 64), never more than a quarter of the budget or 1 GB.
    public static var cacheBytes: Int {
        min(Int(env("CHK_CACHE_MB", default: 64) * 1_048_576), Int(min(1, budgetGB / 4) * gib))
    }

    public static func residentGB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.resident_size) / gib : 0
    }

    public static func availableGB() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return .infinity }
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.speculative_count)
        return Double(pages) * Double(sysconf(_SC_PAGESIZE)) / gib
    }

    /// The reason to stop, or nil. The readers are parameters so that tests can fake them.
    public static func reason(
        resident: Double, available: Double, budget: Double = budgetGB, floor: Double = minFreeGB
    ) -> String? {
        if resident > budget {
            return String(format: "resident memory %.1f GB is over the budget of %.1f GB (CHK_MEM_GB)", resident, budget)
        }
        if available < floor {
            return String(format: "only %.1f GB of memory is available, the floor is %.1f GB (CHK_MIN_FREE_GB)", available, floor)
        }
        return nil
    }

    public static func currentReason() -> String? { reason(resident: residentGB(), available: availableGB()) }
}

public struct MemoryAbort: Error, CustomStringConvertible {
    public let message: String
    public var description: String { "memory guard: \(message)" }
}

/// A one-second watchdog for a job: sets `tripped`; the item loop calls `check()` between items. When the loop does not
/// react within `grace` seconds the process exits with status 75; `stop()` (the job is over) cancels that.
public final class MemoryWatchdog: @unchecked Sendable {
    public static let exitCode: Int32 = 75
    private let lock = NSLock()
    private var reasonText: String?
    private var stopped = false
    private let job: String
    private var timer: DispatchSourceTimer?

    /// Refuses to start (throws) when the available memory is already under the floor. `onExpire` is what happens when the
    /// grace period ends without a reaction (tests replace the exit).
    public init(
        job: String, interval: Double = 1, grace: Double = 8, sample: (() -> String?)? = nil,
        onExpire: @escaping @Sendable () -> Void = { exit(MemoryWatchdog.exitCode) }
    ) throws {
        self.job = job
        let sampler = sample ?? { MemoryGuard.currentReason() }
        if let r = sampler() { throw MemoryAbort(message: "\(job): \(r); not starting") }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "chk.memory-watchdog"))
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in
            guard let self, self.tripped == nil, let r = sampler() else { return }
            self.lock.withLock { self.reasonText = r }
            DispatchQueue.global().asyncAfter(deadline: .now() + grace) { [weak self] in
                guard let self, !self.lock.withLock({ self.stopped }) else { return }
                FileHandle.standardError.write(Data("memory guard: \(job): \(r); no reaction in \(Int(grace)) s, exiting\n".utf8))
                onExpire()
            }
        }
        t.resume()
        timer = t
    }

    deinit { timer?.cancel() }

    public var tripped: String? { lock.withLock { reasonText } }

    public func check() throws {
        if let r = tripped { throw MemoryAbort(message: "\(job): \(r)") }
    }

    /// The job finished (or reacted): nothing is left to watch, the process must not exit on the trip.
    public func stop() {
        lock.withLock { stopped = true }
        timer?.cancel()
    }
}
