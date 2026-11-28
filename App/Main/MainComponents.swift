import SwiftUI
import RecorderCore

struct MainPage<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) { content }
                .frame(maxWidth: 992, alignment: .leading)
                .padding(.horizontal, 64).padding(.vertical, 32)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
    }
}

struct MainDivider: View {
    var body: some View { KikimimiColor.line.frame(height: 1).accessibilityHidden(true) }
}

struct MainSheet<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 24) { content }
            .padding(32).frame(width: 620, alignment: .leading)
            .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
    }
}

struct RecordingListRow: View {
    let session: SessionListing
    let job: TranscriptionJobState?
    let localCapture: LocalCapture
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 24) {
                Text(SessionDate.day(session.startedAt)).kikimimiText(.label)
                    .foregroundStyle(KikimimiColor.secondary).frame(width: 88, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(session.company).kikimimiText(.heading)
                    if let title = session.title { Text(title).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary) }
                    if page != .document { status }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(session.durationSeconds.map(SessionDate.duration) ?? "—")
                    .kikimimiText(.number).foregroundStyle(KikimimiColor.secondary).frame(width: 100, alignment: .trailing)
                Image(systemName: "chevron.right").font(KikimimiFont.label.font)
                    .foregroundStyle(KikimimiColor.secondary).accessibilityHidden(true)
            }
            .padding(.vertical, 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var page: SessionPage { .resolve(state: session.state, job: job, localCapture: localCapture) }
    private var tone: NoticeTone? {
        switch (page, session.state, job) {
        case (.needsAttention, .unusable, _), (.transcribing, _, .failed?): .danger
        case (.needsAttention, _, _): .warning
        default: nil
        }
    }
    private var status: some View {
        HStack(spacing: 4) {
            if let tone { Image(systemName: tone.symbol).accessibilityHidden(true) }
            Text(SessionPage.statusText(state: session.state, job: job, localCapture: localCapture, hasSummary: session.hasSummary))
        }
        .kikimimiText(.small).foregroundStyle(tone?.foreground ?? KikimimiColor.secondary)
    }
}

extension AppEnvironment {
    func localCapture(for ref: SessionRef) -> LocalCapture {
        switch recorder.phase {
        case .recording(let value) where value.ref == ref: .recording
        case .stopping(let value) where value.ref == ref: .stopping
        default: .none
        }
    }

    /// Whether to offer deleting the session. `SessionStore.trash` checks the folder again and may still refuse.
    func canTrash(_ session: SessionListing) -> Bool {
        if case .capturing = session.state { return false }
        // A queued or waiting transcription is withdrawn by `trash`; one that is running would write into the moved folder
        let job = transcription.jobs.first { $0.id == session.id }?.state
        if case .running? = job { return false }
        return localCapture(for: session.ref) == .none && summaryJobs.jobs[session.ref] != .running
            && !autoFollowUp.isRunning(session.ref) && !termination.requested
    }

    func trash(_ ref: SessionRef, confirmedNote: URL?) async throws {
        // The sheet's button may have been enabled before a summary or the automatic run started
        guard localCapture(for: ref) == .none, summaryJobs.jobs[ref] != .running, !autoFollowUp.isRunning(ref),
              !termination.requested else { throw SessionTrashError.inUse }
        let pending = transcription.jobs.first { $0.id == ref.id && $0.state.isBusy }
        if let pending {
            if case .running = pending.state { throw SessionTrashError.inUse }
            transcription.cancel(ref)
        }
        do { try await store.trash(ref, confirmedNote: confirmedNote) }
        catch {
            // Only while the folder still holds this session: the job carries a path, not an id check
            if let pending, (try? await store.meta(of: ref).id) == ref.id { transcription.enqueue(ref, origin: pending.origin) }
            throw error
        }
        // A failed job of a deleted session would keep the menu bar saying the transcription failed
        if transcription.jobs.contains(where: { $0.id == ref.id && !$0.state.isBusy }) { transcription.cancel(ref) }
        autoFollowUp.clear(ref)
        recoveredSessions.removeAll { $0 == ref }
        if navigation.path.last == .session(ref) { navigation.showList() }
    }
}
