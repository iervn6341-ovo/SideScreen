import Foundation
import CoreFoundation

/// How long updates spent on the receiver between the complete access unit
/// reaching its decoder and the display. Absent from older clients.
struct ReceiverStageTimings {
    let count: Int
    let totalMs: Double
    let totalMaxMs: Double
    let decodeMs: Double
    let mainQueueMs: Double
    let drawWaitMs: Double
    let drawableMs: Double
    let renderMs: Double
    let presentMs: Double
    let pingMs: Double?
    /// Waiting for the rest of a frame's strips; 0 from a client that doesn't.
    let gateMs: Double
    let groupsComplete: Int
    /// Frames shown without all their strips: where a seam can still tear.
    let groupsPartial: Int

    init?(_ object: [String: Any]) {
        func number(_ key: String) -> Double? {
            guard let n = object[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            return d.isFinite && d >= 0 && d <= 60000 ? d : nil
        }
        guard let count = number("stageCount"), count >= 1,
              let total = number("stageTotalMs"), let totalMax = number("stageTotalMaxMs"),
              let decode = number("stageDecodeMs"), let mainQueue = number("stageMainQueueMs"),
              let drawWait = number("stageDrawWaitMs"), let drawable = number("stageDrawableMs"),
              let render = number("stageRenderMs"), let present = number("stagePresentMs") else { return nil }
        self.count = Int(count)
        totalMs = total; totalMaxMs = totalMax; decodeMs = decode; mainQueueMs = mainQueue
        drawWaitMs = drawWait; drawableMs = drawable; renderMs = render; presentMs = present
        pingMs = number("pingMs")
        gateMs = number("stageGateMs") ?? 0
        groupsComplete = Int(number("tileGroupsComplete") ?? 0)
        groupsPartial = Int(number("tileGroupsPartial") ?? 0)
    }
}

/// Local receiver durations only; never subtract unsynchronised device clocks.
struct ReceiverFeedback {
    let decodedFPS: Double
    let decodeAgeMs: Double
    let pending: Int
    let transport: String
    let assemblyMs: Double
    let assemblyMaxMs: Double
    let packets: Int
    let missingFragments: Int
    let lossEvents: Int
    let decodeQueueDrops: Int
    let presentationStage: String
    let presentationFPS: Double
    let presentationJitterMs: Double

    init?(_ object: [String: Any]) {
        func number(_ key: String, max limit: Double, optional: Bool = true) -> Double? {
            guard let value = object[key] else { return optional ? 0 : nil }
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            let d = n.doubleValue
            return d.isFinite && d >= 0 && d <= limit ? d : nil
        }
        guard let fps = number("decodedFps", max: 1000, optional: false),
              let age = number("decodeAgeMs", max: 60000, optional: false),
              let pending = number("pending", max: 1000, optional: false),
              let assembly = number("assemblyMs", max: 60000),
              let assemblyMax = number("assemblyMaxMs", max: 60000),
              let packets = number("packets", max: 10_000_000),
              let missing = number("missingFragments", max: 10_000_000),
              let losses = number("lossEvents", max: 100000),
              let drops = number("decodeQueueDrops", max: 100000),
              let presented = number("presentationFps", max: 1000),
              let jitter = number("presentationJitterMs", max: 60000) else { return nil }
        decodedFPS = fps; decodeAgeMs = age; self.pending = Int(pending)
        transport = object["transport"] as? String == "udp" ? "udp" : "tcp"
        assemblyMs = assembly; assemblyMaxMs = assemblyMax
        self.packets = Int(packets); missingFragments = Int(missing)
        lossEvents = Int(losses); decodeQueueDrops = Int(drops)
        presentationStage = object["presentationStage"] as? String == "drawablePresented" ? "drawablePresented" : "surfaceReleaseOrUnknown"
        presentationFPS = presented; presentationJitterMs = jitter
    }
}
