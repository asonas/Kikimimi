import Foundation
import RecorderCore

@MainActor func seedHistory(_ store: SessionStore) async throws {
    for (title, ago, duration) in [("朝のアイデアメモ", 16080.0, 266.0), ("駅前朝市の運営者インタビュー", 12480.0, 1938.0)] {
        let created = try await store.create(.init(title: title, remote: .app(bundleID: "us.zoom.xos", name: "Zoom Workplace")), mic: .mic(deviceUID: "fixture", deviceName: fixtureMic.name, channel: nil, deviceChannels: 1), remote: .app(bundleID: "us.zoom.xos", name: "Zoom Workplace"), app: .init(version: "fixture", build: "0", os: "fixture"))
        let start = Date().addingTimeInterval(-ago)
        for track in Track.allCases { try Data([0]).write(to: created.ref.folder.audio(track)) }
        _ = try await store.update(created.ref) { meta in
            meta.startedAt = start
            meta.capture = .finished(endedAt: start.addingTimeInterval(duration), reason: .user)
            for track in Track.allCases {
                meta.tracks[track]?.firstSampleHostSeconds = 100
                meta.tracks[track]?.audio = .init(file: created.ref.folder.audio(track).lastPathComponent, sampleRate: 16000, frames: Int64(duration * 16000), peakDBFS: -12)
            }
        }
        if title.hasPrefix("駅前") {
            let words = ["朝市を始めたきっかけをお話しします。", "よろしくお願いします。", "商店街の皆さんと相談しました。", "来場者の反応はいかがでしたか。", "写真を撮って紹介してくださる方が増えました。", "冬号でも地域のつながりを紹介します。"]
            let rows: [[String: Any]] = words.enumerated().map { i, text in ["id": "fixture-\(i)", "start": Double(i * 12), "end": Double(i * 12 + 8), "speaker": i % 2 == 0 ? "remote" : "self", "text": text, "avgLogprob": 0, "noSpeechProb": 0, "compressionRatio": 1] }
            let file: [String: Any] = ["schemaVersion": 2, "createdAt": ISO8601DateFormatter().string(from: start), "transcriber": ["engine": "fixture", "engineVersion": "1", "model": "fixture", "language": "ja", "chunking": "fixture"], "tracks": ["self": "transcribed", "remote": "transcribed"], "segments": rows]
            try JSONSerialization.data(withJSONObject: file).write(to: created.ref.folder.segments)
            try "# 駅前朝市の運営者インタビュー\n\n朝市の魅力は出店者と来場者が直接話せること。冬号では運営の工夫と地域とのつながりを紹介する。\n\n- 写真の候補を共有する\n- 次回開催日を確認する\n".write(to: created.ref.folder.summary, atomically: true, encoding: .utf8)
            try "相手: 朝市を始めたきっかけをお話しします。\n自分: よろしくお願いします。\n相手: 商店街の皆さんと相談しました。\n自分: 来場者の反応はいかがでしたか。\n相手: 写真を撮って紹介してくださる方が増えました。\n自分: 冬号でも地域のつながりを紹介します。\n".write(to: created.ref.folder.transcript, atomically: true, encoding: .utf8)
            try await store.appendNote(created.ref, .init(kind: .memo("冬号の写真候補を確認する")))
        }
        created.lease.release()
    }
}
