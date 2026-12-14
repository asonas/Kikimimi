import Foundation

/// What one run of a program left behind.
struct ChildOutput: Sendable, Equatable {
    /// The exit status, or the negated signal number when a signal ended it.
    var status: Int32
    var stdout: Data
}

enum ChildProcessError: Error, Equatable {
    case launchFailed
    case timedOut
    case outputTooLarge
}

/// Runs one program to its end and gives back what it wrote to standard output. There is no shell, so nothing in an
/// argument is interpreted. Standard input is closed and standard error is dropped, so the program can never wait for
/// the user and no pipe fills behind it. It runs only with the environment it is given.
///
/// The program never outlives its caller's wait: a timeout, or cancelling the task, sends it SIGTERM, then SIGKILL after
/// `killGrace`, and the call ends once the program has exited.
enum ChildProcess {
    static func run(executable: URL, arguments: [String], environment: [String: String], workingDirectory: URL,
                    timeout: Duration, killGrace: Duration = .seconds(2), outputLimit: Int = 1_000_000) async throws -> ChildOutput {
        let child = Child(timeout: timeout, killGrace: killGrace, outputLimit: outputLimit) { process in
            process.executableURL = executable
            process.arguments = arguments
            process.environment = environment
            process.currentDirectoryURL = workingDirectory
        }
        return try await withTaskCancellationHandler { try await child.run() } onCancel: { child.stop(.cancelled) }
    }
}

private enum Stop: Sendable {
    case cancelled, timedOut, outputTooLarge

    var error: any Error {
        switch self {
        case .cancelled: CancellationError()
        case .timedOut: ChildProcessError.timedOut
        case .outputTooLarge: ChildProcessError.outputTooLarge
        }
    }
}

/// One run. Everything the reader, the termination handler, the timer and the cancellation handler share sits behind `lock`,
/// and `finish` resumes the continuation exactly once.
private final class Child: @unchecked Sendable {
    private let process = Process()
    private let stdout = Pipe()
    private let timeout: Duration
    private let killGrace: Duration
    private let outputLimit: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var launched = false
    private var exited = false
    private var status: Int32 = 0
    private var reachedEnd = false
    private var stopped: Stop?
    private var finished = false
    private var continuation: CheckedContinuation<ChildOutput, any Error>?
    private var timers: [Task<Void, Never>] = []

    init(timeout: Duration, killGrace: Duration, outputLimit: Int, configure: (Process) -> Void) {
        self.timeout = timeout; self.killGrace = killGrace; self.outputLimit = outputLimit
        configure(process)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = stdout
    }

    func run() async throws -> ChildOutput {
        try await withCheckedThrowingContinuation { start($0) }
    }

    func stop(_ reason: Stop) {
        lock.lock()
        guard stopped == nil, !finished else { lock.unlock(); return }
        stopped = reason
        let running = launched && !exited
        let onlyOutputIsAwaited = exited
        lock.unlock()
        if running { terminate() }
        // The program has gone and only the end of its output is awaited: a descendant that kept the pipe must not hold the
        // caller up past a timeout or a cancellation
        if onlyOutputIsAwaited { completeIfDone() }
    }

    private func start(_ continuation: CheckedContinuation<ChildOutput, any Error>) {
        lock.lock()
        // Cancelled before it began: the program never starts.
        if let stopped { lock.unlock(); continuation.resume(throwing: stopped.error); return }
        self.continuation = continuation
        lock.unlock()

        process.terminationHandler = { [self] process in
            exitedWith(process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus)
        }
        stdout.fileHandleForReading.readabilityHandler = { [self] handle in read(handle) }
        do { try process.run() } catch {
            conclude { .failure(ChildProcessError.launchFailed) }
            return
        }
        // The parent's copy of the write end would keep the pipe from ever reaching its end
        try? stdout.fileHandleForWriting.close()

        lock.lock()
        launched = true
        let stopWhileLaunching = stopped != nil && !exited
        lock.unlock()
        track(Task { [weak self, timeout] in
            guard (try? await Task.sleep(for: timeout)) != nil else { return }
            self?.stop(.timedOut)
        })
        if stopWhileLaunching { terminate() }
    }

    /// SIGTERM now, SIGKILL when the program has not gone after the grace period.
    private func terminate() {
        process.terminate()
        let pid = process.processIdentifier
        let kill = Task { [weak self, killGrace] in
            guard (try? await Task.sleep(for: killGrace)) != nil, let self, !self.hasExited else { return }
            Darwin.kill(pid, SIGKILL)
        }
        track(kill)
    }

    /// A timer is cancelled when the run ends; one made after it ended is cancelled at once.
    private func track(_ timer: Task<Void, Never>) {
        lock.lock()
        if finished { timer.cancel() } else { timers.append(timer) }
        lock.unlock()
    }

    private var hasExited: Bool { lock.withLock { exited } }

    private func read(_ handle: FileHandle) {
        let data = handle.availableData
        guard !data.isEmpty else {
            handle.readabilityHandler = nil
            lock.lock(); reachedEnd = true; lock.unlock()
            completeIfDone()
            return
        }
        // Past the limit what arrives is read and dropped, so the program is not held up and memory does not grow while it dies
        lock.lock()
        if buffer.count <= outputLimit { buffer.append(data) }
        let tooLarge = buffer.count > outputLimit
        lock.unlock()
        if tooLarge { stop(.outputTooLarge) }
    }

    private func exitedWith(_ status: Int32) {
        lock.lock(); exited = true; self.status = status; lock.unlock()
        completeIfDone()
    }

    /// Ends the run once the program has exited and, unless it was stopped, its output has been read to the end.
    private func completeIfDone() {
        conclude {
            if !exited { nil }
            else if let stopped { .failure(stopped.error) }
            else if reachedEnd { .success(ChildOutput(status: status, stdout: buffer)) }
            else { nil }
        }
    }

    /// Decides and records the end in one stretch under the lock, so a stop that comes in between cannot be overtaken by a
    /// result chosen before it. The continuation is resumed once, outside the lock.
    private func conclude(_ decide: () -> Result<ChildOutput, any Error>?) {
        lock.lock()
        guard !finished, let result = decide() else { lock.unlock(); return }
        finished = true
        let continuation = continuation
        self.continuation = nil
        let timers = timers
        self.timers = []
        lock.unlock()
        for timer in timers { timer.cancel() }
        stdout.fileHandleForReading.readabilityHandler = nil
        process.terminationHandler = nil
        continuation?.resume(with: result)
    }
}
