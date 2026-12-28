import RecorderCore
import SwiftUI

struct AgendaSidebar: View {
    let env: AppEnvironment
    @Binding var trashing: SessionListing?
    @Environment(\.openSettings) private var openSettings
    @FocusState private var searching: Bool
    @FocusState private var newRecordingFocused: Bool
    @State private var showingSearch = false
    @State private var now = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private typealias Anchor = AgendaList.Anchor
    private typealias Entry = AgendaList.Entry

    private var navigation: MainNavigation { env.navigation }
    private var filtering: Bool { navigation.filter != .all || !navigation.query.isEmpty }
    private var visibleRows: [Agenda.Row] {
        env.agenda.value.filtered(navigation.filter, query: navigation.query,
                                  eventsIn: Agenda.browseRange(around: navigation.day, calendar: .current))
    }

    var body: some View {
        @Bindable var navigation = navigation
        let rows = visibleRows
        VStack(spacing: 0) {
            tools
            if showingSearch || !navigation.query.isEmpty {
                TextField("件名やカレンダー名を検索", text: $navigation.query)
                    .focused($searching).textFieldStyle(.roundedBorder)
                    .padding(.horizontal, 12).padding(.bottom, 12)
                    .onExitCommand { navigation.query = ""; showingSearch = false }
            }
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    AgendaWeek(day: navigation.day, rows: rows, select: { date in
                        jump(to: date, anchor: .day(Calendar.current.startOfDay(for: date)), proxy: proxy)
                    }, today: {
                        now = Date()
                        jump(to: now, anchor: .now, proxy: proxy)
                    })
                    .padding(.horizontal, 12).padding(.bottom, 0)
                    AgendaDivider().padding(.horizontal, 12)
                    if filtering {
                        HStack {
                            Text(filterTitle + " · \(rows.count)件")
                            Spacer()
                            Button("解除") { navigation.filter = .all; navigation.query = "" }.buttonStyle(.link)
                        }.kikimimiText(.small).padding(.horizontal, 12).padding(.top, 8)
                    }
                    if filtering && rows.isEmpty {
                        ContentUnavailableView("該当する項目がありません", systemImage: "magnifyingglass")
                    } else {
                        AgendaList(env: env, entries: entries(rows), now: now, trashing: $trashing) { row in
                            select(row, proxy: proxy)
                        }
                    }
                    Color.clear.frame(height: 0)
                        .onChange(of: navigation.revealRequest, initial: true) { _, _ in
                            if let row = env.agenda.value.rows.first(where: navigation.selected) {
                                jump(to: row.start, anchor: .row(row.id), proxy: proxy)
                            } else {
                                jump(to: navigation.day, anchor: .now, proxy: proxy)
                            }
                        }
                        .onChange(of: filtering) { _, active in
                            if !active { jump(to: navigation.day, anchor: .day(Calendar.current.startOfDay(for: navigation.day)), proxy: proxy) }
                        }
                }
            }
            footer
        }
        .onChange(of: navigation.day, initial: true) { _, date in env.calendar.browse(date, in: .main) }
        .onChange(of: env.activeRef?.id) { _, _ in now = Date() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in now = Date() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in now = Date() }
        .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { now = $0 }
    }

    private func entries(_ rows: [Agenda.Row]) -> [Entry] {
        let cal = Calendar.current
        let range = Agenda.browseRange(around: navigation.day, calendar: cal)
        let today = cal.startOfDay(for: now)
        let focused = cal.startOfDay(for: navigation.day)
        let groups = Dictionary(grouping: rows, by: { cal.startOfDay(for: $0.start) })
        let hideNow = rows.contains { $0.isUnderway(at: now) }
        var days = Set(groups.keys)
        if !filtering {
            days.insert(today)
            days.insert(focused)
            if env.calendar.access == .authorized {
                // Keep an addressable header for every day of the three browsing weeks.
                for offset in 0..<21 {
                    if let day = cal.date(byAdding: .day, value: offset, to: range.lowerBound) {
                        days.insert(cal.startOfDay(for: day))
                    }
                }
            }
        }
        var result: [Entry] = []
        for day in days.sorted() {
            let items = groups[day] ?? []
            result.append(Entry(id: .day(day), day: day, empty: items.isEmpty))
            var showNow = !filtering && day == today
            for row in items {
                if showNow && row.start > now {
                    result.append(Entry(id: .now, day: day, hideNow: hideNow))
                    showNow = false
                }
                result.append(Entry(id: .row(row.id), day: day, row: row))
            }
            if showNow { result.append(Entry(id: .now, day: day, hideNow: hideNow)) }
        }
        return result
    }

    private func jump(to date: Date, anchor: Anchor, proxy: ScrollViewProxy, animated: Bool = false) {
        navigation.day = date
        env.calendar.browse(date, in: .main)
        let destination: Anchor
        if filtering {
            let day = Calendar.current.startOfDay(for: date)
            let rows = visibleRows
            guard let row = rows.first(where: { $0.start >= day }) ?? rows.last else { return }
            destination = .day(Calendar.current.startOfDay(for: row.start))
        } else if case .row(let id) = anchor, !env.agenda.value.rows.contains(where: { $0.id == id }),
                  let selected = env.agenda.value.rows.first(where: navigation.selected) {
            // Loading a distant week can reattach a restored Session to its original calendar slot.
            destination = .row(selected.id)
        } else { destination = anchor }
        Task { @MainActor in
            await Task.yield()
            guard navigation.day == date else { return }
            withAnimation(animated && !reduceMotion ? .smooth(duration: 0.3) : nil) {
                if case .day = destination { proxy.scrollTo(destination, anchor: .top) }
                else { proxy.scrollTo(destination, anchor: .center) }
            }
        }
    }

    /// The chosen row moves to the middle, so it is in the same place whatever loading its week adds or removes.
    private func select(_ row: Agenda.Row, proxy: ScrollViewProxy) {
        switch row.content {
        case .session(let session):
            if navigation.filter == .chats { navigation.showChat(session.ref) }
            else { navigation.showSession(session.ref, reveal: false) }
        case .event(let event): navigation.showEvent(event)
        }
        if filtering { navigation.day = row.start }
        else { jump(to: row.start, anchor: .row(row.id), proxy: proxy, animated: true) }
    }

    private var filterTitle: String {
        switch navigation.filter {
        case .all: "検索結果"
        case .recordings: "録音のみ"
        case .chats: "チャット履歴あり"
        }
    }

    private var tools: some View {
        @Bindable var navigation = navigation
        return HStack(spacing: 16) {
            Spacer()
            Button {
                showingSearch.toggle()
                if !showingSearch { navigation.query = "" }
                searching = showingSearch
            } label: { Image(systemName: "magnifyingglass") }
                .accessibilityLabel("検索").help("予定と録音を検索").keyboardShortcut("f", modifiers: .command)
            Menu {
                Picker("表示", selection: $navigation.filter) {
                    Text("予定と録音").tag(Agenda.Filter.all)
                    Text("録音のみ").tag(Agenda.Filter.recordings)
                    Text("チャット履歴あり").tag(Agenda.Filter.chats)
                }.pickerStyle(.inline)
                Divider()
                Button("表示するカレンダー…") { openSettings(.calendar) }
            } label: { Image(systemName: "slider.horizontal.3") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("絞り込み").help("絞り込み")
        }.buttonStyle(.plain).font(.system(size: 16))
            .foregroundStyle(KikimimiColor.agendaSecondary).padding(.horizontal, 12).frame(height: 36)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if env.agenda.error != nil || !env.recoveredSessions.isEmpty
                || !env.readiness.readiness.canRecord || env.calendar.access != .authorized {
                notices.padding(.vertical, 10)
            }
            HStack(spacing: 12) {
                Text("Kikimimi").font(.system(size: 15, weight: .bold))
                Spacer(minLength: 0)
                if env.activeRef == nil {
                    NewRecordingButton(env: env)
                        .keyboardShortcut("n", modifiers: .command)
                        .focused($newRecordingFocused)
                }
                AgendaOptions()
            }.frame(height: 44)
                .onChange(of: navigation.detail) { previous, current in
                    if previous == .prepare && current != .prepare && !env.recordingUnavailable {
                        newRecordingFocused = true
                    }
                }
        }
        .padding(.horizontal, 12)
        .overlay(alignment: .top) { AgendaDivider() }
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = env.agenda.error {
                Text(error).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
                Button("再読み込み") { env.refreshAgenda() }
            }
            if let newest = env.recoveredSessions.first {
                Button("前回の録音を復元しました（\(env.recoveredSessions.count)件） · 確認") {
                    navigation.showSession(newest)
                    env.recoveredSessions = []
                }.buttonStyle(.link)
            }
            if !env.readiness.readiness.canRecord {
                Button { navigation.showSetup() } label: {
                    Text(env.readiness.readiness.setupMessage + " 準備を続ける").multilineTextAlignment(.leading)
                }.buttonStyle(.link).foregroundStyle(KikimimiColor.warning)
            }
            if env.calendar.access != .authorized {
                Button("カレンダーのアクセスを設定…") { openSettings(.calendar) }.buttonStyle(.link)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct NewRecordingButton: View {
    let env: AppEnvironment
    var body: some View {
        Button { env.navigation.prepare() } label: {
            Label("新しい録音", systemImage: "plus")
        }
        .buttonStyle(AgendaButtonStyle())
        .disabled(env.recordingUnavailable || env.navigation.detail == .prepare)
        .help("予定なしの録音を準備")
        .accessibilityHint("録音名と入力元を確認する画面を開きます")
    }
}

/// Apart from the sidebar: the first visible row changes many times in one scroll, and only this view depends on it.
private struct AgendaList: View {
    enum Anchor: Hashable {
        case day(Date)
        case row(Agenda.Row.ID)
        case now
    }

    struct Entry: Identifiable {
        let id: Anchor
        let day: Date
        var row: Agenda.Row?
        var empty = false
        var hideNow = false
    }

    let env: AppEnvironment
    let entries: [Entry]
    let now: Date
    @Binding var trashing: SessionListing?
    let select: (Agenda.Row) -> Void
    @State private var top: Anchor?
    @State private var scrolling = false
    private var navigation: MainNavigation { env.navigation }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(entries) { entry in
                    Group {
                        if let row = entry.row {
                            AgendaListRow(env: env, row: row, now: now, selected: navigation.selected(row),
                                          trashing: $trashing, select: select).equatable()
                        } else if entry.id == .now {
                            // The frame on the row says what is now. The place stays: 「今日」 scrolls to it.
                            if entry.hideNow {
                                Color.clear.frame(height: 0).accessibilityHidden(true)
                            } else {
                                AgendaNow(now: now)
                            }
                        } else {
                            AgendaFlow(spacing: 4) {
                                AgendaDayLabel(day: entry.day)
                                if entry.empty, Calendar.current.isDate(navigation.day, inSameDayAs: entry.day) {
                                    Text("予定と録音はありません").kikimimiText(.small)
                                        .foregroundStyle(KikimimiColor.agendaSecondary)
                                }
                            }
                            .padding(.horizontal, 6).frame(minHeight: 28)
                            .overlay(alignment: .top) {
                                if entry.id != entries.first?.id {
                                    KikimimiColor.agendaLine.frame(height: 1).padding(.horizontal, 6)
                                }
                            }
                        }
                    }.id(entry.id)
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 6).padding(.bottom, 12)
        }
        // An identity anchor keeps the first visible row when an earlier week is inserted. It has to be view state: read
        // from anywhere else, a later redraw takes the row it finds for a request to scroll there.
        .scrollPosition(id: $top, anchor: .top)
        .onScrollPhaseChange { _, phase in
            switch phase {
            case .interacting: scrolling = true
            // Choosing a row or a day while the list still coasts decides the day; coming to rest must not change it
            case .animating: scrolling = false
            case .idle where scrolling:
                scrolling = false
                if let entry = entries.first(where: { $0.id == top }) { navigation.day = entry.day }
            default: break
            }
        }
    }
}

/// Compared by what it shows, so a scroll draws only the rows that come in.
private struct AgendaListRow: View, Equatable {
    let env: AppEnvironment
    let row: Agenda.Row
    let now: Date
    let selected: Bool
    @Binding var trashing: SessionListing?
    let select: (Agenda.Row) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.row == rhs.row && lhs.now == rhs.now && lhs.selected == rhs.selected
    }

    var body: some View {
        AgendaRow(env: env, row: row, now: now, selected: selected) { select(row) }
            .contextMenu {
                if let session = row.session {
                    if session.hasChat { Button("チャットを開く") { env.navigation.showChat(session.ref) } }
                    Button("録音を削除…") { trashing = session }.disabled(!env.canTrash(session))
                }
            }
    }
}

struct AgendaOptions: View {
    var body: some View {
        Menu {
            SettingsLink { Text("設定…") }
            Divider()
            Button("Kikimimiを終了") { NSApp.terminate(nil) }
        } label: {
            Image(systemName: "ellipsis").frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityLabel("設定と終了").help("設定と終了")
    }
}
