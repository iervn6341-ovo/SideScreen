import Foundation

/// Explicit one-launch local diagnostic. Never persists in user preferences.
/// A consumed request does not affect the next normal launch.
enum CaptureOnlyDiagnostic {
    static func accepts(_ timestamp: TimeInterval, now: TimeInterval) -> Bool {
        timestamp.isFinite && now >= timestamp && now - timestamp < 600
    }
    static let enabled: Bool = {
        let url = URL(fileURLWithPath: "/tmp/sidescreen-capture-only.request")
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let timestamp = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              accepts(timestamp, now: Date().timeIntervalSince1970) else { return false }
        // Fail closed if this launch cannot consume the request.
        do { try FileManager.default.removeItem(at: url) } catch { return false }
        debugLog("CAPTURE-ONLY diagnostic active for this launch: capture continues without receivers; no preprocessing/encoding/video output")
        return true
    }()
}
