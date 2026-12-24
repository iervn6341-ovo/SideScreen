import Foundation
import UserNotifications

/// Tells the user when a tablet drops while the server keeps running: the
/// stream just freezes on the tablet, and nothing on the Mac said why
/// (2026-11-01: adb went offline mid-stream). A reconnect within `grace`
/// stays silent, so a quick replug or renegotiation does not notify.
final class DisconnectNotifier {
    private let grace: TimeInterval
    private let post: (_ title: String, _ body: String, _ id: String) -> Void
    private let schedule: (_ delay: TimeInterval, _ work: @escaping () -> Void) -> Void
    private var generation: [Int: Int] = [:] // main thread

    init(grace: TimeInterval = 2,
         post: @escaping (String, String, String) -> Void = DisconnectNotifier.postUserNotification,
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.grace = grace
        self.post = post
        self.schedule = schedule
    }

    /// Main thread.
    func connected(display: Int) {
        generation[display, default: 0] += 1
    }

    /// Main thread. Only for a drop the user did not ask for: stopping the
    /// server never calls this.
    func disconnected(display: Int, usb: Bool) {
        generation[display, default: 0] += 1
        let expected = generation[display]
        schedule(grace) { [weak self] in
            guard let self, self.generation[display] == expected else { return }
            let hint = usb ? "Check the USB cable and that adb still sees the tablet."
                           : "Check that both devices are on the same Wi-Fi."
            self.post("Tablet disconnected",
                      "Display \(display + 1) lost its tablet. \(hint) Streaming resumes when the tablet connects again.",
                      "sidescreen.disconnect.\(display)")
        }
    }

    private static var authorizationRequested = false

    static func postUserNotification(title: String, body: String, id: String) {
        // UNUserNotificationCenter raises outside an app bundle (swift test).
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        let deliver = {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            // Same id per display: a newer drop replaces the older banner.
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
        guard !authorizationRequested else { deliver(); return }
        authorizationRequested = true
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { debugLog("Disconnect notification permission failed: \(error.localizedDescription)") }
            if granted { deliver() }
        }
    }
}
