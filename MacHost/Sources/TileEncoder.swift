import CoreGraphics
import CoreMedia
import Foundation
import os
import VideoToolbox

/// Horizontal strips covering one encoded frame. Heights are multiples of 16
/// (HEVC/H.264 macroblock alignment); the last strip absorbs the remainder.
struct TileLayout: Equatable {
    struct Strip: Equatable { let y: Int; let height: Int }
    let width: Int
    let height: Int
    let strips: [Strip]

    init(width: Int, height: Int, count: Int) {
        self.width = width
        self.height = height
        let n = max(1, count)
        let base = max(16, ((height + n - 1) / n + 15) & ~15)
        var strips: [Strip] = []
        var y = 0
        while y < height, strips.count < n {
            let h = strips.count == n - 1 ? height - y : min(base, height - y)
            strips.append(Strip(y: y, height: h))
            y += h
        }
        self.strips = strips
    }

    /// Strips intersected by any dirty rectangle (frame pixel coordinates).
    func strips(touching rects: [CGRect]) -> Set<Int> {
        var touched = Set<Int>()
        for rect in rects where !rect.isEmpty {
            let top = max(0, Int(rect.minY.rounded(.down)))
            let bottom = min(height, Int(rect.maxY.rounded(.up)))
            guard bottom > top else { continue }
            for (i, s) in strips.enumerated() where top < s.y + s.height && bottom > s.y { touched.insert(i) }
        }
        return touched
    }

    /// Wire form for the tileLayout extension message.
    var extensionObject: [String: Any] {
        ["version": 1, "kind": "tileLayout", "width": width, "height": height,
         "strips": strips.map { ["y": $0.y, "h": $0.height] }]
    }
}

/// Keeps each strip's encoder queue short. VideoToolbox accepts frames however
/// far behind it is: going from a still screen to full-screen motion built up
/// 90-170 ms of old frames per strip for 1-3 s, then the backlog drained in a
/// burst (2026-11-01). A frame goes whole or not at all: encoding only its free
/// strips put two captured frames on screen at once, which reads as tearing.
/// Strips held back stay due and encode from the newest frame.
struct TileBacklog {
    let limit: Int
    private var inFlight: [Int]
    private var carried = Set<Int>()

    init(strips: Int, limit: Int) {
        self.limit = limit
        inFlight = Array(repeating: 0, count: strips)
    }

    /// `wanted` plus the strips carried over, marked in flight, if all of them have room.
    mutating func admit(_ wanted: Set<Int>) -> Set<Int> {
        let due = wanted.union(carried).filter { inFlight.indices.contains($0) }
        guard due.allSatisfy({ inFlight[$0] < limit }) else {
            carried = due
            return []
        }
        due.forEach { inFlight[$0] += 1 }
        carried = []
        return due
    }

    mutating func finished(_ strip: Int) {
        guard inFlight.indices.contains(strip) else { return }
        inFlight[strip] = max(0, inFlight[strip] - 1)
    }
}

/// Trades picture for encode speed, one step a second at most.
///
/// Full-screen motion at q=0.9 with 4 strips took 30-35 ms per strip on M1 Pro,
/// against ~5 ms for partial motion: on the iPad that added ~40 ms of latency,
/// and strips finishing 50 ms apart were drawn apart, which tears (2026-11-08).
/// With 2 strips next to Sidecar a strip takes 14-20 ms at q=0.5 and at q=0.9
/// alike (2026-12-24), so speed comes first at `slowMs` and quality only drops
/// once strips fall well behind (`overloadedMs`).
struct TileSpeedPolicy: Equatable {
    static let slowMs = 16.0
    static let fastMs = 8.0
    static let overloadedMs = 25.0
    static let recoveredMs = 20.0
    static let minQuality: Float = 0.5
    static let qualityStep: Float = 0.1
    static let calmSecondsToRestore = 5

    private let topQuality: Float
    private(set) var quality: Float
    private(set) var prioritizingSpeed = false
    private var calmSeconds = 0

