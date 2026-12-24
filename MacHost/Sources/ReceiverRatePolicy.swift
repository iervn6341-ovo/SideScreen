import Foundation

/// Optional, explicit auto mode. Low FPS alone never means congestion:
/// a static desktop legitimately produces few new frames.
struct ReceiverRatePolicy {
    private(set) var current: Int = 0
    private var ceiling = 0
    private var bad = 0
    private var good = 0
    mutating func update(ceiling requested: Int, ageMs: Double, pending: Int, fps: Int, assemblyMaxMs: Double = 0, lossEvents: Int = 0, decodeQueueDrops: Int = 0, hasDecodedFrames: Bool = true) -> Int? {
        let limit = max(5, requested)
        if ceiling != limit { ceiling = limit; current = limit; bad = 0; good = 0 }
        guard ageMs.isFinite, ageMs >= 0, pending >= 0, assemblyMaxMs.isFinite, assemblyMaxMs >= 0, lossEvents >= 0, decodeQueueDrops >= 0 else { return nil }
        let old = current
        if max(ageMs, assemblyMaxMs) > max(40, 2000.0 / Double(max(1, fps))) || pending >= 2 || lossEvents > 0 || decodeQueueDrops > 0 {
            bad += 1; good = 0
            if bad >= 2 { current = max(min(20, ceiling), current * 4 / 5); bad = 0 }
        } else if hasDecodedFrames && ageMs < 20 && pending == 0 {
            good += 1; bad = 0
            if good >= 5 { current = min(ceiling, max(current + 1, current * 11 / 10)); good = 0 }
        } else { bad = 0; good = 0 }
        return current == old ? nil : current
    }
}
