import Foundation
import Testing
@testable import RecorderCore

@MainActor private final class OutageProbe {
    var posts = 0
    var withdrawals = 0
    lazy var outage = MicrophoneOutage(delay: .milliseconds(100), notify: { [weak self] in self?.posts += 1 },
                                     withdraw: { [weak self] in self?.withdrawals += 1 })
    let ref = SessionRef(id: UUID(), folder: .init(url: URL(fileURLWithPath: "/unused")))

    func phase(_ me: TrackHealth, remote: TrackHealth = .live) -> RecordingPhase {
        .recording(.init(ref: ref, startedAt: .distantPast, health: .init(me: me, remote: remote)))
    }

    func awaitPost(repeating health: TrackHealth = .reconnecting, alternating: Bool = false) async {
        let deadline = ContinuousClock.now + .seconds(3)
        var alternate = false
        while posts == 0, ContinuousClock.now < deadline {
            outage.phaseChanged(phase(alternating && alternate ? .digitallySilent : health))
            alternate.toggle()
            await Task.yield()
        }
        #expect(posts == 1)
    }

    func settle() async throws { try await Task.sleep(for: .milliseconds(250)) }
}

@Test @MainActor func microphoneOutagePostsOnceDespiteRepeatedPhases() async throws {
    let probe = OutageProbe()
    await probe.awaitPost()
    for _ in 0..<20 { probe.outage.phaseChanged(probe.phase(.reconnecting)) }
    try await probe.settle()
    #expect(probe.posts == 1)
    #expect(probe.withdrawals == 0)
    probe.outage.phaseChanged(.idle)
    #expect(probe.withdrawals == 1)
}

@Test @MainActor func microphoneOutageKeepsItsDeadlineAcrossUnhealthyStates() async throws {
    let probe = OutageProbe()
    await probe.awaitPost(alternating: true)
    probe.outage.phaseChanged(probe.phase(.failed(.init(code: .deviceLost, message: "gone"))))
    try await probe.settle()
    #expect(probe.posts == 1)
    probe.outage.phaseChanged(.idle)
}

@Test @MainActor func microphoneRecoveryBeforeDeadlineDoesNotPostOrWithdraw() async throws {
    let probe = OutageProbe()
    probe.outage.phaseChanged(probe.phase(.reconnecting))
    probe.outage.phaseChanged(probe.phase(.live))
    try await probe.settle()
    #expect(probe.posts == 0)
    #expect(probe.withdrawals == 0)
}

@Test @MainActor func microphoneRecoveryWithdrawsAndAllowsAnotherOutage() async {
    let probe = OutageProbe()
    await probe.awaitPost()
    probe.outage.phaseChanged(probe.phase(.live))
    probe.outage.phaseChanged(probe.phase(.live))
    #expect(probe.withdrawals == 1)
    probe.posts = 0
    await probe.awaitPost(repeating: .failed(.init(code: .deviceLost, message: "gone")))
    probe.outage.phaseChanged(.stopping(.init(ref: probe.ref, reason: .user)))
    probe.outage.phaseChanged(.idle)
    #expect(probe.withdrawals == 2)
}

@Test @MainActor func ordinarySilenceAndRemoteHealthDoNotPostMicrophoneNotifications() async throws {
    let probe = OutageProbe()
    let remote: [TrackHealth] = [.live, .silent, .waitingForAudio, .reconnecting, .digitallySilent,
                                .failed(.init(code: .streamStopped, message: "gone"))]
    let own: [TrackHealth] = [.live, .silent, .waitingForAudio]
    for me in own {
        for health in remote {
            probe.outage.phaseChanged(probe.phase(me, remote: health))
            try await probe.settle()
        }
    }
    #expect(probe.posts == 0)
    #expect(probe.withdrawals == 0)
}

@Test @MainActor func stoppingCancelsPendingMicrophoneNotification() async throws {
    let probe = OutageProbe()
    probe.outage.phaseChanged(probe.phase(.digitallySilent))
    probe.outage.phaseChanged(.stopping(.init(ref: probe.ref, reason: .user)))
    try await probe.settle()
    #expect(probe.posts == 0)
    #expect(probe.withdrawals == 0)
}
