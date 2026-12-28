import SwiftUI
import RecorderCore

struct MainPage<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: spacing) { content }
                .frame(maxWidth: 992, alignment: .leading)
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .top)
        }
        .foregroundStyle(KikimimiColor.agendaInk).background(KikimimiColor.surface)
    }
}

struct MainDivider: View {
    var body: some View { KikimimiColor.line.frame(height: 1).accessibilityHidden(true) }
}

struct AgendaDivider: View {
    var body: some View { KikimimiColor.agendaLine.frame(height: 1).accessibilityHidden(true) }
}

struct MainSheet<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 24) { content }
            .padding(32).frame(width: 620, alignment: .leading)
            .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.surface)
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
        navigation.removed(ref.id)
        await agenda.refresh(from: store)
    }
}