    init(quality: Float) {
        topQuality = quality
        self.quality = quality
    }

    /// One second's median strip time. Returns whether a setting changed.
    mutating func update(p50: Double) -> Bool {
        let reduced = quality < topQuality - 0.001
        if p50 > Self.slowMs, !prioritizingSpeed {
            calmSeconds = 0
            prioritizingSpeed = true
            return true
        }
        if p50 > Self.overloadedMs {
            calmSeconds = 0
            guard quality > Self.minQuality + 0.001 else { return false }
            quality = max(Self.minQuality, quality - Self.qualityStep)
            return true
        }
        guard p50 < (reduced ? Self.recoveredMs : Self.fastMs), reduced || prioritizingSpeed else {
            calmSeconds = 0
            return false
        }
        calmSeconds += 1
        guard calmSeconds >= Self.calmSecondsToRestore else { return false }
        calmSeconds = 0
        if reduced { quality = min(topQuality, quality + Self.qualityStep) } else { prioritizingSpeed = false }
        return true
    }
}

/// The strips encoded from one captured frame. A receiver that opts in shows
/// them together, so a moving image never spans two frames at a strip seam.
struct TileFrameGroup: Equatable {
    /// Grows across encoders: strips sent before a re-layout can still arrive after it.
    private static let lastID = OSAllocatedUnfairLock(initialState: UInt32(0))
    let id: UInt32
    let strips: UInt8

    init(id: UInt32, strips: UInt8) { self.id = id; self.strips = strips }

    static func next(strips: Set<Int>) -> TileFrameGroup {
        TileFrameGroup(id: lastID.withLock { $0 &+= 1; return $0 },
                       strips: strips.reduce(0) { $0 | UInt8(1) << UInt8($1) })
    }

    /// Precedes the access unit for a receiver that sent "tileSync".
    var wirePrefix: Data {
        var data = Data(capacity: 5)
        withUnsafeBytes(of: id.bigEndian) { data.append(contentsOf: $0) }
        data.append(strips)
        return data
    }
}

