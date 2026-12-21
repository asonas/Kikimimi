import AppKit
import SwiftUI
import RecorderCore

struct MenuView: View {
    let env: AppEnvironment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var day = Date()
    @State private var now = Date()
    @State private var selection: Selection?
    @State private var contentHeight: CGFloat = 300
    @State private var screenHeight: CGFloat = 720
    @State private var windowID: ObjectIdentifier?
    @State private var notice: String?

    private enum Selection: Equatable {
        case event(String)
        case manual
    }

    private var event: CalendarEvent? {
        guard case .event(let id) = selection else { return nil }
        return env.agenda.event(id)
    }

    private var liveRow: Agenda.Row? {
        guard let id = env.activeRef?.id else { return nil }
        return env.agenda.value.rows.first { $0.session?.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            AgendaWeek(day: day, rows: env.agenda.value.rows, select: choose, today: { choose(.now) }, menu: true)
                .padding(18).frame(height: 150)
                .background(AgendaMenuColor.header)
                .disabled(env.inputs.starting)
            VStack(spacing: 0) {
                ScrollViewReader { proxy in
                    ScrollView {
                        content
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                    }
                    .frame(height: min(max(100, screenHeight - 270), contentHeight))
                    .onChange(of: liveRow?.id, initial: true) { _, id in
                        if let id { Task { @MainActor in await Task.yield(); proxy.scrollTo(id, anchor: .center) } }
                    }
                }
                AgendaMenuColor.line.frame(height: 1)
                footer
            }
            .background(AgendaMenuColor.surface)
            .foregroundStyle(AgendaMenuColor.ink).tint(AgendaMenuColor.accent)
        }
        .frame(width: 366)
        .background(RecorderWindowCapture { window in
            windowID = ObjectIdentifier(window)
            updateScreenHeight(window)
        }.frame(width: 0, height: 0))
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification)) { notification in
            if let window = notification.object as? NSWindow, ObjectIdentifier(window) == windowID {
                updateScreenHeight(window)
            }
        }
        .onAppear {
            now = Date()
            env.calendar.refresh(calendars: env.settings.settings.calendarIDs)
            choose(liveRow?.start ?? now)
            env.refreshAgenda()
        }
        .onDisappear { env.calendar.browse(nil, in: .menu) }
        .onChange(of: env.activeRef?.id) { _, id in
            now = Date()
            if id != nil { choose(liveRow?.start ?? now) }
        }
        .onChange(of: event) { old, current in
            guard case .event(let id) = selection, old?.id == id, current == nil else { return }
            selection = nil
            notice = "予定が変更または削除されました。もう一度選んでください。"
        }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { date in
            if Calendar.current.isDate(day, inSameDayAs: now), selection == nil, env.activeRef == nil { day = date }
            now = date
        }
    }

    private var content: some View {
        let cal = Calendar.current
        let rows = env.agenda.value.menuRows(day: day, now: now, calendar: cal,
                                             active: env.activeRef?.id, expanded: event?.id)
        let groups = Dictionary(grouping: rows, by: { cal.startOfDay(for: $0.start) })
        let dates = Set(groups.keys).union([cal.startOfDay(for: day)]).sorted()
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                AgendaDayLabel(day: dates.first ?? day, menu: true)
                Spacer()
                AgendaOptions()
            }.padding(.horizontal, 10).padding(.bottom, 12)
            status
            if !env.recordingPrompts.isEmpty {
                EventPromptView(env: env, events: env.recordingPrompts)
                    .disabled(env.inputs.starting).padding(.bottom, 10)
            }
            if let text = notice ?? env.agenda.error {
                Text(text).foregroundStyle(KikimimiColor.warning).padding(10)
            }
            if selection == .manual {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("予定なしで録音").font(.headline)
                        Spacer()
                        Button("キャンセル") { selection = nil }.disabled(env.inputs.starting)
                    }
                    MenuPreparation(env: env, event: nil)
                }.padding(14).background(AgendaMenuColor.selected, in: RoundedRectangle(cornerRadius: 12))
            }
            ForEach(dates, id: \.self) { date in
                let items = groups[date] ?? []
                let today = cal.isDate(date, inSameDayAs: now) && cal.isDate(day, inSameDayAs: now)
                if date != dates.first {
                    AgendaDayLabel(day: date, menu: true).padding(.horizontal, 10).padding(.vertical, 6)
                }
                if items.isEmpty {
                    Text("予定と録音はありません").foregroundStyle(AgendaMenuColor.secondary).padding(12)
                }
                ForEach(items.filter { !today || $0.start <= now }) { row in item(row) }
                if today { AgendaNow(now: now, menu: true) }
                ForEach(items.filter { today && $0.start > now }) { row in item(row) }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 18)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var status: some View {
        switch env.status {
        case .transcribing(let fraction, _):
            StatusIndicator(text: "文字起こし中 \(Int(min(1, max(0, fraction.isFinite ? fraction : 0)) * 100))%", tone: .progress)
                .padding(10)
        case .needsAttention(let message):
            if env.readiness.readiness.canRecord {
                StatusIndicator(text: message, tone: .attention).padding(10)
            } else {
                Button(env.readiness.readiness.setupMessage + " 準備を続ける") {
                    env.navigation.showSetup()
                    AppDelegate.showMainWindow?()
                }.buttonStyle(.link).padding(10)
            }
        default: EmptyView()
        }
    }

    private func item(_ row: Agenda.Row) -> some View {
        let expanded = row.event != nil && row.event?.id == event?.id
        let live = row.id == liveRow?.id
        return VStack(alignment: .leading, spacing: 0) {
            AgendaRow(env: env, row: row, now: now, menu: true, selected: live) {
                switch row.content {
                case .session(let session):
                    env.navigation.showSession(session.ref)
                    AppDelegate.showMainWindow?()
                case .event(let event):
                    if env.activeRef != nil {
                        env.navigation.showEvent(event, reveal: true)
                        AppDelegate.showMainWindow?()
                        return
                    }
                    notice = nil
                    withAnimation(reduceMotion ? nil : .timingCurve(0.2, 0.8, 0.25, 1, duration: 0.25)) {
                        selection = expanded ? nil : .event(event.id)
                    }
                }
            }
            .accessibilityAddTraits(expanded ? .isSelected : [])
            .disabled(row.event != nil && env.inputs.starting)
            if expanded, let event = row.event {
                MenuPreparation(env: env, event: event)
                    .padding(.horizontal, 14).padding(.bottom, 14)
                    .transition(reduceMotion ? .identity : .opacity)
            }
            if live, case .recording(let recording) = env.recorder.phase {
                MenuLive(env: env, recording: recording)
            }
        }
        .background(expanded ? AgendaMenuColor.selected : .clear, in: RoundedRectangle(cornerRadius: 12))
        .id(row.id)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                if let active = env.activeRef { env.navigation.showSession(active) }
                else if let event { env.navigation.showEvent(event, reveal: true) }
                else if selection == .manual { env.navigation.prepare() }
                AppDelegate.showMainWindow?()
            } label: {
                Label("メインで開く", systemImage: "arrow.up.left.and.arrow.down.right")
            }.buttonStyle(.plain)
            Spacer(minLength: 0)
            switch env.recorder.phase {
            case .recording:
                Button { Task { await env.recorder.stop() } } label: {
                    Label("録音を停止", systemImage: "stop.fill")
                }.buttonStyle(RecordButtonStyle(stop: true, menu: true))
            case .stopping: StatusIndicator(text: "保存中", tone: .progress)
            case .preparing: StatusIndicator(text: "録音を準備中", tone: .progress)
            case .idle:
                if selection == .manual || event != nil {
                    StartRecordingButton(env: env, event: event, origin: .menu)
                } else {
                    Button {
                        notice = nil
                        selection = .manual
                    } label: {
                        Label("新しい録音", systemImage: "record.circle")
                    }.buttonStyle(RecordButtonStyle(menu: true)).disabled(env.recordingUnavailable)
                }
            }
        }
        .padding(.horizontal, 20).frame(height: 72)
    }

    private func updateScreenHeight(_ window: NSWindow) {
        screenHeight = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 720
    }

    private func choose(_ date: Date) {
        selection = nil
        notice = nil
        day = date
        env.calendar.browse(date, in: .menu)
    }
}

