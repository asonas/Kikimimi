import RecorderCore
import SwiftUI

extension KikimimiColor {
    static let agendaInk = adaptive(0x20232B, 0xF5F5F4)
    static let agendaPanel = adaptive(0xF4F4F6, 0x242429)
    static let agendaBorder = adaptive(0xDADBE0, 0x64646C)
    static let recordFill = Color(red: 196/255, green: 71/255, blue: 33/255)
    static let stopFill = Color(red: 203/255, green: 55/255, blue: 51/255)
    static let recordingMark = adaptive(0xEE562B, 0xFF8254)
    static let eventMark = adaptive(0x4379C2, 0x93BAF7)
    static let nowLine = Color(red: 232/255, green: 68/255, blue: 60/255)
}

private func adaptive(_ light: Int, _ dark: Int) -> Color {
    Color(nsColor: NSColor(name: nil) { appearance in
        let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                       blue: CGFloat(rgb & 255) / 255, alpha: 1)
    })
}

/// The menu states share one palette. Accent text and filled buttons have separate
/// dark variants so that text remains readable on both the paper and the tinted rows.
enum AgendaMenuColor {
    static let header = LinearGradient(colors: [adaptive(0xE9E4FD, 0x39304F), adaptive(0xF5F4FF, 0x29253B)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
    static let surface = adaptive(0xFEFDFF, 0x201E2A)
    static let ink = adaptive(0x29263B, 0xF5F2FF)
    static let secondary = adaptive(0x69657A, 0xC7C1DB)
    static let line = adaptive(0xE7E4F0, 0x484359)
    static let accent = adaptive(0x5D48AD, 0xCCC0FF)
    static let accentFill = adaptive(0x5D48AD, 0x6953BF)
    static let selected = adaptive(0xF0EDFC, 0x393150)
    static let nowLine = adaptive(0xB3A4E6, 0x9787CD)
    static let scheduled = adaptive(0x5073B4, 0x93B6F6)
    static let live = adaptive(0xFFF0E9, 0x482F2D)
    static let liveText = adaptive(0xBE401D, 0xFFB699)
    static let noteBorder = adaptive(0xCDC8DD, 0x69617F)
}

struct AgendaButtonStyle: ButtonStyle {
    var menu = false
    var minWidth: CGFloat = 0
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: menu ? .semibold : .medium))
            .foregroundStyle(menu ? AgendaMenuColor.accent : KikimimiColor.agendaInk)
            .lineLimit(1).fixedSize().padding(.horizontal, 15)
            .frame(minWidth: minWidth, minHeight: 36)
            .background(menu ? AgendaMenuColor.selected : KikimimiColor.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(menu ? AgendaMenuColor.line : KikimimiColor.agendaBorder) }
            .clipShape(Capsule()).contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.48)
    }
}

