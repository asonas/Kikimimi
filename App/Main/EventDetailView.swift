import SwiftUI
import RecorderCore

struct EventDetailView: View {
    let event: CalendarEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text(event.title).kikimimiText(.title).textSelection(.enabled)
                Text("\(max(0, Int(event.end.timeIntervalSince(event.start) / 60)))分  ·  \(event.calendarTitle)  ·  参加者 \(event.attendees.count)人")
                    .kikimimiText(.label).foregroundStyle(KikimimiColor.secondary)
            }
            if let url = event.meetingURL {
                HStack {
                    Label(event.meetingName, systemImage: "video").kikimimiText(.body)
                    Spacer()
                    Link(destination: url) {
                        Label("会議に参加", systemImage: "arrow.up.right")
                            .font(.system(size: 14, weight: .medium)).padding(.horizontal, 14).frame(minHeight: 36)
                            .background(KikimimiColor.surface, in: Capsule())
                    }
                    .help(url.absoluteString)
                }
                .padding(16).background(KikimimiColor.eventMark.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
            }
            if let location = event.location, location != event.meetingURL?.absoluteString {
                Label(location, systemImage: "mappin.and.ellipse").kikimimiText(.body).textSelection(.enabled)
            }
            if let notes = event.notes {
                VStack(alignment: .leading, spacing: 10) {
                    Text("予定の説明").kikimimiText(.heading)
                    Text(notes).kikimimiText(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !event.attendees.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("参加者").kikimimiText(.heading)
                    Text(event.attendees.joined(separator: "、")).kikimimiText(.body).textSelection(.enabled)
                }
            }
            let links = event.links.filter { $0 != event.meetingURL }
            if !links.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("リンク").kikimimiText(.heading)
                    ForEach(links, id: \.absoluteString) { url in
                        Link(url.absoluteString, destination: url).kikimimiText(.body).underline().lineLimit(2)
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
