import SwiftUI
import RecorderCore

struct EventDetailView: View {
    let env: AppEnvironment
    let event: CalendarEvent

    var body: some View {
        MainPage {
            VStack(alignment: .leading, spacing: 4) {
                Text(event.title).kikimimiText(.title).textSelection(.enabled)
                Text("\(SessionDate.upcoming(start: event.start, end: event.end).replacingOccurrences(of: "  ", with: " "))  /  \(event.calendarTitle)")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            if let location = event.location {
                VStack(alignment: .leading, spacing: 8) {
                    Text("場所").kikimimiText(.heading)
                    Text(location).kikimimiText(.body).textSelection(.enabled)
                }
            }
            if !event.attendees.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("参加者").kikimimiText(.heading)
                    ForEach(event.attendees.indices, id: \.self) { index in
                        Text(event.attendees[index]).kikimimiText(.body)
                    }
                }
            }
            if !event.links.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("リンク").kikimimiText(.heading)
                    ForEach(event.links, id: \.absoluteString) { url in
                        Link(url.absoluteString, destination: url).kikimimiText(.body).underline().lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let notes = event.notes {
                VStack(alignment: .leading, spacing: 8) {
                    Text("説明").kikimimiText(.heading)
                    Text(notes).kikimimiText(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            Button("録音を準備") { env.navigation.prepare(event: event) }
                .buttonStyle(KikimimiButtonStyle.primary)
                .disabled(!env.readiness.readiness.canRecord || env.recorder.phase.isCapturing || env.termination.requested)
        }
    }
}
