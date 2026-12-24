import Foundation
import OSLog
import RecorderCore
import UserNotifications

@MainActor final class MicrophoneOutageNotifier: NSObject, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter?
    private let identifier = "microphone-outage"
    private let logger = Logger(subsystem: "as.ason.Kikimimi", category: "microphone-outage")
    private var recording = false
    private var operation: Task<Void, Never>?

    override init() {
        center = AppDelegate.isHeadless ? nil : .current()
        super.init()
        center?.delegate = self
    }

    func phaseChanged(_ phase: RecordingPhase) {
        guard let center else { return }
        guard case .recording = phase else { recording = false; return }
        guard !recording else { return }
        recording = true
        Task {
            guard await center.notificationSettings().authorizationStatus == .notDetermined else { return }
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                if !granted {
                    logger.info("Notification authorization denied")
                }
            } catch { logger.error("Notification authorization failed: \(error)") }
        }
    }

    func notify() {
        guard let center else { return }
        // Keep removal behind an in-flight add so recovery cannot leave a late banner behind.
        let previous = operation
        operation = Task {
            await previous?.value
            guard await center.notificationSettings().authorizationStatus != .denied else {
                logger.info("Microphone outage notification skipped: authorization denied")
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "自分の音声が届いていません"
            content.body = "録音は続いていますが、自分の声が入っていません。マイクの接続を確認してください。"
            content.sound = .default
            do { try await center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) }
            catch { logger.error("Microphone outage notification failed: \(error)") }
        }
    }

    func withdraw() {
        guard let center else { return }
        let previous = operation
        operation = Task {
            await previous?.value
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        await MainActor.run { AppDelegate.showMainWindow?() }
    }
}
