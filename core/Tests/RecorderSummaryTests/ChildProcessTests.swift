import Foundation
import Testing
@testable import RecorderSummary

private let scratch = FileManager.default.temporaryDirectory

private func run(_ path: String, _ arguments: [String] = [], environment: [String: String] = [:], timeout: Duration = .seconds(10),
                 killGrace: Duration = .milliseconds(300), outputLimit: Int = 1_000_000) async throws -> ChildOutput {
    try await ChildProcess.run(executable: URL(fileURLWithPath: path), arguments: arguments, environment: environment,
                               workingDirectory: scratch, timeout: timeout, killGrace: killGrace, outputLimit: outputLimit)
}

/// A shell script that writes its own pid to `pidFile`, then runs `body`. The pid is a program the test has to see gone.
private func script(_ body: String, pidFile: URL, timeout: Duration = .seconds(10), killGrace: Duration = .milliseconds(300)) async throws -> ChildOutput {
    try await run("/bin/sh", ["-c", "echo $$ > \"$0\"; " + body, pidFile.path], timeout: timeout, killGrace: killGrace)
}

private func pidFile() -> URL { scratch.appendingPathComponent("kikimimi-child-\(UUID().uuidString).pid") }

private func pid(in file: URL) async -> pid_t? {
    for _ in 0..<400 {
        if let text = try? String(contentsOf: file, encoding: .utf8), let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { return pid }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return nil
}

private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

@Test func theOutputAndTheExitStatusComeBack() async throws {
    let output = try await run("/bin/sh", ["-c", "printf hello; exit 3"])
    #expect(output.status == 3)
    #expect(String(decoding: output.stdout, as: UTF8.self) == "hello")
}

@Test func aSignalThatEndsTheProgramComesBackAsANegativeStatus() async throws {
    #expect(try await run("/bin/sh", ["-c", "kill -9 $$"]).status == -9)
}

@Test func aShellNeverReadsTheArguments() async throws {
    let output = try await run("/bin/echo", ["$(touch /tmp/never)", ";", "`id`", "*"])
    #expect(String(decoding: output.stdout, as: UTF8.self) == "$(touch /tmp/never) ; `id` *\n")
}

@Test func outputLargerThanAPipeIsReadWhileTheProgramRuns() async throws {
    let output = try await run("/bin/dd", ["if=/dev/zero", "bs=1024", "count=300"])
    #expect(output.status == 0)
    #expect(output.stdout.count == 300 * 1024)
}

@Test func outputPastTheLimitStopsTheProgram() async {
    await #expect(throws: ChildProcessError.outputTooLarge) {
        try await run("/bin/dd", ["if=/dev/zero", "bs=1024", "count=3000"], outputLimit: 100_000)
    }
}

@Test func standardInputIsClosedSoAProgramThatReadsItEndsAtOnce() async throws {
    let output = try await run("/bin/cat", timeout: .seconds(5))
    #expect(output.status == 0)
    #expect(output.stdout.isEmpty)
}

@Test func theProgramGetsOnlyTheEnvironmentItWasGiven() async throws {
    let output = try await run("/usr/bin/env", environment: ["ONLY": "this"])
    let text = String(decoding: output.stdout, as: UTF8.self)
    #expect(text.contains("ONLY=this"))
    #expect(!text.contains("HOME="))
}

@Test func theProgramRunsInTheFolderItWasGiven() async throws {
    let output = try await run("/bin/pwd")
    let printed = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(URL(fileURLWithPath: printed).resolvingSymlinksInPath() == scratch.resolvingSymlinksInPath())
}

@Test func aProgramThatCannotBeStartedThrows() async {
    await #expect(throws: ChildProcessError.launchFailed) { try await run("/nonexistent/claude") }
}

@Test func aTimeoutEndsAProgramThatWouldRunOn() async throws {
    let file = pidFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let started = ContinuousClock.now
    await #expect(throws: ChildProcessError.timedOut) { try await script("exec /bin/sleep 30", pidFile: file, timeout: .milliseconds(500)) }
    #expect(ContinuousClock.now - started < .seconds(5))
    let pid = try #require(await pid(in: file))
    #expect(!isAlive(pid))
}

@Test func aProgramThatIgnoresTheFirstSignalIsKilledAfterTheGracePeriod() async throws {
    let file = pidFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let started = ContinuousClock.now
    await #expect(throws: ChildProcessError.timedOut) {
        // The trap is set before the pid is written, so a pid that can be read is one that ignores SIGTERM
        try await run("/bin/sh", ["-c", "trap '' TERM; echo $$ > \"$0\"; while :; do /bin/sleep 0.1; done", file.path],
                      timeout: .milliseconds(300), killGrace: .milliseconds(300))
    }
    let elapsed = ContinuousClock.now - started
    #expect(elapsed >= .milliseconds(550), "SIGKILL waited out the grace period")
    #expect(elapsed < .seconds(5))
    let pid = try #require(await pid(in: file))
    #expect(!isAlive(pid))
}

@Test func aDescendantThatKeepsTheOutputOpenDoesNotHoldUpATimeoutOnceTheProgramHasGone() async {
    let started = ContinuousClock.now
    await #expect(throws: ChildProcessError.timedOut) {
        try await run("/bin/sh", ["-c", "/bin/sleep 5 & exit 0"], timeout: .milliseconds(500))
    }
    #expect(ContinuousClock.now - started < .seconds(3))
}

@Test func cancellingTheTaskEndsTheProgramAndThrowsACancellation() async throws {
    let file = pidFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let task = Task { try await script("exec /bin/sleep 30", pidFile: file) }
    let pid = try #require(await pid(in: file))
    #expect(isAlive(pid))
    task.cancel()
    let result = await task.result
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(!isAlive(pid))
}

@Test func aTaskCancelledBeforeItBeginsNeverStartsTheProgram() async {
    let file = pidFile()
    defer { try? FileManager.default.removeItem(at: file) }
    let task = Task {
        while !Task.isCancelled { await Task.yield() }
        return try await script("exec /bin/sleep 30", pidFile: file)
    }
    task.cancel()
    let result = await task.result
    #expect(throws: CancellationError.self) { try result.get() }
    #expect(!FileManager.default.fileExists(atPath: file.path))
}
