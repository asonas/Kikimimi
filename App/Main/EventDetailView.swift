import SwiftUI
import RecorderCore

struct EventDetailView: View {
    let event: CalendarEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                Text(event.title).kikimimiText(.title).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                Text("\(max(0, Int(event.end.timeIntervalSince(event.start) / 60)))分  ·  \(event.calendarTitle)  ·  参加者 \(event.attendees.count)人")
                    .kikimimiText(.label).foregroundStyle(KikimimiColor.secondary)
            }
            if let url = event.meetingURL {
                HStack(spacing: 12) {
                    Image(systemName: "video").font(.system(size: 18))
                        .foregroundStyle(KikimimiColor.eventMark).accessibilityHidden(true)
                    Text(event.meetingName).kikimimiText(.body)
                    Spacer()
                    Link(destination: url) {
                        HStack(spacing: 8) {
                            Text("会議に参加")
                            Image(systemName: "arrow.up.right").font(.caption).accessibilityHidden(true)
                        }
                        .font(KikimimiFont.label.font).foregroundStyle(KikimimiColor.eventMark)
                        .padding(.horizontal, 16).frame(minHeight: 38)
                        .background(KikimimiColor.surface, in: Capsule())
                        .overlay { Capsule().strokeBorder(KikimimiColor.line) }
                    }
                    .buttonStyle(.plain).fixedSize().help(url.absoluteString)
                    .accessibilityHint("会議を開きます。録音は始まりません。")
                }
                .padding(.horizontal, 16).frame(minHeight: 68)
                .background(KikimimiColor.eventMark.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
            }
            if let location = event.location, location != event.meetingURL?.absoluteString {
                Label(location, systemImage: "mappin.and.ellipse").kikimimiText(.body).textSelection(.enabled)
            }
            if let notes = event.notes {
                VStack(alignment: .leading, spacing: 16) {
                    Text("予定の説明").kikimimiText(.heading).accessibilityAddTraits(.isHeader)
                    Text(notes).kikimimiText(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            if !event.attendees.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("参加者").kikimimiText(.heading).accessibilityAddTraits(.isHeader)
                    Text(event.attendees.joined(separator: "、")).kikimimiText(.body).textSelection(.enabled)
                }
            }
            let links = event.links.filter { $0 != event.meetingURL }
            if !links.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("リンク").kikimimiText(.heading).accessibilityAddTraits(.isHeader)
                    ForEach(links, id: \.absoluteString) { url in
                        Link(url.absoluteString, destination: url).kikimimiText(.body).underline().lineLimit(2)
                    }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
