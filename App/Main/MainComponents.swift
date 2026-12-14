import SwiftUI
import RecorderCore

struct MainPage<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) { content }
                .frame(maxWidth: 992, alignment: .leading)
                .padding(.horizontal, 28).padding(.vertical, 24)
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
    var selected: Bool = false
    var forChat = false
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 6) {
                Text(session.displayName).kikimimiText(.heading).lineLimit(2)
                HStack {
                    Text(SessionDate.formatted(session.startedAt, "M月d日 HH:mm"))
                    Text(session.durationSeconds.map(SessionDate.duration) ?? "—")
                }
                .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                if forChat {
                    Label(session.hasChat ? "履歴あり" : "質問を始める", systemImage: "bubble.left")
                        .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                } else if page == .document {
                    HStack(spacing: 10) {
                        Text(session.hasSummary ? "要約あり" : "文字起こし済み")
                        if session.hasChat { Label("履歴あり", systemImage: "bubble.left") }
                    }.kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                } else { status }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .kikimimiSelectedRow(selected)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var page: SessionPage { .resolve(state: session.state, job: job, localCapture: localCapture) }
    private var tone: StatusTone {
        switch (page, session.state, job) {
        case (.recording, _, _): .recording
        case (.needsAttention, .unusable, _), (.transcribing, _, .failed?): .failed
        case (.needsAttention, _, _): .attention
        case (.saving, _, _), (.transcribing, _, .running?): .progress
        default: .idle
        }
    }
    private var status: some View {
        StatusIndicator(text: SessionPage.statusText(state: session.state, job: job, localCapture: localCapture,
                                                     hasSummary: session.hasSummary), tone: tone)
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
        return localCapture(for: session.ref) == .none && !isBusySending(session.ref) && !termination.requested
    }

    func trash(_ ref: SessionRef, confirmedNote: URL?, confirmedCanvas: URL?) async throws {
        // The sheet's button may have been enabled before something started sending this recording
        guard localCapture(for: ref) == .none, !isBusySending(ref), !termination.requested else { throw SessionTrashError.inUse }
        let pending = transcription.jobs.first { $0.id == ref.id && $0.state.isBusy }
        if let pending {
            if case .running = pending.state { throw SessionTrashError.inUse }
            transcription.cancel(ref)
        }
        do { try await store.trash(ref, confirmedNote: confirmedNote, confirmedCanvas: confirmedCanvas) }
        catch {
            // Only while the folder still holds this session: the job carries a path, not an id check
            if let pending, (try? await store.meta(of: ref).id) == ref.id { transcription.enqueue(ref, origin: pending.origin) }
            throw error
        }
        // A failed job of a deleted session would keep the menu bar saying the transcription failed
        if transcription.jobs.contains(where: { $0.id == ref.id && !$0.state.isBusy }) { transcription.cancel(ref) }
        autoFollowUp.clear(ref)
        recoveredSessions.removeAll { $0 == ref }
        if navigation.detail == .session(ref) || navigation.detail == .conversation(ref) { navigation.showList() }
    }
}
