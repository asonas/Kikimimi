import AppKit
import SwiftUI
import RecorderCore

struct MainWindowView: View {
    let env: AppEnvironment
    @AppStorage("settings.selectedPane") private var selectedPane = SettingsPane.recording.rawValue
    @State private var sessions: [SessionListing] = []
    @State private var listError: String?
    @State private var loaded = false
    @State private var trashing: SessionListing?

    var body: some View {
        @Bindable var navigation = env.navigation
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image("Ear").renderingMode(.template).resizable().frame(width: 32, height: 32)
                        .accessibilityHidden(true)
                    Text("Kikimimi").kikimimiText(.heading)
                }
                .padding(20)
                ForEach(MainSection.allCases) { section in
                    Button {
                        if section == .recordings, let ref = activeSessionRef {
                            env.navigation.showSession(ref)
                        } else if section == .chats {
                            if case .session(let ref) = navigation.detail, chatSessions.contains(where: { $0.ref == ref }) {
                                navigation.showChat(ref)
                            } else if navigation.detail?.section == .chats {
                                navigation.select(.chats)
                            } else if let first = chatSessions.first(where: \.hasChat) ?? chatSessions.first {
                                navigation.showChat(first.ref)
                            } else {
                                navigation.select(.chats)
                            }
                        } else {
                            navigation.select(section)
                        }
                    } label: {
                        Text(section.title).kikimimiText(.label)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                            .kikimimiSelectedRow(navigation.section == section)
                            // A plain button takes clicks only where it draws, which is the text on an unselected row
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(navigation.section == section ? .isSelected : [])
                }
                .padding(.horizontal, 8)
                Spacer()
            }
            .background(KikimimiColor.paper)
            .navigationSplitViewColumnWidth(min: 164, ideal: 180, max: 210)
        } content: {
            Group {
                switch navigation.section {
                case .upcoming: upcomingList
                case .recordings: recordingList
                case .chats: chatList
                case .settings:
                    VStack(alignment: .leading, spacing: 12) {
                        Button { navigation.returnFromSettings() } label: { Label("作業に戻る", systemImage: "chevron.left") }
                            .buttonStyle(KikimimiButtonStyle.text).padding(.leading, 8)
                            .keyboardShortcut("[", modifiers: .command)
                        SettingsPaneList(env: env, selected: $selectedPane)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(KikimimiColor.paper)
            .navigationSplitViewColumnWidth(min: 274, ideal: 304, max: 356)
        } detail: {
            Group {
                if navigation.section == .settings {
                    SettingsPaneDetail(env: env, pane: SettingsPane(rawValue: selectedPane) ?? .recording)
                        .modifier(SettingsRefresh(env: env, refreshesCalendar: false))
                } else {
                    switch navigation.detail {
                    case .event(let event):
                        if let current = env.calendar.events.first(where: { $0.id == event.id }) {
                            EventDetailView(env: env, event: current).id(event.id)
                        } else {
                            Text("予定が見つかりません").kikimimiText(.body)
                        }
                    case .prepare(let event):
                        PrepareRecordingView(env: env, event: event).id(event?.id)
                    case .setup:
                        OnboardingPage(env: env)
                    case .session(let ref), .conversation(let ref):
                        if let session = sessions.first(where: { $0.ref == ref }) {
                            SessionDetailView(env: env, session: session).id(navigation.detail)
                        } else {
                            if loaded {
                                Text(listError ?? "録音が見つかりません").kikimimiText(.body)
                            } else {
                                ProgressView("録音を読み込んでいます")
                            }
                        }
                    case nil:
                        emptyDetail
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(KikimimiColor.surface)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 1100, minHeight: 640)
        .background(RecorderWindowCapture { env.recorderWindows.captureMain($0) }.frame(width: 0, height: 0))
        .foregroundStyle(KikimimiColor.ink)
        .background(KikimimiColor.surface)
        .tint(KikimimiColor.ink)
        .sheet(item: $trashing) { session in
            DeleteRecordingSheet(env: env, session: session, close: { trashing = nil }) {
                trashing = nil
                Task { await refresh() }
            }
        }
        .toolbarBackground(KikimimiColor.paper, for: .windowToolbar)
        .toolbarBackground(.visible, for: .windowToolbar)
        .task { refreshCalendar() }
        .onChange(of: env.settings.settings.calendarIDs) { _, _ in refreshCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: LiveCalendar.changedNotification).receive(on: RunLoop.main)) { _ in refreshCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshCalendar() }
        .task {
            await env.launched.value
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        .onChange(of: activeSessionRef, initial: true) { old, ref in
            guard let ref else { return }
            // A window opened again mid-recording to show settings (from the mini window) stays there
            if old == ref, env.navigation.section == .settings { return }
            Task { await refresh(); env.navigation.showSession(ref) }
        }
    }

    @ViewBuilder private var emptyDetail: some View {
        switch env.navigation.section {
        case .recordings where !loaded, .chats where !loaded:
            ProgressView("録音を読み込んでいます")
        case .upcoming:
            Text(env.calendar.events.isEmpty ? "ここに予定の詳細が表示されます" : "予定を選んでください").kikimimiText(.body)
        case .chats:
            ContentUnavailableView {
                Label("録音について質問する", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text(chatSessions.isEmpty ? "文字起こしが完了すると、録音ごとに質問できます。" : "質問したい録音を選んでください。")
            } actions: {
                if chatSessions.isEmpty {
                    Button("録音を開く") { env.navigation.showList() }.buttonStyle(KikimimiButtonStyle.primary)
                }
            }
        case .recordings:
            if !env.readiness.readiness.canRecord {
                OnboardingPage(env: env)
            } else if sessions.isEmpty, listError == nil {
                ContentUnavailableView {
                    Label("最初の録音", systemImage: "waveform")
                } description: {
                    Text("自分のマイクと相手のアプリを選びます。録音後に文字起こしを読んだり、チャットで質問したりできます。")
                } actions: {
                    Button("録音を準備") { env.navigation.prepare() }
                        .buttonStyle(KikimimiButtonStyle.primary).disabled(recordingUnavailable)
                }
            } else {
                Text("録音を選んでください").kikimimiText(.body)
            }
        case .settings: EmptyView()
        }
    }

    private var chatSessions: [SessionListing] {
        sessions.filter { $0.state == .transcribed || $0.hasChat }
    }

    private var chatList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                Text("チャット").kikimimiText(.title)
                Text("録音ごとに質問と回答が残ります。").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                if let listError { Text(listError).foregroundStyle(KikimimiColor.danger) }
                ForEach(chatSessions) { session in
                    RecordingListRow(session: session, job: job(for: session), localCapture: .none,
                                     selected: env.navigation.detail == .conversation(session.ref), forChat: true) {
                        env.navigation.showChat(session.ref)
                    }
                    MainDivider()
                }
            }.padding(16)
        }
    }

    private var setupPrompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(env.readiness.readiness.setupMessage).kikimimiText(.small)
                .foregroundStyle(KikimimiColor.warning).fixedSize(horizontal: false, vertical: true)
            Button("準備を続ける") { env.navigation.showSetup() }.buttonStyle(KikimimiButtonStyle.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12).background(KikimimiColor.warningBg, in: RoundedRectangle(cornerRadius: 8))
    }

    private var recordingList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let newest = env.recoveredSessions.first {
                    Notice(tone: .success, title: "前回の録音を復元しました",
                           message: (env.recoveredSessions.count > 1 ? "\(env.recoveredSessions.count)件の録音を復元しました。" : "")
                            + "中断までに残った音声を保存しました。内容を確認して、文字起こしを開始できます。",
                           action: .init(label: "録音を確認") {
                               Task {
                                   await refresh()
                                   env.navigation.showSession(newest)
                                   env.recoveredSessions = []
                               }
                           })
                }
                HStack(spacing: 16) {
                    Text("録音").kikimimiText(.title)
                    Spacer()
                    if env.readiness.readiness.canRecord, !sessions.isEmpty || env.navigation.detail != nil {
                        Button("新しい録音") { env.navigation.prepare() }
                            .buttonStyle(KikimimiButtonStyle.primary).disabled(recordingUnavailable)
                    }
                }
                if !env.readiness.readiness.canRecord, case .session = env.navigation.detail {
                    setupPrompt
                }
                VStack(spacing: 12) {
                    HStack {
                        Text("これまでの録音").kikimimiText(.heading)
                        Spacer()
                        if !sessions.isEmpty {
                            Text("\(sessions.count)件").kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
                        }
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(sessions) { session in
                            RecordingListRow(session: session, job: job(for: session), localCapture: env.localCapture(for: session.ref),
                                             selected: env.navigation.detail == .session(session.ref)) {
                                env.navigation.showSession(session.ref)
                            }
                            .contextMenu {
                                Button("録音を削除…") { trashing = session }.disabled(!env.canTrash(session))
                            }
                            MainDivider()
                        }
                    }
                    if loaded, sessions.isEmpty, listError == nil {
                        Text("録音はまだありません")
                            .kikimimiText(.body).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let listError { Text(listError).foregroundStyle(KikimimiColor.danger).textSelection(.enabled) }
                }
            }
            .padding(16)
        }
    }

    private var upcomingList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if !env.readiness.readiness.canRecord { setupPrompt }
                if env.calendar.access != .authorized {
                    Text("カレンダーへのアクセスが必要です").kikimimiText(.body)
                    Button("設定を開く") { env.navigation.showSettings(.calendar) }
                        .buttonStyle(KikimimiButtonStyle.text)
                } else if env.calendar.events.isEmpty {
                    Text("予定はありません").kikimimiText(.body)
                } else {
                    upcomingEvents
                }
            }
            .padding(16)
        }
    }

    private var upcomingEvents: some View {
        VStack(spacing: 12) {
            HStack {
                Text("これからの予定").kikimimiText(.heading)
                Spacer()
            }
            VStack(spacing: 0) {
                ForEach(env.calendar.events) { event in
                    let selected = switch env.navigation.detail {
                    case .event(let e), .prepare(let e?): e.id == event.id
                    default: false
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Button { env.navigation.showEvent(event) } label: {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(SessionDate.upcoming(start: event.start, end: event.end))
                                    .kikimimiText(.number).foregroundStyle(KikimimiColor.secondary)
                                Text(event.title).kikimimiText(.label)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button("録音を準備") { env.navigation.prepare(event: event) }
                            .buttonStyle(KikimimiButtonStyle.compactSecondary).disabled(recordingUnavailable)
                    }
                    .padding(12)
                    .kikimimiSelectedRow(selected)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    if event.id != env.calendar.events.last?.id { MainDivider() }
                }
            }
        }
        .background(KikimimiColor.paper)
    }

    private var recordingUnavailable: Bool {
        !env.readiness.readiness.canRecord || env.recorder.phase.isCapturing || env.termination.requested
    }
    private var activeSessionRef: SessionRef? {
        switch env.recorder.phase {
        case .recording(let recording): recording.ref
        case .stopping(let stopping): stopping.ref
        default: nil
        }
    }
    private func job(for session: SessionListing) -> TranscriptionJobState? {
        env.transcription.jobs.first { $0.id == session.id }?.state
    }
    private func refreshCalendar() { env.calendar.refresh(calendars: env.settings.settings.calendarIDs) }
    private func refresh() async {
        do {
            let value = try await env.store.list()
            guard !Task.isCancelled else { return }
            sessions = value; listError = nil; loaded = true
        } catch {
            guard !Task.isCancelled else { return }
            listError = "録音一覧を取得できませんでした: \(error.localizedDescription)"
            loaded = true
        }
    }
}
