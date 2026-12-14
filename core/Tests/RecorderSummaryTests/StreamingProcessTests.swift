import Foundation
import Testing
@testable import RecorderSummary

private func shell(_ script: String, lineLimit: Int = 8_000_000) throws -> StreamingProcess {
    try StreamingProcess(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], environment: [:],
                         workingDirectory: FileManager.default.temporaryDirectory, lineLimit: lineLimit)
}

private func text(_ line: Data) -> String { String(decoding: line, as: UTF8.self) }

private func allLines(_ process: StreamingProcess) async -> [String] {
    var lines: [String] = []
    for await line in process.lines { lines.append(text(line)) }
    return lines
}

@Test func linesAreCutOnTheNewlineEvenWhenACharacterArrivesInTwoReads() async throws {
    // 会議 is E4 BC 9A E8 AD B0: the first read ends inside its first character
    let process = try shell(#"printf '\344\274'; sleep 0.2; printf '\232\350\255\260\n2行目\n3'; sleep 0.2; printf '行目\n'"#)
    #expect(await allLines(process) == ["会議", "2行目", "3行目"])
}

@Test func whatIsWrittenGoesInAsOneLineEach() async throws {
    let process = try StreamingProcess(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], environment: [:],
                                       workingDirectory: FileManager.default.temporaryDirectory)
    try process.write(Data("最初の行".utf8))
    try process.write(Data(#"{"type":"user"}"#.utf8))
    process.closeInput()
    #expect(await allLines(process) == ["最初の行", #"{"type":"user"}"#])
    #expect(await process.waitForExit(timeout: .seconds(5)))
}

@Test func aLineLongerThanTheLimitIsDroppedUpToItsNewline() async throws {
    // 200,000 bytes arrive over several reads, so the drop has to carry across them
    let process = try shell("echo first; dd if=/dev/zero bs=1000 count=200 2>/dev/null | tr '\\000' a; echo; echo last",
                            lineLimit: 1000)
    #expect(await allLines(process) == ["first", "last"])
}

@Test func writingToAProgramThatClosedItsInputThrowsAndTheAppLivesOn() async throws {
    let process = try shell("exec 0<&-; echo closed; exec /bin/sleep 5")
    var lines = process.lines.makeAsyncIterator()
    #expect(await lines.next().map(text) == "closed")
    // Without F_SETNOSIGPIPE this write would raise SIGPIPE and end the test runner
    #expect(throws: (any Error).self) { try process.write(Data("届かない".utf8)) }
    await process.terminate(grace: .milliseconds(300))
}

@Test func writingAfterTheProgramHasExitedThrows() async throws {
    let process = try shell("exit 0")
    #expect(await process.waitForExit(timeout: .seconds(5)))
    #expect(throws: (any Error).self) { try process.write(Data("届かない".utf8)) }
}

@Test func terminateKillsAProgramThatIgnoresTheFirstSignal() async throws {
    let process = try shell("trap '' TERM; echo ready; while :; do /bin/sleep 0.1; done")
    var lines = process.lines.makeAsyncIterator()
    #expect(await lines.next().map(text) == "ready")
    let started = ContinuousClock.now
    await process.terminate(grace: .milliseconds(300))
    let elapsed = ContinuousClock.now - started
    #expect(process.hasExited)
    #expect(elapsed >= .milliseconds(300), "SIGKILL waited out the grace period")
    #expect(elapsed < .seconds(3))
    #expect(await lines.next() == nil)
}

@Test func terminateReturnsAtOnceForAProgramThatHasGone() async throws {
    let process = try shell("exit 0")
    #expect(await process.waitForExit(timeout: .seconds(5)))
    let started = ContinuousClock.now
    await process.terminate(grace: .seconds(5))
    await process.terminate(grace: .seconds(5))
    #expect(ContinuousClock.now - started < .seconds(1))
}

@Test func waitingForExitGivesUpAfterTheTimeout() async throws {
    let process = try shell("exec /bin/sleep 5")
    #expect(await process.waitForExit(timeout: .milliseconds(100)) == false)
    await process.terminate(grace: .milliseconds(300))
    #expect(process.hasExited)
}

@Test func aStreamingProgramThatCannotBeStartedThrows() {
    #expect(throws: StreamingProcessError.launchFailed) {
        try StreamingProcess(executable: URL(fileURLWithPath: "/nonexistent/claude"), arguments: [], environment: [:],
                             workingDirectory: FileManager.default.temporaryDirectory)
    }
}