private struct MenuLive: View {
    let env: AppEnvironment
    let recording: RecordingPhase.Recording

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ForEach([Track.remote, .me], id: \.self) { track in
                    let health = recording.health[track]
                    HStack(spacing: 5) {
                        Image(systemName: health.isProblem ? "exclamationmark.triangle.fill" : health == .live ? "circle.fill" : "circle")
                            .foregroundStyle(health.isProblem ? KikimimiColor.warning : health == .live ? KikimimiColor.success : AgendaMenuColor.secondary)
                            .font(.system(size: 10)).accessibilityHidden(true)
                        Text(track == .me ? "自分の音声" : "相手の音声")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(health.label)
                    .padding(.trailing, 16)
                }
                Spacer(minLength: 4)
                Button { env.recorderWindows.showMini(minimizeMain: false) } label: {
                    Image(systemName: "pip.enter")
                }.buttonStyle(.plain).accessibilityLabel("小さく表示").help("小さく表示")
            }
            ForEach([Track.remote, .me], id: \.self) { track in
                if recording.health[track] != .live {
                    Text("\(track == .me ? "自分" : "相手")の音声 · \(recording.health[track].label)")
                        .foregroundStyle(AgendaMenuColor.secondary)
                }
            }
            SessionNoteField(env: env, ref: recording.ref, menu: true)
        }.padding(.horizontal, 10).padding(.vertical, 14)
    }
}

