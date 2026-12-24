import Foundation

/// Bounded, reference-preserving UDP assembly. All calls use the session queue.
/// Complete frames are delivered immediately; the deadline only expires holes.
final class DatagramVideoBuffer {
    struct Frame { let id: UInt32; let data: Data; let isSync: Bool; let assemblyMs: Double }
    private struct Assembly {
        let count: Int; let sync: Bool; let started: UInt64
        var pieces: [Int: Data] = [:]
    }
    var onFrame: ((Frame) -> Void)?
    var onLoss: (() -> Void)?
    private var frames: [UInt64: Assembly] = [:]
    private var expected: UInt64?
    private var newest: UInt64 = 0
    private var recoveryFloor: UInt64 = 0
    private var waitingForSync = true
    private var bytes = 0
    private(set) var packets = 0
    private(set) var missingFragments = 0
    private(set) var lossEvents = 0
    private(set) var lastFrameID: UInt32 = 0
    private var assemblyTotal = 0.0
    private var assemblyMax = 0.0
    private var delivered = 0
    // Hard assembly bound, not a delay applied to complete frames. It starts at
    // three 60 Hz periods and stretches when a given-up frame's fragments turn
    // up later: the link (AWDL hopping channels, a shared radio) was slow, not
    // lossy, and giving up costs an IDR plus a torn picture until it lands.
    static let baseDeadlineNs: UInt64 = 50_000_000
    static let maxDeadlineNs: UInt64 = 160_000_000
    static let deadlineMarginNs: UInt64 = 15_000_000
    static let calmResetNs: UInt64 = 10_000_000_000
    /// Frames in flight before the oldest incomplete one is given up. Strips at
    /// 60 Hz overlap on a slow link; three only covered ~33 ms.
    static let maxInProgressFrames = 8
    private(set) var deadlineNs: UInt64 = DatagramVideoBuffer.baseDeadlineNs
    var deadlineMs: Int { Int(deadlineNs / 1_000_000) }
    private var lastLateNs: UInt64 = 0
    /// Start times of frames given up, so a late fragment can say how late it was.
    private var abandonedStarts: [UInt64: UInt64] = [:]
    private(set) var lateFragments = 0
    private(set) var deadlineLosses = 0
    private(set) var overflowLosses = 0
    private(set) var otherLosses = 0
    var hasPending: Bool { !frames.isEmpty }
    /// Dropping packets until the next IDR (session queue).
    var needsSync: Bool { waitingForSync }
    var nextExpiryNs: UInt64? { frames.values.map { $0.started + deadlineNs }.min() }