struct RecordButtonStyle: ButtonStyle {
    var stop = false
    var menu = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let fill = stop ? KikimimiColor.stopFill : KikimimiColor.recordFill
        configuration.label.font(.system(size: menu ? 13 : 14, weight: .bold))
            .lineLimit(1).fixedSize()
            .foregroundStyle(.white).padding(.horizontal, 16).frame(minHeight: menu ? 36 : 40)
            .background(fill, in: Capsule())
            .contentShape(Capsule()).opacity(enabled ? (configuration.isPressed ? 0.78 : 1) : 0.5)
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
    private var accent: Color { menu ? AgendaMenuColor.accent : AgendaMenuColor.liveText }
    private var ink: Color { menu ? AgendaMenuColor.ink : KikimimiColor.agendaInk }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Text(SessionDate.formatted(day, "yyyy年M月")).font(.system(size: 21, weight: .bold))
                Spacer()
                Button("今日", action: today)
                    .foregroundStyle(menu ? accent : ink)
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(KikimimiColor.surface, in: Capsule())
                HStack(spacing: 0) {
                    arrow(-1, label: "前の週", image: "chevron.left")
                    arrow(1, label: "次の週", image: "chevron.right")
                }
                .background(KikimimiColor.surface, in: Capsule())
            }
            weeks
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
                .frame(width: 32, height: 28).contentShape(Rectangle())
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
            VStack(spacing: 4) {
                Text(SessionDate.formatted(date, "E")).font(.system(size: 12))
                    .foregroundStyle(menu ? AgendaMenuColor.secondary : KikimimiColor.secondary)
                Text(SessionDate.formatted(date, "d")).font(.system(size: 17, weight: selected ? .bold : .medium))
                    .foregroundStyle(selected ? Color.white : cal.isDateInToday(date) ? accent
                                     : cal.isDateInWeekend(date) ? (menu ? AgendaMenuColor.secondary : KikimimiColor.secondary) : ink)
                    .frame(width: 34, height: 34)
                    .background(selected ? (menu ? AgendaMenuColor.accentFill : KikimimiColor.recordFill) : .clear, in: Circle())
                HStack(spacing: 3) {
                    if count > 0 { Circle().fill(KikimimiColor.recordingMark).frame(width: 5, height: 5) }
                    if items.count > count {
                        Circle().fill(menu ? AgendaMenuColor.scheduled : KikimimiColor.eventMark).frame(width: 5, height: 5)
                    }
                }.frame(height: 5)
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
        HStack(spacing: 8) {
            if Calendar.current.isDateInToday(day) {
                Text("今日").bold().foregroundStyle(menu ? AgendaMenuColor.accent : AgendaMenuColor.liveText)
            } else if Calendar.current.isDateInTomorrow(day) {
                Text("明日").bold()
            } else if Calendar.current.isDateInYesterday(day) {
                Text("昨日").bold()
            }
            Text(SessionDate.formatted(day, Calendar.current.isDate(day, equalTo: .now, toGranularity: .year)
                                       ? "M月d日 EEEE" : "yyyy年M月d日 EEEE"))
        }
        .font(.system(size: 14, weight: menu ? .semibold : .medium))
        .foregroundStyle(menu ? AgendaMenuColor.ink : KikimimiColor.secondary)
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

struct AgendaNow: View {
    let now: Date
    var menu = false
    var body: some View {
        HStack(spacing: 0) {
            Text(SessionDate.formatted(now, "HH:mm")).monospacedDigit().font(.system(size: 12, weight: .bold))
                .foregroundStyle(menu ? AgendaMenuColor.accent : .white).padding(.horizontal, 10).padding(.vertical, 3)
                .background(menu ? AgendaMenuColor.selected : KikimimiColor.stopFill, in: Capsule())
            (menu ? AgendaMenuColor.nowLine : KikimimiColor.nowLine).frame(height: 1).opacity(0.7)
        }
        .padding(.horizontal, 6).frame(height: 38)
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
        let muted = menu ? AgendaMenuColor.secondary : KikimimiColor.secondary
        Button(action: open) {
            HStack(spacing: 12) {
                Text(SessionDate.formatted(row.start, "HH:mm"))
                    .font(.system(size: menu ? 14 : 15, weight: .medium).monospacedDigit())
                    .foregroundStyle(muted).frame(width: 48, alignment: .leading)
                Capsule().fill(mark).frame(width: 3, height: 42).opacity(past ? 0.6 : 1)
                VStack(alignment: .leading, spacing: 6) {
                    Text(row.title).lineLimit(1).font(.system(size: menu ? 14 : 15, weight: .semibold))
                        .foregroundStyle(past ? muted : menu ? AgendaMenuColor.ink : KikimimiColor.agendaInk)
                    HStack(spacing: 6) {
                        Image(systemName: row.session == nil ? "calendar" : "waveform")
                            .foregroundStyle(mark).accessibilityHidden(true)
                        subtitle
                    }
                    .font(.system(size: 12)).lineLimit(1)
                    .foregroundStyle(live ? AgendaMenuColor.liveText : muted)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).frame(minHeight: menu ? 67 : 74)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(live ? AgendaMenuColor.live : menu ? AgendaMenuColor.selected : KikimimiColor.surface)
                        .shadow(color: .black.opacity(menu || live ? 0 : 0.08), radius: 5, y: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .overlay {
            if underway {
                RoundedRectangle(cornerRadius: 12).strokeBorder(KikimimiColor.nowLine, lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
        .padding(.vertical, underway ? 3 : 0)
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
        if menu { return row.session == nil ? AgendaMenuColor.scheduled : KikimimiColor.recordingMark }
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
