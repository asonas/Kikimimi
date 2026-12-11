import AppKit
import OSLog
import SwiftUI
import RecorderCore

struct SessionDetailView: View {
    let env: AppEnvironment
    let session: SessionListing
    @State private var state: SessionDetailState
    @State private var showingInfo = false
    @State private var copied = false
    @State private var exportStep: NoteExportStep?
    @State private var actionError: String?
    @State private var exportFailed = false

    init(env: AppEnvironment, session: SessionListing) {
        self.env = env; self.session = session
        _state = State(initialValue: SessionDetailState(ref: session.ref, vocabulary: env.vocabulary))
    }

    var body: some View {
        MainPage {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.displayName).kikimimiText(.title).textSelection(.enabled)
                Text(subtitle).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).monospacedDigit()
            }
            if let error = state.metadataError { Text(error).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
            if page == .document {
                documentActions
                VStack(alignment: .leading, spacing: 0) {
                    documentTabs
                    MainDivider()
                }
                switch state.tab {
                case .transcript:
                    if state.markdownBehindEdits {
                        Notice(tone: .warning, title: "変更は保存しましたが、Markdownを更新できませんでした",
                               message: "Markdownのコピーには、変更前の文が使われます。",
                               action: .init(label: "もう一度更新する") { Task { await state.repairMarkdown(store: env.store) } })
                    }
                    if state.vocabularyBehind, editable {
                        Notice(tone: .warning, title: "用語集の変更がこの録音にまだ反映されていません",
                               message: "反映すると、文字起こしとMarkdownの表記を今の用語集に合わせます。transcript.md を手で編集していた場合は、transcript.prev.md に残します。",
                               action: .init(label: "用語集を反映", isEnabled: !state.applyingVocabulary) {
                                   Task { actionError = await state.applyVocabulary(store: env.store) }
                               })
                    }
                    SessionTranscriptView(display: state.transcript, editable: editable,
                                          save: { await state.saveEdit($0, text: $1, store: env.store) },
                                          revert: { await state.revertEdit($0, store: env.store) })
                case .summary: SessionSummaryView(env: env, ref: session.ref, transcriptAvailable: state.markdownAvailable)
                case .chat: SessionChatView(env: env, ref: session.ref, transcriptAvailable: state.markdownAvailable)
                case .notes: SessionNotesView(rows: state.notes)
                }
                exportStatus
                autoFollowUpNotice
                if exportFailed || autoState == .exportFailed {
                    Notice(tone: .danger, title: "ノートを書き出せませんでした",
                           action: .init(label: "保存先を確認", perform: showExportSettings))
                }
            } else {
                SessionActivityView(env: env, session: session, state: state, job: job)
                if page == .needsAttention {
                    Button("録音の情報") { showingInfo = true }.buttonStyle(KikimimiButtonStyle.text)
                }
            }
            if let actionError { Text(actionError).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
        }
        .sheet(isPresented: $showingInfo) {
            SessionInfoSheet(env: env, session: session, state: state, job: job)
        }
        .sheet(isPresented: $copied) {
            MainSheet {
                StatusIndicator(text: "Markdownをコピーしました", tone: .ready)
                Button("文字起こしに戻る") { state.tab = .transcript; copied = false }
                    .buttonStyle(KikimimiButtonStyle.primary)
            }
        }
        .sheet(isPresented: Binding(get: { exportStep != nil }, set: { presented in
            if !presented, !isExporting { exportStep = nil }
        })) {
            if let exportStep {
                NoteExportSheet(step: exportStep,
                                target: session.displayName,
                                hasSummary: session.hasSummary,
                                hasChat: session.hasChat,
                                cancel: { if case .confirming = self.exportStep { self.exportStep = nil } }, confirm: exportNote,
                                close: { self.exportStep = nil })
            }
        }
        .task(id: session.ref) {
            while !Task.isCancelled {
                await state.refresh(store: env.store)
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        .onChange(of: env.summaryJobs.jobs[session.ref]) { _, value in
            // A summary finishing must not pull the user out of a conversation
            if case .finished = value, state.tab != .chat { state.tab = .summary }
        }
    }

    private var editable: Bool { env.transcriptEditable(session.ref) }
    private var page: SessionPage { .resolve(state: session.state, job: job, localCapture: env.localCapture(for: session.ref)) }
    private var job: TranscriptionJobState? { env.transcription.jobs.first { $0.id == session.id }?.state }
    private var subtitle: String {
        if page == .recording {
            return SessionDate.formatted(session.startedAt, "yyyy年M月d日", timeZone: state.meta.flatMap { TimeZone(identifier: $0.timeZone) })
        }
        return [SessionDate.detail(session.startedAt, timeZone: state.meta.flatMap { TimeZone(identifier: $0.timeZone) }),
         session.durationSeconds.map(SessionDate.duration)].compactMap { $0 }.joined(separator: "  /  ")
    }
    private var documentActions: some View {
        HStack(spacing: 12) {
            StatusIndicator(text: session.hasSummary ? "要約を作成済み" : "文字起こし済み", tone: .ready)
            Spacer()
            if state.tab == .transcript {
                Button("Markdownをコピー", action: copyMarkdown).buttonStyle(KikimimiButtonStyle.secondary)
                    .disabled(!state.markdownAvailable)
            }
            let hasExport = state.meta?.export != nil
            if env.autoFollowUp.isRunning(session.ref) {
                StatusIndicator(text: "要約・書き出し中", tone: .progress)
            } else if hasExport && !state.exportOutdated {
                StatusIndicator(text: "ノートを書き出し済み", tone: .ready)
            }
            if env.settings.settings.exportFolder != nil {
                Button(hasExport ? "もう一度書き出す" : "ノートを書き出す", action: requestExport)
                    .buttonStyle(hasExport && !state.exportOutdated ? KikimimiButtonStyle.secondary : .primary)
                    .disabled(!state.segmentsAvailable || isExporting || env.termination.requested || env.autoFollowUp.isRunning(session.ref))
            } else {
                Button("書き出し先を設定") { showSettings(.export) }.buttonStyle(KikimimiButtonStyle.secondary)
            }
        }
    }
    private var documentTabs: some View {
        HStack(spacing: 24) {
            ForEach(SessionDocumentTab.allCases.filter { $0 != .notes || !state.notes.isEmpty }, id: \.self) { tab in
                Button(tab.rawValue) { state.tab = tab }
                    .buttonStyle(KikimimiTabStyle(selected: state.tab == tab))
                    .accessibilityAddTraits(state.tab == tab ? .isSelected : [])
            }
            Spacer()
            Button("録音の情報") { showingInfo = true }.buttonStyle(KikimimiButtonStyle.text)
        }
    }
    @ViewBuilder private var exportStatus: some View {
        if let exported = state.meta?.export {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(exported.path) に書き出しました（\(SessionDate.string(exported.at))）")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).textSelection(.enabled)
                HStack(spacing: 16) {
                    Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: exported.path)]) }
                        .buttonStyle(KikimimiButtonStyle.text)
                    CopyPathButton(path: exported.path)
                }
            }
        }
        if state.exportOutdated {
            Notice(tone: .warning, title: "書き出したノートより新しい内容があります",
                   action: .init(label: "もう一度書き出す",
                                 isEnabled: env.settings.settings.exportFolder != nil && state.segmentsAvailable && !isExporting
                                     && !env.termination.requested && !env.autoFollowUp.isRunning(session.ref),
                                 perform: requestExport))
        }
    }
    private var autoState: AutoFollowUpState? { env.autoFollowUp.states[session.ref] }
    @ViewBuilder private var autoFollowUpNotice: some View {
        switch autoState {
        case .summaryFailed(let reason):
            Notice(tone: .danger, title: "要約できなかったため、ノートを書き出していません",
                   message: Self.sentence(reason) + "もう一度試すと、要約してからノートを書き出します。",
                   action: .init(label: "もう一度試す", isEnabled: !env.termination.requested) { env.autoFollowUp.retry(session.ref) })
        case .skipped(let missing):
            Notice(tone: .warning, title: "自動の要約と書き出しをしませんでした",
                   message: "\(AutoFollowUpRequirement.paneNames(missing))の設定がまだでした。設定後に要約と書き出しをしてください。",
                   action: .init(label: "設定を開く") { showSettings(missing.first?.settingsPane ?? .export) })
        case .running, .exportFailed, nil:
            EmptyView()
        }
    }
    /// "接続が終了しました" becomes "接続が終了しました。" and "Timed out." becomes "Timed out. ", ready to lead the next sentence
    private static func sentence(_ text: String?) -> String {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return "" }
        if text.hasSuffix("。") { return text }
        return text.hasSuffix(".") ? text + " " : text + "。"
    }
    private var isExporting: Bool { if case .exporting = exportStep { true } else { false } }
    private func requestExport() {
        guard exportStep == nil, let path = env.settings.settings.exportFolder else { return }
        exportStep = .confirming(URL(fileURLWithPath: path, isDirectory: true))
    }
    private func exportNote(to destination: URL) {
        guard case .confirming(let confirmed) = exportStep, confirmed == destination else { return }
        // The automatic run may have started after the sheet opened; it writes the same note.
        if env.autoFollowUp.isRunning(session.ref) { exportStep = nil; return }
        exportStep = .exporting(destination); actionError = nil; exportFailed = false
        Task {
            do {
                let exported = try await env.store.exportNote(session.ref, to: destination)
                await state.refresh(store: env.store)
                env.autoFollowUp.clear(session.ref)
                exportStep = .done(exported)
            } catch {
                exportStep = nil
                exportFailed = true
                Logger(subsystem: "as.ason.Kikimimi", category: "export").error("Note export failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }
    private func showExportSettings() { showSettings(.export) }
    private func showSettings(_ pane: SettingsPane) {
        env.navigation.showSettings(pane)
    }
    private func copyMarkdown() {
        actionError = nil
        do {
            let markdown = try String(contentsOf: session.ref.folder.transcript, encoding: .utf8)
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(markdown, forType: .string) else {
                actionError = "クリップボードに書き込めませんでした"; return
            }
            copied = true
        } catch { actionError = "Markdownを読み込めませんでした: \(error.localizedDescription)" }
    }
}