/// Dirty-region tile encoding (Sidecar-style): one hardware session per
/// horizontal strip, so each strip has its own reference chain; a frame only
/// re-encodes the strips ScreenCaptureKit marked dirty, plus a slow
/// round-robin refresh. A static desktop therefore sends nothing, and a lost
/// packet costs one strip's IDR instead of a whole-frame one.
///
/// With `onTile == nil` it only measures (tile plan M0):
///   defaults write com.sidescreen.app SideScreen_experimentTileShadow -bool YES
final class TileEncoder {
    static var shadowExperimentEnabled: Bool { UserDefaults.standard.bool(forKey: "SideScreen_experimentTileShadow") }
    /// Most strips a receiver has to accept; both sides announce this number.
    static let maxStripCount = 4
    /// Strips actually encoded. All strips share one hardware encoder, and the
    /// number of sessions costs it more than the pixels do. On an M1 Pro with
    /// 2800x1752 motion next to a Sidecar-sized 60 fps encode, 4 strips queued
    /// up to 47 ms per frame and dropped frames; 2 took 10 ms and dropped none,
    /// about the same as a single full frame (2026-12-24).
    static let stripCount = 2
    static let refreshIntervalNs: UInt64 = 2_000_000_000
    /// Strip IDRs are several times a P-frame. On Wi-Fi a burst of them after
    /// loss overflowed the link and caused more loss (2026-10-30: 4–9 requests
    /// a second), so after the start at most one strip IDR goes out per frame
    /// and a strip gets a new one no sooner than this after its last.
    static let keyframeSpacingNs: UInt64 = 250_000_000
    /// VideoToolbox stops honouring the rate targets at Quality ≥ 0.95, which
    /// let a full-screen video send 89–340 Mbps against a 40–100 Mbps setting.
    static let maxQuality: Float = 0.9
    let layout: TileLayout
    let bitDepth: Int
    /// As requested at creation; sessions cannot change them later.
    let frameRate: Int
    let bitrateMbps: Int
    let requestedQuality: Float
    /// Strip/session pixel format: 8-bit 420v, or 10-bit x420 for Main10 streams.
    private let inputFormat: OSType
    private let tenBitConverter: TenBitConverter?
    /// Annex-B access unit for strip `tile`; called on VideoToolbox's callback thread.
    var onTile: ((_ tile: Int, _ data: Data, _ timestampNs: UInt64, _ isKeyframe: Bool, _ group: TileFrameGroup) -> Void)?
    private let label: String
    private var sessions: [VTCompressionSession] = []
    /// Under `workLock`.
    private var speed: TileSpeedPolicy
    /// What the sessions' refcon points at; outlives this encoder (see VTSessionRetirement).
    /// Owner is set once `self` exists, before the first session is made.
    private let callbackBox = EncoderCallbackBox<TileEncoder>()
    /// Serialises submit/replay (capture queue vs keyframe requests).
    private let workLock = NSLock()
    private var lastEncodedNs: [UInt64]
    private var lastKeyframeNs: [UInt64]
    /// Last frame as encoded (shadow lift applied) and as captured, so a
    /// slider change can re-encode a still screen.
    private var lastFrame: CVPixelBuffer?
    private var lastCaptured: CVPixelBuffer?
    /// Created on first use: a display with Shadow Lift off never sets up Metal for it.
    private lazy var shadowLift = ShadowLift()
    private var appliedShadowAmount = 0.0
    private let shadowAmountLock = OSAllocatedUnfairLock(initialState: Optional<Double>.none)
    /// Per-display Shadow Lift (0...1), as on VideoEncoder; nil follows the global control.
    var shadowLiftAmount: Double? {
        get { shadowAmountLock.withLock { $0 } }
        set { shadowAmountLock.withLock { $0 = newValue.map { min(1, max(0, $0)) } } }
    }
    private let forceLock = NSLock()
    private var forceKeyframe: Set<Int>
    private let statsLock = NSLock()
    private var stats = Stats()
    private var loggedGeometry = false
    private var loggedRejectedFrame = false
    private let backlogLock = NSLock()
    private var backlog: TileBacklog

    private struct Stats {
        var windowStartNs: UInt64 = 0
        var frames = 0
        var framesWithoutDirty = 0
        var framesWithEmptyRects = 0
        var dirtyStrips = 0
        var refreshStrips = 0
        var latenciesMs: [Double] = []
        var bytes = 0
        var keyframes = 0
        var failures = 0
        var skipped = 0
        var heldBack = 0
        var requested = 0
    }

    /// Per-frame context passed through VT's sourceFrameRefcon.
    fileprivate final class Pending {
        let tile: Int
        let captureNs: UInt64
        let submittedNs: UInt64
        let group: TileFrameGroup
        init(tile: Int, captureNs: UInt64, submittedNs: UInt64, group: TileFrameGroup) {
            self.tile = tile; self.captureNs = captureNs; self.submittedNs = submittedNs; self.group = group
        }
    }

