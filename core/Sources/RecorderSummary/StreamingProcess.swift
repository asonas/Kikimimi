import Foundation

enum StreamingProcessError: Error, Equatable {
    case launchFailed
    case inputClosed
}

/// A program that stays running while the app talks to it in lines: one line in on standard input for each message, one
/// line out on standard output for each thing it reports. There is no shell, so nothing in an argument is interpreted.
/// Standard error is dropped, so no pipe fills behind the program. It runs only with the environment it is given.
///
/// Output is cut into lines on the newline byte before anything is decoded, so a character split between two reads stays
/// whole. A line longer than `lineLimit` is dropped up to its newline, so a runaway line cannot grow memory without bound.
/// Writing to a program that has gone throws instead of raising SIGPIPE, which would end the app.
final class StreamingProcess: @unchecked Sendable {
    /// Each line without its newline, in order. Finishes at the end of the output.
    let lines: AsyncStream<Data>

    private let output: AsyncStream<Data>.Continuation
    private let process = Process()
    private let stdin = Pipe()
    private let stdout = Pipe()
    private let lineLimit: Int
    /// Writes and the close of standard input run here in the order they were asked for. A write waits while the program
    /// is slow to read a long line, and a close asked for meanwhile must not cut it in two.
    private let input = DispatchQueue(label: "as.ason.Kikimimi.StreamingProcess.input")
    private var inputHandle: FileHandle?
    // Touched only by the reading handler, which runs one read at a time
    private var partial = Data()
    private var discarding = false

    private let lock = NSLock()
    private var exited = false
    private var exitWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    init(executable: URL, arguments: [String], environment: [String: String], workingDirectory: URL,
         lineLimit: Int = 8_000_000) throws {
        self.lineLimit = lineLimit
        (lines, output) = AsyncStream<Data>.makeStream()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = workingDirectory
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        inputHandle = stdin.fileHandleForWriting

        process.terminationHandler = { [self] process in
            process.terminationHandler = nil
            exitedNow()
        }
        stdout.fileHandleForReading.readabilityHandler = { [self] handle in read(handle) }
        do { try process.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            output.finish()
            throw StreamingProcessError.launchFailed
        }
        // The parent's copies of the program's ends: one would keep the output from ever ending, the other would let a
        // write to a program that has gone fill the pipe instead of failing
        try? stdout.fileHandleForWriting.close()
        try? stdin.fileHandleForReading.close()
    }

    var hasExited: Bool { lock.withLock { exited } }

    /// Sends `line` and a newline. Waits while the program is slow to read; throws once it has gone or the input was closed.
    func write(_ line: Data) throws {
        try input.sync {
            guard let inputHandle else { throw StreamingProcessError.inputClosed }
            try inputHandle.write(contentsOf: line + [0x0A])
        }
    }

    /// The end of the input, after the writes already asked for. Returns at once.
    func closeInput() {
        input.async { [self] in
            try? inputHandle?.close()
            inputHandle = nil
        }
    }

    /// true once the program has exited, false when `timeout` passed first.
    func waitForExit(timeout: Duration) async -> Bool {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            lock.lock()
            guard !exited else { lock.unlock(); continuation.resume(returning: true); return }
            exitWaiters[id] = continuation
            lock.unlock()
            Task { [self] in
                try? await Task.sleep(for: timeout)
                let waiter = lock.withLock { exitWaiters.removeValue(forKey: id) }
                waiter?.resume(returning: false)
            }
        }
    }

    /// SIGTERM, then SIGKILL when the program has not gone after `grace`. Returns once it has gone, or `grace` after SIGKILL
    /// for a program the kernel holds. Safe to call more than once.
    func terminate(grace: Duration) async {
        guard !hasExited else { return }
        process.terminate()
        guard !(await waitForExit(timeout: grace)) else { return }
        let pid = process.processIdentifier
        if !hasExited { kill(pid, SIGKILL) }
        _ = await waitForExit(timeout: grace)
    }

    private func exitedNow() {
        lock.lock()
        exited = true
        let waiters = exitWaiters
        exitWaiters = [:]
        lock.unlock()
        for waiter in waiters.values { waiter.resume(returning: true) }
        closeInput()
    }

    private func read(_ handle: FileHandle) {
        let chunk = handle.availableData
        guard !chunk.isEmpty else {
            handle.readabilityHandler = nil
            // A last line the program ended without a newline is still a line
            if !discarding, !partial.isEmpty { output.yield(partial) }
            partial = Data()
            output.finish()
            return
        }
        var start = chunk.startIndex
        while let newline = chunk[start...].firstIndex(of: 0x0A) {
            if discarding {
                discarding = false
            } else {
                partial.append(chunk[start..<newline])
                if partial.count <= lineLimit { output.yield(partial) }
                partial = Data()
            }
            start = chunk.index(after: newline)
        }
        guard !discarding else { return }
        partial.append(chunk[start...])
        if partial.count > lineLimit {
            partial = Data()
            discarding = true
        }
    }
}
