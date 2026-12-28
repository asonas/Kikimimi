import RecorderCore
import SwiftUI

extension KikimimiColor {
    static let savingPanel = adaptive(0xF4F4F6, 0x242429)
    static let agendaSecondary = adaptive(0x4E5B6D, 0xA8A29E)
    static let agendaWeekend = adaptive(0x616C7C, 0xA8A29E)
    static let agendaLine = adaptive(0xD5DCE5, 0x44403C)
    static let agendaToday = adaptive(0xA73810, 0xFFB699)
    static let agendaSelectedDay = adaptive(0xC34518, 0xC44721)
    static let agendaNowBadge = adaptive(0xC02B36, 0xCB3733)
    static let agendaSelected = adaptive(0xDFEBFC, 0x1C1917)
    static let agendaSelectedBorder = adaptive(0xADC7E9, 0, darkAlpha: 0)
    static let agendaSelectedShadow = adaptive(0, 0, lightAlpha: 0, darkAlpha: 0.08)
    static let agendaButtonBorder = adaptive(0xADB7C5, 0x64646C)
    static let agendaWeekBorder = adaptive(0, 0, lightAlpha: 0.08, darkAlpha: 0)
    static let agendaSource = adaptive(0xF8FAFD, 0x242429)
    static let agendaSourceBorder = adaptive(0x8793A4, 0, darkAlpha: 0)
    static let agendaSourceIcon = adaptive(0x265EAD, 0xA8A29E)
    static let agendaNoteBorder = adaptive(0x8793A4, 0x8A837E)
    static let agendaMeeting = adaptive(0xF3F6FB, 0x93BAF7, darkAlpha: 0.07)
    static let agendaMeetingBorder = adaptive(0, 0x44403C, lightAlpha: 0.08)
    static let agendaLiveBadge = adaptive(0xFDECE8, 0x3A1F1C)
    static let agendaProgress = adaptive(0x265EAD, 0xF5F5F4)
    static let agendaProgressText = adaptive(0x265EAD, 0xA8A29E)
    static let agendaTab = adaptive(0xA73810, 0xF5F5F4)
    static let agendaInk = adaptive(0x141D2C, 0xF5F5F4)
    static let agendaPanel = adaptive(0xF1F4F8, 0x242429)
    static let agendaBorder = adaptive(0x8793A4, 0x64646C)
    static let recordFill = adaptive(0xBB3913, 0xC44721)
    static let stopFill = adaptive(0xBD2430, 0xCB3733)
    static let recordingMark = adaptive(0xC34518, 0xFF8254)
    static let eventMark = adaptive(0x265EAD, 0x93BAF7)
    static let nowLine = adaptive(0xC02B36, 0xE8443C)
}

private func adaptive(_ light: Int, _ dark: Int, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let rgb = isDark ? dark : light
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: isDark ? darkAlpha : lightAlpha)
    })
}

/// The menu states share one palette. Accent text and filled buttons have separate
/// dark variants so that text remains readable on both the paper and the tinted rows.
enum AgendaMenuColor {
    static let weekSecondary = adaptive(0x4E5B6D, 0xC7C1DB)
    static let weekWeekend = adaptive(0x616C7C, 0xC7C1DB)
    static let weekInk = adaptive(0x141D2C, 0xF5F2FF)
    static let weekScheduled = adaptive(0x265EAD, 0x93B6F6)
    static let recordingMark = adaptive(0xBB3913, 0xFF8254)
    static let titleBorder = adaptive(0xD5D0E6, 0x69617F)
    static let header = LinearGradient(colors: [adaptive(0xE9E4FD, 0x39304F), adaptive(0xF5F4FF, 0x29253B)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
    static let surface = adaptive(0xFEFDFF, 0x201E2A)
    static let ink = adaptive(0x29263B, 0xF5F2FF)
    static let secondary = adaptive(0x554F69, 0xC7C1DB)
    static let line = adaptive(0xE7E4F0, 0x484359)
    static let accent = adaptive(0x5D48AD, 0xCCC0FF)
    static let accentFill = adaptive(0x5D48AD, 0x6953BF)
    static let selected = adaptive(0xEAE6FA, 0x393150)
    static let nowLine = adaptive(0xB3A4E6, 0x9787CD)
    static let scheduled = adaptive(0x5073B4, 0x93B6F6)
    static let live = adaptive(0xFFF0E9, 0x482F2D)
    static let liveText = adaptive(0xBB3913, 0xFFB699)
    static let noteBorder = adaptive(0xCDC8DD, 0x69617F)
}

private struct AgendaActionLabelStyle: LabelStyle {
    let spacing: CGFloat
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: spacing) { configuration.icon; configuration.title }
    }
}