    init?(width: Int, height: Int, frameRate: Int, quality: Float, bitrateMbps: Int, bitDepth: Int = 8,
          stripCount: Int = TileEncoder.stripCount, label: String) {
        layout = TileLayout(width: width, height: height, count: stripCount)
        self.label = label
        self.frameRate = frameRate
        self.bitrateMbps = bitrateMbps
        requestedQuality = quality
        self.bitDepth = bitDepth == 10 ? 10 : 8
        inputFormat = self.bitDepth == 10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : StreamColorPolicy.pixelFormat
        // 10-bit capture arrives as ARGB2101010 and needs the same Metal
        // conversion the full-frame encoder uses.
        tenBitConverter = self.bitDepth == 10 ? TenBitConverter() : nil
        if self.bitDepth == 10 && tenBitConverter == nil { return nil }
        lastEncodedNs = Array(repeating: 0, count: layout.strips.count)
        lastKeyframeNs = Array(repeating: 0, count: layout.strips.count)
        forceKeyframe = Set(layout.strips.indices)
        backlog = TileBacklog(strips: layout.strips.count, limit: 3)
        // Each strip gets an equal share with a hard cap, so the stream as a
        // whole stays within the user's bitrate even when every strip is dirty.
        let stripBitrate = max(2, bitrateMbps / layout.strips.count)
        let quality = min(quality, Self.maxQuality)
        speed = TileSpeedPolicy(quality: quality)
        callbackBox.owner = self
        for strip in layout.strips {
            guard let session = Self.makeSession(width: width, height: strip.height, frameRate: frameRate,
                                                 quality: quality, bitrateMbps: stripBitrate,
                                                 pixelFormat: inputFormat, owner: self) else {
                VTSessionRetirement.retire(sessions, keepAlive: callbackBox)
                sessions = []
                return nil
            }
            sessions.append(session)
        }
        debugLog("Tiles[\(label)]: \(layout.strips.count) strips \(layout.strips.map { "\($0.height)" }.joined(separator: "/")) of \(width)x\(height), \(self.bitDepth)-bit, q=\(quality), \(stripBitrate)Mbps/strip")
    }

    deinit {
        onTile = nil
        // Sessions and the callback box stay alive past this object: a frame
        // VideoToolbox emits late must not land in freed memory.
        VTSessionRetirement.retire(sessions, keepAlive: callbackBox)
    }

