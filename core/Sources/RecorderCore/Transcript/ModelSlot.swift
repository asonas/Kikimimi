import Foundation

/// One speech model in memory at a time across the app, whatever the engine: a second large model doubles memory and
/// contends for the ANE/GPU during a call. Waiters are served in order; a cancelled waiter leaves the line.
/// Only engines use it, one `release()` per successful `acquire()`.
public actor ModelSlot {
    private var held = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    public init() {}
    public var waiting: Int { waiters.count }

    public func acquire() async throws {
        try Task.checkCancellation()
        if !held { held = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.leave(id) }
        }
    }

    public func release() {
        if waiters.isEmpty { held = false } else { waiters.removeFirst().continuation.resume() }
    }

    private func leave(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }
}