struct AgendaButtonStyle: ButtonStyle {
    var menu = false
    var height: CGFloat = 28
    var fontSize: CGFloat = 13
    var strongBorder = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(AgendaActionLabelStyle(spacing: 7))
            .font(.system(size: fontSize, weight: menu ? .bold : .medium))
            .foregroundStyle(menu ? AgendaMenuColor.accent : KikimimiColor.agendaInk)
            .lineLimit(1).fixedSize().padding(.horizontal, 12)
            .frame(height: height)
            .background(menu ? AgendaMenuColor.selected : KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(menu ? AgendaMenuColor.line : strongBorder ? KikimimiColor.agendaBorder : KikimimiColor.agendaButtonBorder) }
            .clipShape(RoundedRectangle(cornerRadius: 7)).contentShape(RoundedRectangle(cornerRadius: 7))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.48)
    }
}

struct RecordButtonStyle: ButtonStyle {
    var stop = false
    var menu = false
    var manual = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let fill = stop ? KikimimiColor.stopFill : KikimimiColor.recordFill
        configuration.label.labelStyle(AgendaActionLabelStyle(spacing: menu ? 7 : 8))
            .font(.system(size: menu ? 13 : manual ? 15 : 14, weight: .bold))
            .lineLimit(1).fixedSize()
            .foregroundStyle(.white).padding(.horizontal, menu ? 12 : 16).frame(height: menu ? 28 : manual ? 38 : 34)
            .background(fill, in: RoundedRectangle(cornerRadius: menu ? 7 : 8))
            .contentShape(RoundedRectangle(cornerRadius: menu ? 7 : 8)).opacity(enabled ? (configuration.isPressed ? 0.78 : 1) : 0.5)
    }
}

struct AgendaWeek: View {
    let day: Date
    let rows: [Agenda.Row]
    let select: (Date) -> Void
    let today: () -> Void
    var menu = false
    /// The Monday of the week in view, which a swipe changes before `day` follows.
    @State private var page: Date?
    @State private var swiping = false
    @State private var pages = Self.mondays(around: .now)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let reach = 520
    private var accent: Color { menu ? AgendaMenuColor.accent : KikimimiColor.agendaToday }
    private var ink: Color { menu ? AgendaMenuColor.weekInk : KikimimiColor.agendaInk }