    func accept(_ packet: Data, now: UInt64) {
        guard (11...1210).contains(packet.count) else { return }
        let b = [UInt8](packet)
        let wire = b[0..<4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let index = Int(b[4]) * 256 + Int(b[5]), count = Int(b[6]) * 256 + Int(b[7])
        guard count > 0, count <= 13982, index < count,
              index == count - 1 || packet.count == 1210 else { return }
        // Unwrap the 32-bit counter, tolerating old reordered packets at wrap.
        var id = (newest & ~UInt64(UInt32.max)) | UInt64(wire)
        if id + 0x80000000 < newest { id += 0x100000000 }
        else if id > newest + 0x80000000, id >= 0x100000000 { id -= 0x100000000 }
        if id < recoveryFloor || (expected.map { id < $0 } ?? false) {
            noteLate(id, now: now); return
        }
        newest = max(newest, id); packets += 1
        let sync = b[8] & 1 != 0
        if waitingForSync && !sync { onLoss?(); return }
        if frames[id] == nil {
            if frames.count >= Self.maxInProgressFrames { overflowLosses += 1; lose(); if !sync { return } }
            frames[id] = Assembly(count: count, sync: sync, started: now)
            if expected == nil { expected = id }
        }
        guard var frame = frames[id] else { return }
        guard frame.count == count, frame.sync == sync else { otherLosses += 1; lose(); return }
        if frame.pieces[index] == nil {
            let payload = Data(packet.dropFirst(10))
            guard bytes + payload.count <= 16 * 1024 * 1024 else { otherLosses += 1; lose(); return }
            frame.pieces[index] = payload; bytes += payload.count; frames[id] = frame
        }
        drain(now: now)
    }

    func expire(now: UInt64) {
        if frames.values.contains(where: { now >= $0.started && now - $0.started >= deadlineNs }) {
            deadlineLosses += 1
            lose()
        }
        if deadlineNs > Self.baseDeadlineNs, now > lastLateNs, now - lastLateNs >= Self.calmResetNs {
            deadlineNs = Self.baseDeadlineNs
        }
    }

    /// A fragment of a frame already given up or skipped: wait longer next time.
    private func noteLate(_ id: UInt64, now: UInt64) {
        guard let start = abandonedStarts[id], now > start else { return }
        lateFragments += 1
        lastLateNs = now
        let needed = now - start + Self.deadlineMarginNs
        deadlineNs = min(max(needed, deadlineNs), Self.maxDeadlineNs)
    }

    private func abandon(_ id: UInt64, started: UInt64) {
        abandonedStarts[id] = started
        if abandonedStarts.count > 32, let oldest = abandonedStarts.keys.min() {
            abandonedStarts.removeValue(forKey: oldest)
        }
    }

    private func drain(now: UInt64) {
        while let id = expected, !frames.isEmpty {
            var next = id
            if frames[id] == nil || frames[id]?.pieces.count != frames[id]?.count {
                // A complete IDR can safely replace an incomplete reference chain.
                guard let sync = frames.keys.sorted().first(where: { frames[$0]!.sync && frames[$0]!.pieces.count == frames[$0]!.count }) else { return }
                next = sync
                for old in frames.keys.filter({ $0 < sync }) {
                    let dropped = frames.removeValue(forKey: old)!
                    abandon(old, started: dropped.started)
                    bytes -= dropped.pieces.values.reduce(0) { $0 + $1.count }
                }
            }
            guard let frame = frames[next], frame.pieces.count == frame.count else { return }
            frames.removeValue(forKey: next)
            var data = Data()
            for index in 0..<frame.count { data.append(frame.pieces[index]!) }
            bytes -= data.count
            expected = next + 1; waitingForSync = false
            let age = Double(now - frame.started) / 1e6
            delivered += 1; assemblyTotal += age; assemblyMax = max(assemblyMax, age)
            lastFrameID = UInt32(truncatingIfNeeded: next)
            onFrame?(Frame(id: lastFrameID, data: data, isSync: frame.sync, assemblyMs: age))
        }
    }

    func lose() {
        missingFragments += frames.values.reduce(0) { $0 + $1.count - $1.pieces.count }
        lossEvents += 1
        for (id, frame) in frames { abandon(id, started: frame.started) }
        recoveryFloor = newest
        frames.removeAll(); bytes = 0; expected = nil; waitingForSync = true
        onLoss?()
    }

    func takeTelemetry() -> [String: Any] {
        let result: [String: Any] = ["transport": "udp", "packets": packets,
            "missingFragments": missingFragments, "lossEvents": lossEvents,
            "assemblyMs": delivered > 0 ? assemblyTotal / Double(delivered) : 0,
            "assemblyMaxMs": assemblyMax, "lastReceivedFrameID": lastFrameID,
            "lossDeadline": deadlineLosses, "lossGapSkipped": overflowLosses, "lossOther": otherLosses,
            "lateFragments": lateFragments, "udpDeadlineMs": deadlineMs]
        packets = 0; missingFragments = 0; lossEvents = 0
        lateFragments = 0; deadlineLosses = 0; overflowLosses = 0; otherLosses = 0
        delivered = 0; assemblyTotal = 0; assemblyMax = 0
        return result
    }
}
