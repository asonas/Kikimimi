import SwiftUI
import RecorderCore

struct EventDetailView: View {
    let event: CalendarEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title).font(.system(size: 23, weight: .bold)).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                Text("\(max(0, Int(event.end.timeIntervalSince(event.start) / 60)))分  ·  \(event.calendarTitle)  ·  参加者 \(event.attendees.count)人")
                    .font(.system(size: 13)).foregroundStyle(KikimimiColor.agendaSecondary)
            }
            if let url = event.meetingURL {
                HStack(spacing: 12) {
                    Image(systemName: "video").font(.system(size: 17)).frame(width: 21)
                        .foregroundStyle(KikimimiColor.eventMark).accessibilityHidden(true)
                    Text(event.meetingName).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    Spacer()
                    Link(destination: url) {
                        HStack(spacing: 8) {
                            Text("会議に参加")
                            Image(systemName: "arrow.up.right").font(.caption).accessibilityHidden(true)
                        }
                        .font(.system(size: 14, weight: .medium)).foregroundStyle(KikimimiColor.eventMark)
                        .padding(.horizontal, 10).frame(height: 31)
                        .background(KikimimiColor.surface, in: RoundedRectangle(cornerRadius: 7))
                        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(KikimimiColor.agendaMeetingBorder) }
                    }
                    .buttonStyle(.plain).fixedSize().help(url.absoluteString)
                    .accessibilityHint("会議を開きます。録音は始まりません。")
                }
                .padding(.horizontal, 12).frame(height: 42)
                .background(KikimimiColor.agendaMeeting, in: RoundedRectangle(cornerRadius: 7))
            }
            if let location = event.location, location != event.meetingURL?.absoluteString {
                Label(location, systemImage: "mappin.and.ellipse").font(.system(size: 14)).lineSpacing(5).textSelection(.enabled)
            }
            if let notes = event.notes {
                VStack(alignment: .leading, spacing: 8) {
                    Text("予定の説明").font(.system(size: 16, weight: .bold)).accessibilityAddTraits(.isHeader)
                    Text(notes).font(.system(size: 14)).lineSpacing(5).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !event.attendees.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("参加者").font(.system(size: 16, weight: .bold)).accessibilityAddTraits(.isHeader)
                    Text(event.attendees.joined(separator: "、")).font(.system(size: 14)).lineSpacing(5).textSelection(.enabled)
                }
            }
            let links = event.links.filter { $0 != event.meetingURL }
            if !links.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("リンク").font(.system(size: 16, weight: .bold)).accessibilityAddTraits(.isHeader)
                    ForEach(links, id: \.absoluteString) { url in
                        Link(url.absoluteString, destination: url).font(.system(size: 14)).lineSpacing(5).underline().lineLimit(2)
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
