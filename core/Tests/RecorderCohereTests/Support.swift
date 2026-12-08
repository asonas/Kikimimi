import Darwin
import Foundation
import RecorderCore
import Testing

/// The process's memory as Activity Monitor counts it: now, and the most since launch. In MB.
func footprintMB() -> (now: Int, peak: Int) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    guard result == KERN_SUCCESS else { return (-1, -1) }
    return (Int(info.phys_footprint / 1_048_576), Int(info.ledger_phys_footprint_peak / 1_048_576))
}

func report(_ line: String) { FileHandle.standardError.write(Data("COHERE \(line)\n".utf8)) }

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func add() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

func eventually(_ predicate: () async -> Bool) async {
    let clock = ContinuousClock(), deadline = clock.now + .seconds(3)
    while clock.now < deadline { if await predicate() { return }; await Task.yield() }
    Issue.record("Timed out")
}

/// Nobody holds `slot`: a new holder gets it at once.
func expectFree(_ slot: ModelSlot) async {
    let acquired = Counter()
    let taking = Task { try await slot.acquire(); acquired.add() }
    let clock = ContinuousClock(), deadline = clock.now + .seconds(3)
    while clock.now < deadline, acquired.value == 0 { await Task.yield() }
    if acquired.value == 1 { await slot.release() } else { taking.cancel(); Issue.record("The slot is still held") }
}