/// The five-minute invitation can be dismissed without hiding or selecting an agenda item.
private struct EventPromptView: View {
    let env: AppEnvironment
    let events: [CalendarEvent]
    @State private var selectedID: String?

    var body: some View {
        if let event = events.first(where: { $0.id == selectedID }) ?? events.first {
            VStack(alignment: .leading, spacing: 10) {
                Label("録音しますか？", systemImage: "calendar").font(.headline)
                if events.count > 1 {
                    Picker("予定", selection: Binding(get: { event.id }, set: { selectedID = $0 })) {
                        ForEach(events) { item in Text("\(item.title)（\(item.calendarTitle)）").tag(item.id) }
                    }.labelsHidden()
                } else { Text(event.title).font(.headline).lineLimit(2).help(event.title) }
                Text("\(SessionDate.upcoming(start: event.start, end: event.end)) · \(event.calendarTitle)")
                    .font(.callout).foregroundStyle(AgendaMenuColor.secondary).lineLimit(2)
                MenuPreparation(env: env, event: event, prompt: true).id(event.id)
                HStack {
                    Button("今回はしない") { env.calendar.dismissPrompt(event) }
                    Spacer()
                    StartRecordingButton(env: env, event: event, origin: .menu, fromPrompt: true)
                }
            }.padding(14).background(AgendaMenuColor.selected, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

private struct MenuPreparation: View {
    let env: AppEnvironment
    let event: CalendarEvent?
    var prompt = false

    var body: some View {
        let draft = env.inputs.draft(for: event)
        let readiness = draft.readiness(in: env)
        VStack(alignment: .leading, spacing: 10) {
            if let event, let url = event.meetingURL {
                Link(destination: url) {
                    HStack(spacing: 6) {
                        Text("\(event.meetingName) に参加")
                        Image(systemName: "arrow.up.right").font(.caption)
                    }
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 37)
                    .background(AgendaMenuColor.accentFill, in: RoundedRectangle(cornerRadius: 8))
                }
            }
            RecordingInputControls(env: env, event: event, draft: draft, compact: true)
            if !readiness.canRecord { Text(readiness.setupMessage).foregroundStyle(KikimimiColor.warning) }
            if let error = draft.error { Text(error).foregroundStyle(KikimimiColor.warning) }
            if prompt || !readiness.canRecord {
                Button("音声を確認・変更") {
                    if let event { env.navigation.showEvent(event, reveal: true) }
                    else { env.navigation.prepare() }
                    AppDelegate.showMainWindow?()
                }.buttonStyle(.link)
            }
        }
        .onAppear { env.inputs.observe(env) }
        .onDisappear { env.inputs.stopObserving() }
    }
}
