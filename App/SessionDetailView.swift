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
        let detail = SessionDetailState(ref: session.ref, vocabulary: env.vocabulary)
        if let tab = env.navigation.documentTab { detail.tab = tab }
        _state = State(initialValue: detail)
    }

    var body: some View {
        Group {
            if env.navigation.section == .chats || (page == .document && state.tab == .chat) {
                chatPage
            } else {
                recordingPage
            }
        }
        .sheet(isPresented: $showingInfo) {
            SessionInfoSheet(env: env, session: session, state: state, job: job)
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)); copied = false } catch {}
        }
        .sheet(isPresented: Binding(get: { exportStep != nil }, set: { presented in
            if !presented, !isExporting { exportStep = nil }
        })) {
            if let exportStep {
                NoteExportSheet(step: exportStep,
                                target: session.displayName,
                                hasSummary: FileManager.default.fileExists(atPath: session.ref.folder.summary.path),
                                hasIssueMap: FileManager.default.fileExists(atPath: session.ref.folder.issueMap.path),
                                hasChat: FileManager.default.fileExists(atPath: session.ref.folder.chat.path),
                                hasURLs: state.notes.contains { if case .url = $0.content { true } else { false } },
                                hasEvent: state.meta?.event != nil,
                                cancel: { if !isExporting { self.exportStep = nil } }, confirm: exportNote,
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
            if case .finished = value, state.tab != .chat, env.navigation.detail == .session(session.ref) {
                state.tab = .summary
                env.navigation.documentTab = .summary
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.displayName).kikimimiText(.title).lineLimit(2).help(session.displayName).textSelection(.enabled)
                Text(subtitle).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary).monospacedDigit()
            }
            Spacer(minLength: 0)
            if env.navigation.section == .chats {
                Button("録音を開く") { env.navigation.showSession(session.ref) }
                    .buttonStyle(KikimimiButtonStyle.secondary).fixedSize()
            } else if page == .document || page == .needsAttention {
                Button { showingInfo = true } label: { Label("録音の情報", systemImage: "info.circle") }
                    .buttonStyle(KikimimiButtonStyle.text).fixedSize()
            }
        }
    }

    private var chatPage: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if env.navigation.section != .chats { documentTabs }
            MainDivider()
            if state.exportOutdated {
                HStack {
                    StatusIndicator(text: "ノートに未反映の変更があります", tone: .attention)
                    Spacer()
                    if env.settings.settings.exportFolder == nil {
                        Button("保存先を設定", action: showExportSettings).buttonStyle(KikimimiButtonStyle.text)
                    } else {
                        Button("ノートを更新", action: requestExport).buttonStyle(KikimimiButtonStyle.text).disabled(!canExport)
                    }
                }
            }
            exportErrors
            UnsavedNotes(env: env, ref: session.ref)
            SessionChatView(env: env, ref: session.ref, transcriptAvailable: state.markdownAvailable && page == .document,
                            hasExport: state.meta?.export != nil)
        }
        .frame(maxWidth: 992, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 28).padding(.vertical, 20)
    }

    private var recordingPage: some View {
        MainPage {
            header
            if page != .recording { UnsavedNotes(env: env, ref: session.ref) }
            if let error = state.metadataError { Text(error).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
            if page == .document {
                documentActions
                exportErrors
                autoFollowUpNotice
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
                case .chat: EmptyView()
                case .notes: SessionNotesView(rows: state.notes)
                }
            } else {
                SessionActivityView(env: env, session: session, state: state, job: job)
            }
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
    private var canExport: Bool {
        state.segmentsAvailable && !isExporting && !env.termination.requested
            && !env.isBusySending(session.ref)
    }

    private var documentActions: some View {
        let hasExport = state.meta?.export != nil
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                StatusIndicator(text: session.hasSummary ? "要約を作成済み" : "文字起こし済み", tone: .ready)
                if env.autoFollowUp.isRunning(session.ref) {
                    StatusIndicator(text: "要約・書き出し中", tone: .progress)
                } else if state.exportOutdated {
                    StatusIndicator(text: "ノートに未反映の変更があります", tone: .attention)
                } else if hasExport {
                    StatusIndicator(text: "ノートを書き出し済み", tone: .ready)
                }
            }
            HStack(spacing: 12) {
                if state.tab == .transcript {
                    Button(copied ? "コピーしました" : "Markdownをコピー", action: copyMarkdown)
                        .buttonStyle(KikimimiButtonStyle.secondary).fixedSize().disabled(!state.markdownAvailable)
                }
                if env.settings.settings.exportFolder != nil {
                    Button(hasExport ? "ノートを更新" : "ノートを書き出す", action: requestExport)
                        .buttonStyle(hasExport && !state.exportOutdated ? KikimimiButtonStyle.secondary : .primary)
                        .fixedSize().disabled(!canExport)
                } else {
                    Button("書き出し先を設定", action: showExportSettings).buttonStyle(KikimimiButtonStyle.secondary).fixedSize()
                }
            }
            if let exported = state.meta?.export {
                DisclosureGroup("保存先と書き出し日時") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(exported.path).textSelection(.enabled)
                        Text(SessionDate.string(exported.at))
                        HStack(spacing: 16) {
                            Button("Finderで表示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: exported.path)]) }
                                .buttonStyle(KikimimiButtonStyle.text)
                            CopyPathButton(path: exported.path)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.kikimimiText(.small)
            }
        }
    }

    private var documentTabs: some View {
        HStack(spacing: 18) {
            ForEach(SessionDocumentTab.allCases.filter { $0 != .notes || !state.notes.isEmpty }, id: \.self) { tab in
                Button(tab.rawValue) {
                    state.tab = tab
                    env.navigation.documentTab = tab
                }
                .buttonStyle(KikimimiTabStyle(selected: state.tab == tab)).fixedSize()
                .accessibilityAddTraits(state.tab == tab ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private var exportErrors: some View {
        if exportFailed || autoState == .exportFailed {
            Notice(tone: .danger, title: "ノートを書き出せませんでした",
                   action: .init(label: "保存先を確認", perform: showExportSettings))
        }
        if let actionError { Text(actionError).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
    }

    private var autoState: AutoFollowUpState? { env.autoFollowUp.states[session.ref] }
    @ViewBuilder private var autoFollowUpNotice: some View {
        switch autoState {
        case .summaryFailed where !env.settings.settings.summaryConsent:
            Notice(tone: .warning, title: "自動の要約と書き出しを停止しました",
                   message: "「要約」タブから送信内容を確認して要約を作成できます。")
        case .summaryFailed(let reason):
            Notice(tone: .danger, title: "要約できなかったため、ノートを書き出していません",
                   message: Self.sentence(reason) + "もう一度試すと、要約してからノートを書き出します。",
                   action: .init(label: "もう一度試す", isEnabled: !env.termination.requested) { env.autoFollowUp.retry(session.ref) })
        case .skipped(let missing):
            Notice(tone: .warning, title: "自動の要約と書き出しをしませんでした",
                   message: "\(AutoFollowUpRequirement.paneNames(missing))の設定がまだでした。設定後に要約と書き出しをしてください。",
                   action: .init(label: "設定を開く") { showSettings(missing.first?.settingsPane ?? .export) })
        case .noteChanged(let path):
            Notice(tone: .warning, title: "元の\(path.hasSuffix(".canvas") ? "論点マップ" : "ノート")を保護するため、自動更新を止めました",
                   message: "書き出し時に別名で保存できます。")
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
    private func exportNote(to destination: URL, asCopy: Bool) {
        switch exportStep {
        case .confirming(let folder) where folder == destination && !asCopy: break
        case .conflict(let folder, _) where folder == destination && asCopy: break
        default: return
        }
        // The automatic run may have started after the sheet opened; it writes the same note.
        guard canExport else { exportStep = nil; return }
        exportStep = .exporting(destination); actionError = nil; exportFailed = false
        Task {
            do {
                let exported = try await env.store.exportNote(session.ref, to: destination, asCopy: asCopy)
                await state.refresh(store: env.store)
                env.autoFollowUp.clear(session.ref)
                exportStep = .done(exported)
            } catch SessionExportError.noteChanged(let path) {
                exportStep = .conflict(destination, path: path)
            } catch SessionExportError.metadataFailed(let path) {
                exportStep = nil
                actionError = SessionExportError.metadataFailed(path: path).localizedDescription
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