    private static func makeSession(width: Int, height: Int, frameRate: Int, quality: Float,
                                    bitrateMbps: Int, pixelFormat: OSType, owner: TileEncoder) -> VTCompressionSession? {
        var session: VTCompressionSession?
        // Not kVTVideoEncoderSpecification_EnableLowLatencyRateControl: each
        // strip encoded faster, but submission blocked and a real USB session
        // fell from about 56 to 14-30 fps at 2800x1750 10-bit (2026-11-01).
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: pixelFormat,
                                    kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                    kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            compressedDataAllocator: nil, outputCallback: tileEncoderOutputCallback,
            refcon: owner.callbackBox.refcon, compressionSessionOut: &session)
        guard status == noErr, let session else {
            debugLog("Tiles: session create failed \(status)")
            return nil
        }
        // Same configuration as the full-frame encoder, except RealTime.
        StreamColorPolicy.configureEncoder(session)
        // With RealTime on and a Sidecar stream next to it, strips took
        // 15-20 ms (p95 34-37), even for a blank picture. Off,
        // they stayed at 14-15 ms (p95 24-26) in each of four 12-14 s runs, and
        // fewer frames finished within one display refresh of the previous one
        // (M1 Pro, 2026-12-24). The reason inside VideoToolbox is not known.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanFalse)
        let tenBit = pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: frameRate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (bitrateMbps * 1_000_000) as CFNumber)
        // Hard cap over one second; only takes effect before PrepareToEncodeFrames.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits,
                             value: [bitrateMbps * 1_000_000 / 8, 1] as CFArray)
        // No periodic IDR (Sidecar: MaxKeyFrameInterval 2147483647, duration
        // 0). With four strips (the count then) a 4 s GOP put a strip IDR on screen about once
        // a second per display — a visible hitch every ~0.4 s across two
        // tablets. Strips get IDRs only on request (start, loss, decoder
        // reset); the round-robin refresh keeps static strips current.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: Int(Int32.max) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 0.0 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        // Emit each strip as soon as it is encoded, like the full-frame
        // encoder. Unset, full-screen motion sat 25-30 ms in the encoder even
        // at q=0.5 (2026-11-08), as if it held frames back for rate control.
        if VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber) != noErr {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: quality as CFNumber)
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            return nil
        }
        return session
    }

    /// Next encode of `tile` (or all strips) is an IDR. Thread-safe.
    func requestKeyframe(tile: Int? = nil) {
        forceLock.lock()
        if let tile, layout.strips.indices.contains(tile) { forceKeyframe.insert(tile) }
        else if tile == nil { forceKeyframe = Set(layout.strips.indices) }
        forceLock.unlock()
        statsLock.lock(); stats.requested += 1; statsLock.unlock()
    }

    /// Still screen (no new captures): re-encode the stalest strip from the
    /// last frame once it has not been sent for `refreshIntervalNs`, one
    /// strip per call. P-frames only; a broken chain recovers by request.
    func refreshIdle(nowNs: UInt64) {
        workLock.lock(); defer { workLock.unlock() }
        if let lastCaptured, shadowAmount != appliedShadowAmount {
            submitLocked(lastCaptured, dirtyRects: nil, captureNs: nowNs) // slider moved on a still screen
            return
        }
        guard let lastFrame else { return }
        // Strips held back by the backlog, if the screen went still meanwhile.
        encodeAdmitted(strips: admit([]), of: lastFrame, captureNs: nowNs, keyframes: [], group: nil)
        // Deferred IDRs (spacing) are served here when no captures arrive.
        let (keyframes, deferred) = scheduleKeyframes(nowNs: nowNs)
        if !keyframes.isEmpty {
            encode(strips: keyframes, of: lastFrame, captureNs: nowNs, keyframes: keyframes)
            return
        }
        guard deferred.isEmpty,
              let (index, last) = lastEncodedNs.enumerated().min(by: { $0.element < $1.element }).map({ ($0.offset, $0.element) }),
              nowNs > last, nowNs - last >= Self.refreshIntervalNs else { return }
        statsLock.lock(); stats.refreshStrips += 1; statsLock.unlock()
        encode(strips: [index], of: lastFrame, captureNs: nowNs, keyframes: [])
    }

    /// Re-encodes strips that have a pending IDR request from
    /// the last frame, for a static screen that produces no new captures.
    func replayPendingKeyframes(timestampNs: UInt64) {
        workLock.lock(); defer { workLock.unlock() }
        guard let lastFrame else { return }
        let keyframes = scheduleKeyframes(nowNs: timestampNs).serve
        guard !keyframes.isEmpty else { return }
        encode(strips: keyframes, of: lastFrame, captureNs: timestampNs, keyframes: keyframes)
    }

    /// Pending IDR strips split into those to encode now and the rest, which
    /// wait: they are not sent as P-frames either, since the receiver drops
    /// those until the strip's IDR arrives. Strips that never had an IDR
    /// (stream start) all go at once; recovery IDRs go one per frame, spaced
    /// per strip. Under `workLock`.
    private func scheduleKeyframes(nowNs: UInt64) -> (serve: Set<Int>, deferred: Set<Int>) {
        forceLock.lock(); var pending = forceKeyframe; forceLock.unlock()
        var serve = pending.filter { lastKeyframeNs[$0] == 0 }
        if serve.isEmpty, let next = pending.sorted().first(where: { nowNs >= lastKeyframeNs[$0] &+ Self.keyframeSpacingNs }) {
            serve.insert(next)
        }
        pending.subtract(serve)
        return (serve, pending)
    }

    /// A complete SCStream frame (normally on the capture queue).
    func submit(_ captured: CVPixelBuffer, dirtyRects: [CGRect]?, captureNs: UInt64) {
        guard CVPixelBufferGetWidth(captured) == layout.width, CVPixelBufferGetHeight(captured) == layout.height,
              let frame = bitDepth == 10 ? tenBitConverter?.convert(captured) : captured,
              CVPixelBufferGetPixelFormatType(frame) == inputFormat else {
            workLock.lock(); defer { workLock.unlock() }
            if !loggedRejectedFrame {
                loggedRejectedFrame = true
                debugLog("Tiles[\(label)]: rejecting \(CVPixelBufferGetWidth(captured))x\(CVPixelBufferGetHeight(captured)) "
                    + "format \(CVPixelBufferGetPixelFormatType(captured)) for \(layout.width)x\(layout.height) \(bitDepth)-bit strips")
            }
            return
        }
        workLock.lock(); defer { workLock.unlock() }
        submitLocked(frame, dirtyRects: dirtyRects, captureNs: captureNs)
    }

    private var shadowAmount: Double { shadowLiftAmount ?? ShadowLiftControl.amount }

    /// `frame` is in `inputFormat`. Under `workLock` (ShadowLift is not thread-safe).
    private func submitLocked(_ frame: CVPixelBuffer, dirtyRects: [CGRect]?, captureNs: UInt64) {
        // Same preprocessing as VideoEncoder, on the whole frame before it is
        // cut into strips. Without it the slider did nothing in tile mode.
        let amount = shadowAmount
        lastCaptured = frame
        let frame = amount > 0 ? shadowLift.process(frame, amount: amount) : frame
        lastFrame = frame
        let amountChanged = amount != appliedShadowAmount
        appliedShadowAmount = amount
        let now = DispatchTime.now().uptimeNanoseconds
        if !loggedGeometry, let dirtyRects {
            loggedGeometry = true
            debugLog("Tiles[\(label)]: first dirtyRects \(dirtyRects.prefix(4)) for \(layout.width)x\(layout.height) frame")
        }
        // nil = no metadata, [] = nothing reported (e.g. cursor only): both
        // are counted and treated as "everything may have changed".
        var dirty = dirtyRects.map { $0.isEmpty ? Set(layout.strips.indices) : layout.strips(touching: $0) }
            ?? Set(layout.strips.indices)
        if amountChanged { dirty = Set(layout.strips.indices) }
        let (keyframes, deferred) = scheduleKeyframes(nowNs: now)
        dirty.formUnion(keyframes)
        dirty.subtract(deferred)
        var refresh = Set<Int>()
        for i in layout.strips.indices
        where !dirty.contains(i) && !deferred.contains(i) && now - lastEncodedNs[i] >= Self.refreshIntervalNs {
            refresh.insert(i)
            break // one refresh strip per frame keeps the round-robin cheap
        }
        let wanted = dirty.count + refresh.count
        let admitted = admit(dirty.union(refresh))
        // Carried strips join as plain updates; they were dirty in an earlier frame.
        refresh.formIntersection(admitted)
        dirty = admitted.subtracting(refresh)
        statsLock.lock()
        stats.heldBack += admitted.isEmpty ? wanted : 0
        stats.frames += 1
        if dirtyRects?.isEmpty != false { stats.framesWithEmptyRects += 1 }
        if dirty.isEmpty { stats.framesWithoutDirty += 1 }
        stats.dirtyStrips += dirty.count
        stats.refreshStrips += refresh.count
        statsLock.unlock()
        let group = TileFrameGroup.next(strips: dirty.union(refresh))
        encodeAdmitted(strips: dirty, of: frame, captureNs: captureNs, keyframes: keyframes, group: group)
        encodeAdmitted(strips: refresh, of: frame, captureNs: captureNs, keyframes: [], group: group)
        logIfDue(now)
    }

    private func admit(_ strips: Set<Int>) -> Set<Int> {
        backlogLock.lock(); defer { backlogLock.unlock() }
        return backlog.admit(strips)
    }

    private func finished(_ strip: Int) {
        backlogLock.lock(); defer { backlogLock.unlock() }
        backlog.finished(strip)
    }

    private func encode(strips: Set<Int>, of frame: CVPixelBuffer, captureNs: UInt64, keyframes: Set<Int>) {
        encodeAdmitted(strips: admit(strips), of: frame, captureNs: captureNs, keyframes: keyframes,
                       group: nil)
    }

    private func encodeAdmitted(strips: Set<Int>, of frame: CVPixelBuffer, captureNs: UInt64, keyframes: Set<Int>,
                                group: TileFrameGroup?) {
        guard !strips.isEmpty else { return }
        let group = group ?? TileFrameGroup.next(strips: strips)
        for i in strips.sorted() {
            guard let strip = copyStrip(i, from: frame) else {
                finished(i)
                continue
            }
            lastEncodedNs[i] = DispatchTime.now().uptimeNanoseconds
            let force = keyframes.contains(i)
            if force {
                forceLock.lock(); forceKeyframe.remove(i); forceLock.unlock()
                lastKeyframeNs[i] = lastEncodedNs[i]
            }
            let pending = Unmanaged.passRetained(Pending(tile: i, captureNs: captureNs,
                                                         submittedNs: DispatchTime.now().uptimeNanoseconds, group: group))
            let pts = CMTime(value: CMTimeValue(captureNs / 1000), timescale: 1_000_000)
            let status = VTCompressionSessionEncodeFrame(
                sessions[i], imageBuffer: strip, presentationTimeStamp: pts, duration: .invalid,
                frameProperties: force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                sourceFrameRefcon: pending.toOpaque(), infoFlagsOut: nil)
            if status != noErr {
                pending.release()
                finished(i)
                if force { requestKeyframe(tile: i) }
                statsLock.lock(); stats.failures += 1; statsLock.unlock()
            }
        }
    }

    /// CPU row copy of one strip into a buffer from that strip's session pool.
    private func copyStrip(_ index: Int, from frame: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool = VTCompressionSessionGetPixelBufferPool(sessions[index]) else { return nil }
        var target: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == kCVReturnSuccess, let target else { return nil }
        let strip = layout.strips[index]
        guard CVPixelBufferLockBaseAddress(frame, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        CVPixelBufferLockBaseAddress(target, [])
        defer { CVPixelBufferUnlockBaseAddress(target, []) }
        for plane in 0..<2 {
            guard let src = CVPixelBufferGetBaseAddressOfPlane(frame, plane),
                  let dst = CVPixelBufferGetBaseAddressOfPlane(target, plane) else { return nil }
            let srcStride = CVPixelBufferGetBytesPerRowOfPlane(frame, plane)
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(target, plane)
            let firstRow = plane == 0 ? strip.y : strip.y / 2 // 4:2:0 chroma has half the rows
            let rows = CVPixelBufferGetHeightOfPlane(target, plane)
            let bytes = min(srcStride, dstStride)
            for row in 0..<rows { memcpy(dst + row * dstStride, src + (firstRow + row) * srcStride, bytes) }
        }
        if let attachments = CVBufferCopyAttachments(frame, .shouldPropagate) {
            CVBufferSetAttachments(target, attachments, .shouldPropagate)
        }
        return target
    }

    fileprivate func recordOutput(_ pending: Pending, sample: CMSampleBuffer?, status: OSStatus) {
        finished(pending.tile)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - pending.submittedNs) / 1_000_000
        // Rate control skipped this frame: later ones reference what it did
        // encode, so nothing is broken and no IDR is needed.
        if status == noErr, sample == nil {
            statsLock.lock(); stats.skipped += 1; statsLock.unlock()
            return
        }
        guard status == noErr, let sample, let data = Self.annexB(sample) else {
            requestKeyframe(tile: pending.tile) // the strip's chain may now be broken
            statsLock.lock(); stats.failures += 1; statsLock.unlock()
            return
        }
        statsLock.lock()
        stats.latenciesMs.append(ms); stats.bytes += data.data.count
        if data.isKeyframe { stats.keyframes += 1 }
        statsLock.unlock()
        onTile?(pending.tile, data.data, pending.captureNs, data.isKeyframe, pending.group)
    }

    /// Length-prefixed HEVC sample → Annex-B, with VPS/SPS/PPS before IDRs
    /// (same wire form as VideoEncoder's full frames).
    static func annexB(_ sample: CMSampleBuffer) -> (data: Data, isKeyframe: Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: length)
        let copied = avcc.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard copied == kCMBlockBufferNoErr else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data(capacity: length + (isKeyframe ? 256 : 32))
        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let pointer { out.append(contentsOf: startCode); out.append(pointer, count: size) }
            }
        }
        var offset = 0
        while offset + 4 <= avcc.count {
            let n = Int(avcc[offset]) << 24 | Int(avcc[offset + 1]) << 16 | Int(avcc[offset + 2]) << 8 | Int(avcc[offset + 3])
            offset += 4
            guard n > 0, offset + n <= avcc.count else { return nil }
            out.append(contentsOf: startCode)
            out.append(avcc[offset..<offset + n])
            offset += n
        }
        return (out, isKeyframe)
    }

    private func logIfDue(_ now: UInt64) {
        statsLock.lock()
        if stats.windowStartNs == 0 { stats.windowStartNs = now }
        let elapsed = now - stats.windowStartNs
        guard elapsed >= 1_000_000_000 else { statsLock.unlock(); return }
        let s = stats
        stats = Stats(windowStartNs: now)
        statsLock.unlock()

        let sorted = s.latenciesMs.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        let seconds = Double(elapsed) / 1e9
        let avgDirty = s.frames > 0 ? Double(s.dirtyStrips) / Double(s.frames) : 0
        debugLog("Tiles[\(label)]\(onTile == nil ? " (shadow)" : ""): frames=\(s.frames) noDirty=\(s.framesWithoutDirty) emptyRects=\(s.framesWithEmptyRects) "
            + "dirtyStrips/frame=\(String(format: "%.2f", avgDirty)) refresh=\(s.refreshStrips) "
            + "stripEncodeMs p50=\(String(format: "%.1f", pct(0.5))) p95=\(String(format: "%.1f", pct(0.95))) max=\(String(format: "%.1f", sorted.last ?? 0)) "
            + "n=\(sorted.count) Mbps=\(String(format: "%.2f", Double(s.bytes) * 8 / seconds / 1e6)) idr=\(s.keyframes) idrRequested=\(s.requested) failures=\(s.failures) skipped=\(s.skipped) heldBack=\(s.heldBack)"
            + " q=\(String(format: "%.1f", speed.quality))\(speed.prioritizingSpeed ? " fast" : "")")
        adaptSpeed(p50: pct(0.5), samples: sorted.count)
    }

    /// Once a second, under `workLock` (between encode submissions).
    private func adaptSpeed(p50: Double, samples: Int) {
        guard samples >= 10 else { return }
        let before = speed
        guard speed.update(p50: p50) else { return }
        if speed.prioritizingSpeed != before.prioritizingSpeed {
            setOnAllSessions(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                             speed.prioritizingSpeed ? kCFBooleanTrue : kCFBooleanFalse)
        }
        if speed.quality != before.quality {
            setOnAllSessions(kVTCompressionPropertyKey_Quality, speed.quality as CFNumber)
        }
        debugLog("Tiles[\(label)]: strips p50 \(String(format: "%.1f", p50)) ms — "
            + "q=\(String(format: "%.1f", speed.quality))\(speed.prioritizingSpeed ? " speed first" : "")")
    }

    private func setOnAllSessions(_ key: CFString, _ value: CFTypeRef) {
        for session in sessions {
            let status = VTSessionSetProperty(session, key: key, value: value)
            if status != noErr { debugLog("Tiles[\(label)]: \(key) rejected live (\(status))") }
        }
    }
}

private let tileEncoderOutputCallback: VTCompressionOutputCallback = { refcon, frameRefcon, status, _, sampleBuffer in
    guard let refcon, let frameRefcon else { return }
    let pending = Unmanaged<TileEncoder.Pending>.fromOpaque(frameRefcon).takeRetainedValue()
    // nil while or after the encoder is torn down: the frame is simply dropped.
    guard let encoder = EncoderCallbackBox<TileEncoder>.from(refcon).owner else { return }
    encoder.recordOutput(pending, sample: sampleBuffer, status: status)
}
