import AppKit
import SwiftUI
import RecorderCore

struct MainWindowView: View {
    // Scene and view frame sizes exclude the title bar.
    static let titleBarHeight = NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height
    let env: AppEnvironment
    @State private var trashing: SessionListing?

    var body: some View {
        HStack(spacing: 0) {
            AgendaSidebar(env: env, trashing: $trashing)
                .frame(width: 287)
                .background(KikimimiColor.agendaPanel.ignoresSafeArea())
            KikimimiColor.agendaLine.frame(width: 1).ignoresSafeArea()
            VStack(spacing: 0) {
                header
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 640, minHeight: 510 - Self.titleBarHeight)
        .background(RecorderWindowCapture { env.recorderWindows.captureMain($0) }.frame(width: 0, height: 0))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { notification in
            if let window = notification.object as? NSWindow { env.recorderWindows.mainRestored(window) }
        }
        .foregroundStyle(KikimimiColor.agendaInk)
        .background(KikimimiColor.surface.ignoresSafeArea())
        .tint(KikimimiColor.agendaInk)
        .sheet(item: $trashing) { session in
            DeleteRecordingSheet(env: env, session: session, close: { trashing = nil }) { trashing = nil }
        }
        .onChange(of: underlyingRoute, initial: true) { _, route in
            if case .event(let event) = route { env.calendar.browse(event.start, in: .detail) }
            else { env.calendar.browse(nil, in: .detail) }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Group {
                if env.navigation.detail == .prepare {
                    TimelineView(.everyMinute) { context in
                        Text(SessionDate.formatted(context.date, "M月d日（E）  HH:mm"))
                    }
                } else if let dates {
                    Text(dates)
                }
            }
            .font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(KikimimiColor.agendaSecondary)
            .lineLimit(1).truncationMode(.tail).help(dates ?? SessionDate.formatted(.now, "M月d日（E）  HH:mm"))
            Spacer(minLength: 8)
            if let active = env.activeRef {
                if env.navigation.detail != .session(active.id) {
                    Button("録音を表示") { env.navigation.showSession(active) }
                        .buttonStyle(KikimimiButtonStyle.headerText).fixedSize().layoutPriority(1)
                }
                if case .recording = env.recorder.phase {
                    Button { env.stopRecording() } label: {
                        Label("録音を停止", systemImage: "stop.fill")
                    }.buttonStyle(RecordButtonStyle(stop: true)).fixedSize().layoutPriority(1)
                } else {
                    StatusIndicator(text: "保存中", tone: .progress)
                }
            }
        }
        .frame(height: 39)
        .overlay(alignment: .bottom) { KikimimiColor.agendaLine.frame(height: 1) }
        .padding(.horizontal, 16)
    }

    private var dates: String? {
        let start: Date
        let end: Date?
        switch env.navigation.detail {
        case .event(let original):
            guard let event = env.agenda.event(original.id) else { return nil }
            start = event.start; end = event.end
        case .session(let id):
            guard let session = env.agenda.session(id) else { return nil }
            start = session.startedAt; end = session.endedAt
        default: return nil
        }
        let formatDate = Calendar.current.isDate(start, equalTo: .now, toGranularity: .year)
            ? "M月d日（E）  HH:mm" : "yyyy年M月d日（E）  HH:mm"
        let title = SessionDate.formatted(start, formatDate)
        guard let end else { return title + " 開始" }
        let format = Calendar.current.isDate(start, inSameDayAs: end) ? "HH:mm" : "M月d日 HH:mm"
        return title + " – " + SessionDate.formatted(end, format)
    }

    private var underlyingRoute: MainRoute? {
        let navigation = env.navigation
        return navigation.detail == .prepare ? navigation.beforePreparation : navigation.detail
    }

    // Keep the document (including its draft, tab and scroll position) mounted during
    // manual preparation. A hidden setup page must not run a microphone check.
    private var detail: some View {
        let preparing = env.navigation.detail == .prepare
        return ZStack {
            selectedDetail
                .disabled(preparing).allowsHitTesting(!preparing)
                .accessibilityHidden(preparing).opacity(preparing ? 0 : 1)
            if preparing { PrepareRecordingView(env: env, event: nil) }
        }
    }

    @ViewBuilder private var selectedDetail: some View {
        switch underlyingRoute {
        case .event(let original):
            if let current = env.agenda.event(original.id) {
                PrepareRecordingView(env: env, event: current).id(current.id)
            } else {
                ContentUnavailableView("予定が見つかりません", systemImage: "calendar",
                                       description: Text("予定の変更やカレンダーの表示設定を確認してください。"))
            }
        case .prepare: EmptyView()
        case .setup:
            if env.navigation.detail != .prepare { OnboardingPage(env: env) }
        case .session(let id):
            if let session = env.agenda.session(id) {
                SessionDetailView(env: env, session: session).id(session.ref)
            } else if env.agenda.loaded {
                ContentUnavailableView("録音が見つかりません", systemImage: "waveform", description: Text(env.agenda.error ?? "保存先を確認してください。"))
            } else { ProgressView("録音を読み込んでいます") }
        case nil:
            if env.navigation.detail == .prepare {
                EmptyView()
            } else if !env.agenda.loaded {
                ProgressView("録音を読み込んでいます")
            } else if !env.readiness.readiness.canRecord {
                OnboardingPage(env: env)
            } else {
                ContentUnavailableView {
                    Label("予定と録音", systemImage: "calendar")
                } description: {
                    Text("日付を選んで会話を探すか、新しい録音を始められます。")
                } actions: {
                    NewRecordingButton(env: env)
                }
            }
        }
    }
}
