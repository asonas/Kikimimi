import Foundation

/// Calls `notify` once when the user's own audio has been missing for `delay`, and `withdraw` when that outage is over.
/// `.silent` is not an outage: the user may just not be speaking.
@MainActor public final class MicrophoneOutage {
    private let delay: Duration
    private let notify: @MainActor () -> Void
    private let withdraw: @MainActor () -> Void
    private var pending: Task<Void, Never>?
    private var notified = false

    public init(delay: Duration = .seconds(10), notify: @escaping @MainActor () -> Void,
                withdraw: @escaping @MainActor () -> Void) {
        self.delay = delay; self.notify = notify; self.withdraw = withdraw
    }

    public func phaseChanged(_ phase: RecordingPhase) {
        if case .recording(let recording) = phase {
            switch recording.health.me {
            case .reconnecting, .digitallySilent, .failed:
                guard pending == nil, !notified else { return }
                let delay = delay
                pending = Task { [weak self] in
                    do { try await Task.sleep(for: delay) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    pending = nil; notified = true
                    notify()
                }
                return
            default: break
            }
        }
        pending?.cancel(); pending = nil
        if notified { notified = false; withdraw() }
    }

    deinit { pending?.cancel() }
}