    var body: some View {
        VStack(spacing: menu ? 6 : 0) {
            HStack(spacing: 8) {
                Text(SessionDate.formatted(day, "yyyy年M月")).font(.system(size: 17, weight: .bold))
                    .foregroundStyle(menu ? AgendaMenuColor.ink : ink)
                Spacer()
                Button("今日", action: today)
                    .foregroundStyle(menu ? accent : ink)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 8).frame(height: 25)
                    .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(KikimimiColor.agendaWeekBorder) }
                HStack(spacing: 0) {
                    arrow(-1, label: "前の週", image: "chevron.left")
                    arrow(1, label: "次の週", image: "chevron.right")
                }
                .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(KikimimiColor.agendaWeekBorder) }
            }.frame(height: 25)
            weeks.padding(.vertical, menu ? 0 : 6)
        }
        .buttonStyle(.plain)
        .foregroundStyle(ink)
    }

    private static func monday(of date: Date) -> Date { Agenda.week(of: date, calendar: .current)[0] }

    /// Ten years either way of this week, drawn only as they come into view.
    private static func mondays(around date: Date) -> [Date] {
        let monday = monday(of: date)
        return (-reach...reach).compactMap { Calendar.current.date(byAdding: .weekOfYear, value: $0, to: monday) }
    }

    private var weeks: some View {
        let monday = Self.monday(of: day)
        return ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(pages, id: \.self) { week in
                    HStack(spacing: 0) {
                        ForEach(Agenda.week(of: week, calendar: .current), id: \.self) { dayButton($0) }
                    }
                    .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.never)
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $page)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: monday, initial: true) { old, new in
            guard page != new else { return }
            if !pages.contains(new) { pages = Self.mondays(around: new) }
            // One week over slides there; a jump to a distant date does not run through the weeks between
            let near = abs(Calendar.current.dateComponents([.day], from: old, to: new).day ?? 8) < 8
            withAnimation(page != nil && near && !reduceMotion ? .smooth(duration: 0.3) : nil) { page = new }
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { swiping = true }
            guard phase == .idle, swiping else { return }
            swiping = false
            // The same weekday of the week the swipe stopped at
            let offset = Calendar.current.dateComponents([.day], from: monday, to: Calendar.current.startOfDay(for: day)).day ?? 0
            if let page, page != monday, let date = Calendar.current.date(byAdding: .day, value: offset, to: page) { select(date) }
        }
    }

    private func arrow(_ offset: Int, label: String, image: String) -> some View {
        Button {
            if let date = Calendar.current.date(byAdding: .weekOfYear, value: offset, to: day) { select(date) }
        } label: {
            Image(systemName: image).font(.system(size: 11, weight: .medium))
                .frame(width: 31.5, height: 23).contentShape(Rectangle())
        }
        .accessibilityLabel(label).help(label)
    }

    private func dayButton(_ date: Date) -> some View {
        let cal = Calendar.current
        let selected = cal.isDate(date, inSameDayAs: day)
        // Compared as dates: asking the calendar about every row for each of the seven days took most of a redraw
        let end = cal.dateInterval(of: .day, for: date)?.end ?? date
        let items = rows.filter { date <= $0.start && $0.start < end }
        let count = items.count { $0.session != nil }
        return Button { select(date) } label: {
            VStack(spacing: 1) {
                Text(SessionDate.formatted(date, "E")).font(.system(size: 12)).frame(height: 17)
                    .foregroundStyle(menu ? AgendaMenuColor.weekSecondary : KikimimiColor.agendaSecondary)
                Text(SessionDate.formatted(date, "d")).font(.system(size: 13, weight: selected ? .bold : .medium))
                    .foregroundStyle(selected ? Color.white : cal.isDateInToday(date) ? accent
                                     : cal.isDateInWeekend(date) ? (menu ? AgendaMenuColor.weekWeekend : KikimimiColor.agendaWeekend) : ink)
                    .frame(width: 23, height: 23)
                    .background(selected ? (menu ? AgendaMenuColor.accentFill : KikimimiColor.agendaSelectedDay) : .clear, in: Circle())
                HStack(spacing: 3) {
                    if count > 0 { Circle().fill(KikimimiColor.recordingMark).frame(width: 4, height: 4) }
                    if items.count > count {
                        Circle().fill(menu ? AgendaMenuColor.weekScheduled : KikimimiColor.eventMark).frame(width: 4, height: 4)
                    }
                }.frame(height: 4)
            }
            .frame(maxWidth: .infinity).contentShape(Rectangle())
        }
        .accessibilityLabel(SessionDate.formatted(date, "M月d日 EEEE"))
        .accessibilityValue("予定\(items.count - count)件、録音\(count)件")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct AgendaDayLabel: View {
    let day: Date
    var menu = false
    var body: some View {
        HStack(spacing: menu ? 14 : 8) {
            if Calendar.current.isDateInToday(day) {
                Text("今日").font(.system(size: 14, weight: .bold)).foregroundStyle(menu ? AgendaMenuColor.accent : KikimimiColor.agendaToday)
            } else if Calendar.current.isDateInTomorrow(day) {
                Text("明日").bold()
            } else if Calendar.current.isDateInYesterday(day) {
                Text("昨日").bold()
            }
            Text(SessionDate.formatted(day, Calendar.current.isDate(day, equalTo: .now, toGranularity: .year)
                                       ? "M月d日 EEEE" : "yyyy年M月d日 EEEE"))
        }
        .font(.system(size: menu ? 14 : 13, weight: menu || !Calendar.current.isDateInToday(day) ? .bold : .medium))
        .foregroundStyle(menu ? AgendaMenuColor.ink : KikimimiColor.agendaSecondary)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

struct AgendaNow: View {
    let now: Date
    var menu = false
    var body: some View {
        HStack(spacing: 0) {
            Text(SessionDate.formatted(now, "HH:mm")).monospacedDigit().font(.system(size: 12, weight: .bold))
                .foregroundStyle(menu ? AgendaMenuColor.accent : .white).padding(.horizontal, 6).padding(.vertical, 1)
                .background(menu ? AgendaMenuColor.selected : KikimimiColor.agendaNowBadge, in: Capsule())
            (menu ? AgendaMenuColor.nowLine : KikimimiColor.nowLine).frame(height: 1).opacity(0.7)
        }
        .padding(.horizontal, 5).frame(height: menu ? 23 : 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("現在時刻、\(SessionDate.formatted(now, "H時mm分"))")
    }
}

extension CalendarEvent {
    var meetingName: String { Self.meetingName(for: meetingURL) ?? calendarTitle }

    static func meetingName(for url: URL?) -> String? {
        if let app = EventRemoteApp.expected(for: url) { return app.rawValue }
        return url?.host == "meet.google.com" ? "Google Meet" : url?.host
    }
}

struct AgendaRow: View {
    let env: AppEnvironment
    let row: Agenda.Row
    let now: Date
    var menu = false
    var selected = false
    let open: () -> Void

    var body: some View {
        let past = row.event.map { $0.end <= now } ?? false
        let live = row.session.map { env.activeRef?.id == $0.id } ?? false
        let underway = !menu && row.isUnderway(at: now)
        let muted = menu ? AgendaMenuColor.secondary : KikimimiColor.agendaSecondary
        Button(action: open) {
            HStack(spacing: 6) {
                Text(SessionDate.formatted(row.start, "HH:mm"))
                    .font(.system(size: 13, weight: .bold).monospacedDigit())
                    .foregroundStyle(muted).frame(width: 40, alignment: .leading)
                Capsule().fill(mark).frame(width: 3, height: 29).opacity(past ? 0.6 : 1)
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title).lineLimit(1).font(.system(size: 14, weight: .bold))
                        .foregroundStyle(past ? muted : menu ? AgendaMenuColor.ink : KikimimiColor.agendaInk)
                    HStack(spacing: 4) {
                        Image(systemName: row.session == nil ? "calendar" : "waveform")
                            .font(.system(size: 13)).foregroundStyle(mark).accessibilityHidden(true)
                        subtitle
                    }
                    .font(.system(size: 12)).lineLimit(1)
                    .foregroundStyle(live ? AgendaMenuColor.liveText : muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).frame(height: menu ? 45 : 44)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 7)
                        .fill(live ? AgendaMenuColor.live : menu ? AgendaMenuColor.selected : KikimimiColor.agendaSelected)
                        .shadow(color: menu || live ? .clear : KikimimiColor.agendaSelectedShadow, radius: 5, y: 2)
                        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(menu || live ? .clear : KikimimiColor.agendaSelectedBorder) }
                }
            }
            .contentShape(Rectangle())
        }
        .overlay {
            if underway {
                RoundedRectangle(cornerRadius: 7).strokeBorder(KikimimiColor.nowLine, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain).help(row.title)
        .accessibilityLabel("\(SessionDate.formatted(row.start, "H時mm分"))、\(row.session == nil ? "予定" : "録音")、\(row.title)")
        .accessibilityValue(spokenStatus)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var spokenStatus: String {
        let prefix = !menu && row.isUnderway(at: now) ? "進行中、" : ""
        if case .recording(let live) = env.recorder.phase, row.session?.id == live.ref.id {
            return "\(prefix)\(status)、経過時間 \(RecordingElapsed.string(startedAt: live.startedAt, now: .now))"
        }
        return prefix + status
    }

    private var mark: Color {
        if menu { return row.session == nil ? AgendaMenuColor.scheduled : AgendaMenuColor.recordingMark }
        return row.session == nil ? KikimimiColor.eventMark : KikimimiColor.recordingMark
    }

    @ViewBuilder private var subtitle: some View {
        if case .recording(let live) = env.recorder.phase, row.session?.id == live.ref.id {
            TimelineView(.periodic(from: live.startedAt, by: 1)) { context in
                Text("\(status) · \(RecordingElapsed.string(startedAt: live.startedAt, now: context.date))").monospacedDigit()
            }
        } else { Text(status) }
    }

    private var status: String {
        switch row.content {
        case .event(let event):
            if event.end <= now { return "録音なし · \(event.calendarTitle)" }
            let format = Calendar.current.isDate(event.start, inSameDayAs: event.end) ? "HH:mm" : "M月d日 HH:mm"
            return "\(SessionDate.formatted(event.end, format))まで · \(event.meetingName)"
        case .session(let session):
            let capture = env.localCapture(for: session.ref)
            let job = env.transcription.jobs.first { $0.id == session.id }?.state
            var pieces: [String] = []
            if session.recovered { pieces.append("復元済み") }
            if session.inputStopped { pieces.append("入力停止あり") }
            let page = SessionPage.resolve(state: session.state, job: job, localCapture: capture)
            if page == .document {
                pieces.append("録音済み")
                if let seconds = session.durationSeconds { pieces.append(SessionDate.duration(seconds)) }
                if session.hasChat { pieces.append("履歴あり") }
            } else if page == .recording, case .recording(_, true) = env.status {
                pieces.append("録音中・入力を確認")
            } else if page == .transcribing, case .waiting = job, let job {
                pieces.append(job.label)
            } else {
                pieces.append(SessionPage.statusText(state: session.state, job: job, localCapture: capture,
                                                     hasSummary: session.hasSummary))
            }
            return pieces.joined(separator: " · ")
        }
    }
}
