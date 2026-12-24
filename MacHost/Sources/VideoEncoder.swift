import Foundation
import VideoToolbox
import CoreMedia
import os

class VideoEncoder {
    func recordCaptureQueueWait(_ ns: UInt64) { timing.record("captureQueueWaitNs", value: ns) }
    private let diagnosticLabel: String
    fileprivate let timing: PipelineTiming
    fileprivate let framePairDiagnostic = FramePairDiagnostic()
    private let shadowLift = ShadowLift()
    private let processedFrameCache = ProcessedFrameCache()
    private let shadowAmountLock = OSAllocatedUnfairLock(initialState: Optional<Double>.none)
    var shadowLiftAmount: Double? {
        get { shadowAmountLock.withLock { $0 } }
        set { shadowAmountLock.withLock { $0 = newValue.map { min(1, max(0, $0)) } } }
    }
    private let tenBitConverter = TenBitConverter()
    private(set) var bitDepth: Int = 8
    var isReady: Bool { compressionSession != nil }
    var onPipelineFailure: (() -> Void)?
    private struct EncoderState {
        var pendingForceKeyframe = false
    }

    private var compressionSession: VTCompressionSession?
    /// Lossless preset only: a second quality-1.0 session can re-send the last
    /// frame as a clean standalone IDR once the screen settles. The live main
    /// session is also quality 1.0 in firepower mode.
    private var refinementSession: VTCompressionSession?
    var onEncodedFrame: ((Data, UInt64, Bool) -> Void)?  // data, timestamp, isKeyframe
    private var width: Int
    private var height: Int
    let codec: StreamCodec
    private var bitrateMbps: Int = 20
    private var quality: String = "medium"
    private var gamingBoost: Bool = false
    private var frameRate: Int = 60
    private var lastRefinementSubmitNs: UInt64 = 0
    private static let refinementMinIntervalNs: UInt64 = 8_000_000_000
    private let stateLock = OSAllocatedUnfairLock(initialState: EncoderState())
    fileprivate var inFlightFrames: Int32 = 0
    private let maxInFlightFrames: Int32
    // A scheduling hint only. encode() rechecks under the session lock.
    var canAcceptKeepalive: Bool { OSAtomicAdd32(0, &inFlightFrames) == 0 }

    private func setLatencyProperty(_ session: VTCompressionSession, key: CFString, value: CFTypeRef) -> OSStatus {
        let status = VTSessionSetProperty(session, key: key, value: value)
        var actual: CFTypeRef?
        let readStatus = VTSessionCopyProperty(session, key: key, allocator: kCFAllocatorDefault, valueOut: &actual)
        debugLog("Latency[\(diagnosticLabel)]: \(key) set=\(status), read=\(readStatus), actual=\(String(describing: actual))")
        return status
    }

    /// Serializes ALL VTCompressionSession lifecycle operations against frame
    /// submission. updateSettings() runs on the main thread (UI observers) and
    /// used to invalidate + replace the session WHILE encode() was submitting
    /// a frame on the encode queue. VideoToolbox is not internally
    /// synchronized for that: the race double-freed the frame refcon and
    /// crashed with a malloc abort (observed in the field when dragging the
    /// bitrate slider mid-stream). The VT output callback never takes this
    /// lock, so CompleteFrames inside the critical section cannot deadlock.
    private let sessionLock = NSLock()
    /// What the sessions' refcon points at; outlives this encoder (see VTSessionRetirement).
    private let callbackBox = EncoderCallbackBox<VideoEncoder>()

    // Per-second encoder throughput/latency instrumentation. "out" fps is the
    // encoder's actual ceiling — if it sits below the target rate while
    // capture fps is at target, the encoder (resolution x quality) is the
    // bottleneck and no downstream tuning can help.
    private struct EncodeStats {
        var startNs: UInt64 = 0
        var frames: UInt64 = 0
        var latencySumNs: UInt64 = 0
    }
    private let encodeStatsLock = OSAllocatedUnfairLock(initialState: EncodeStats())

    fileprivate func recordEncodeOutput(latencyNs: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        let report: (Double, Double)? = encodeStatsLock.withLock { stats in
            if stats.startNs == 0 { stats.startNs = now }
            stats.frames += 1
            stats.latencySumNs += latencyNs
            let elapsed = now - stats.startNs
            guard elapsed >= 1_000_000_000, stats.frames > 0 else { return nil }
            let fps = Double(stats.frames) * 1_000_000_000 / Double(elapsed)
            let avgMs = Double(stats.latencySumNs) / Double(stats.frames) / 1_000_000
            stats = EncodeStats(startNs: now)
            return (fps, avgMs)
        }
        if let (fps, avgMs) = report {
            debugLog("Encoder[\(diagnosticLabel)]: out=\(String(format: "%.1f", fps))fps, avgPreprocessToCallback=\(String(format: "%.1f", avgMs))ms")
        }
    }

    init(width: Int, height: Int, codec: StreamCodec = .hevc, bitDepth: Int = 8, bitrateMbps: Int = 20, quality: String = "ultralow", gamingBoost: Bool = false, frameRate: Int = 60, diagnosticLabel: String = "unassigned") {
        self.diagnosticLabel = diagnosticLabel
        self.timing = PipelineTiming(label: diagnosticLabel + "/encoder")
        self.width = width
        self.height = height
        self.codec = codec
        self.bitDepth = codec == .hevc && bitDepth == 10 && tenBitConverter != nil ? 10 : 8
        self.bitrateMbps = bitrateMbps
        self.quality = gamingBoost ? "ultralow" : quality
        self.gamingBoost = gamingBoost
        self.frameRate = frameRate
        // The HW encoder's internal pipeline is 2-3 frames deep at 120fps, so
        // this gate must sit ABOVE that steady state: at 3 it rejected normal
        // submissions and halved throughput (measured as fps stuck far below
        // target). Freshness is handled upstream by the latest-wins frame
        // slot, not by starving the encoder.
        self.maxInFlightFrames = frameRate >= 120 ? 4 : (frameRate >= 90 ? 3 : 2)
        callbackBox.owner = self
        setupCompressionSession()
        if compressionSession == nil && self.bitDepth == 10 {
            debugLog("Main10 unavailable — falling back to 8-bit")
            self.bitDepth = 8
            setupCompressionSession()
        }
    }

    private func prepareInput(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        if bitDepth == 10 { return tenBitConverter?.convert(source) }
        return CVPixelBufferGetPixelFormatType(source) == StreamColorPolicy.pixelFormat ? source : nil
    }

    private func processedInput(_ source: CVPixelBuffer, revision: UUID?) -> CVPixelBuffer? {
        let amount = shadowLiftAmount ?? ShadowLiftControl.amount
        return processedFrameCache.process(source, revision: revision, amount: amount) { source in
            guard let prepared = prepareInput(source) else { return nil }
            return shadowLift.process(prepared, amount: amount)
        }
    }

    func clearProcessedFrame() {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        processedFrameCache.clear()
    }

    /// Explicit automatic mode only. Changes bitrate without draining the
    /// encoder or resetting frame pacing, quality, resolution or reference chain.
    @discardableResult func updateAutomaticBitrate(_ mbps: Int) -> Bool {
        sessionLock.lock(); defer { sessionLock.unlock() }
        guard let session = compressionSession else { return false }
        return VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                    value: (max(5, mbps) * 1_000_000) as CFNumber) == noErr
    }

    func updateSettings(bitrateMbps: Int, quality: String, gamingBoost: Bool) {
        sessionLock.lock()
        defer { sessionLock.unlock() }

        let newQuality = gamingBoost ? "ultralow" : quality
        if self.quality == newQuality, self.gamingBoost == gamingBoost,
           let session = compressionSession {
            let rate = max(bitrateMbps, 5) * 1_000_000
            if VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                                    value: rate as CFNumber) == noErr {
                self.bitrateMbps = bitrateMbps
                debugLog("Encoder[\(diagnosticLabel)] bitrate updated in place: \(rate)bps")
                return
            }
            debugLog("Encoder rejected live bitrate update; rebuilding session")
        }

        self.bitrateMbps = bitrateMbps
        self.quality = gamingBoost ? "ultralow" : quality
        self.gamingBoost = gamingBoost

        // Drain pending frames BEFORE invalidation. Only after CompleteFrames
        // returns have all output callbacks fired — resetting the in-flight
        // counter any earlier races the callbacks' decrements.
        // Retirement drains, invalidates and keeps the old sessions alive past
        // any frame VideoToolbox still emits for them.
        VTSessionRetirement.retire([compressionSession, refinementSession].compactMap { $0 })
        compressionSession = nil
        refinementSession = nil
        hasRefinementSession = false
        inFlightFrames = 0
        setupCompressionSession()
        if compressionSession == nil && bitDepth == 10 { onPipelineFailure?() }
    }

    private(set) var sessionGeneration = 0

    private func setupCompressionSession() {
        var session: VTCompressionSession?

        // Standard hardware session. The configured bitrate remains
        // authoritative and is never changed in response to idle, RTT, packet
        // loss, or decoder state. It is a VBR target/ceiling rather than a CBR
        // quota so VideoToolbox does not pad every frame and starve FPS.
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: bitDepth == 10
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : StreamColorPolicy.pixelFormat,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: encodingOutputCallback,
            refcon: callbackBox.refcon,
            compressionSessionOut: &session
        )

        guard status == noErr, let session = session else {
            debugLog("Failed to create compression session: \(status)")
            return
        }

        compressionSession = session
        StreamColorPolicy.configureEncoder(session)

        // Ultra-low latency config for real-time streaming
        _ = setLatencyProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        // H.264 Main profile: decodable by every AVC hardware decoder
        // (Baseline/Main/High all accept Main-constrained streams' feature
        // set we use). High adds 8x8 transform that some low-end vendor OMX
        // decoders reject — not worth the marginal gain for screen content.
        let profile: CFString = codec == .hevc
            ? (bitDepth == 10 ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
            : kVTProfileLevel_H264_Main_AutoLevel
        guard VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile) == noErr else {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
            return
        }

        // Tell rate control the actual cadence so it can budget complex frames
        // without reducing encoder throughput.
        let frameRateStatus = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_ExpectedFrameRate,
            value: frameRate as CFNumber
        )

        // Respect the caller's value (apart from the public 5 Mbps minimum),
        // but do not force the encoder to manufacture filler bytes. Strict CBR
        // made high configured rates consume the link even for simple frames;
        // send backpressure then dropped fresh frames and collapsed FPS.
        // Maximum quality still respects the visible user bitrate. A hidden
        // 1 Gbps floor overloads receivers and does not undo 4:2:0 sampling.
        let effectiveBitrate = max(bitrateMbps, 5)
        let bitrateBps = effectiveBitrate * 1_000_000
        let bitrateStatus = VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_AverageBitRate,
            value: bitrateBps as CFNumber
        )
        guard frameRateStatus == noErr, bitrateStatus == noErr else {
            debugLog(
                "Encoder rate configuration failed (fps=\(frameRateStatus), " +
                    "bitrate=\(bitrateStatus))"
            )
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
            return
        }

        // No DataRateLimits: its rolling byte window delays output frames and
        // creates the same low-FPS/backpressure failure in a different form.

        // Long-GOP IPP. Keyframes are 10-30x the size of P-frames; at the old
        // 0.5s GOP every IDR burst stalled a bandwidth-limited (WiFi) link,
        // tripping the server's 150ms stale-frame check → sync recovery →
        // ANOTHER forced keyframe → a self-sustaining keyframe storm that
        // crushed fps and latency. A 4s GOP frees that bandwidth for P-frame
        // quality; resync never waits for the GOP anyway — clients explicitly
        // request IDRs when the decoder actually loses synchronization.
        let keyframeInterval = max(1, frameRate * 4)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: keyframeInterval as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 4.0 as CFNumber)

        // Never let the encoder trade throughput for power: at 90/120fps the
        // efficiency governor can quietly stretch encode time past the frame
        // budget, which surfaces as capped fps and queue-induced latency.
        _ = setLatencyProperty(session, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)

        // Gaming boost = latency first: explicitly let VT shorten encode time
        // at some quality cost (complements the ultralow quality preset).
        if gamingBoost {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        }

        // Critical for low latency - NO frame reordering (no B-frames)
        _ = setLatencyProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        // Optional property: a rejected zero must not silently leave an unlimited
        // compression window. Try one frame if zero is unsupported; log readback.
        let delayStatus = setLatencyProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        if delayStatus != noErr {
            _ = setLatencyProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        }
        debugLog("Latency[\(diagnosticLabel)]: freshInFlightLimit=\(maxInFlightFrames), duplicateRequiresEmpty=true")

        // Quality based on preset
        let qualityValue = Self.compressionQuality(for: quality, gamingBoost: gamingBoost)
        // The user's quality setting is authoritative — no hidden clamp.
        // High settings at 90/120fps can push hardware encode time past the
        // frame budget; the per-second encoder log makes that visible.
        let qualityStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: qualityValue as CFNumber)
        if qualityStatus != noErr {
            debugLog("Encoder quality setting rejected: \(qualityStatus)")
        }

        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
            return
        }

        sessionGeneration += 1
        setupRefinementSessionIfNeeded()

        let mode = gamingBoost ? "🎮 GAMING BOOST" : quality.uppercased()
        debugLog("VideoToolbox encoder configured (\(bitDepth)-bit, \(codec == .hevc ? "H.265" : "H.264"), \(effectiveBitrate)Mbps VBR target, \(frameRate)fps, \(mode), q=\(qualityValue), refine=\(refinementSession != nil))")
    }

    static func compressionQuality(for preset: String, gamingBoost: Bool) -> Float {
        if gamingBoost { return 0.62 }
        return switch preset {
        case "ultralow": 0.58
        case "low": 0.65
        // A generous AverageBitRate alone does not preserve subtle dark
        // gradients when Quality still permits coarse quantization. These
        // presets improve detail without changing the user's bitrate target
        // or enabling the separate lossless refinement stream.
        case "medium": 0.9
        case "high": 0.95
        // Highest quality within 8-bit 4:2:0, not lossless RGB transport.
        case "lossless": 1.0
        default: 0.5
        }
    }

    /// Force the next encoded frame to be an IDR (sync) frame.
    /// Used when a fresh client connects so its decoder can start immediately
    /// instead of waiting up to one full GOP for the next scheduled keyframe.
    func requestKeyframe() {
        stateLock.withLock { $0.pendingForceKeyframe = true }
    }

    /// True when the lossless static-refinement session is active.
    /// Lock-free on purpose: read once per captured frame on the capture
    /// queue — taking sessionLock there would stall capture behind an
    /// in-progress encode (which holds the lock for milliseconds). Written
    /// only under sessionLock; a stale read is benign (encodeRefinement
    /// re-checks under the lock).
    private(set) var hasRefinementSession = false

    /// Called with sessionLock HELD (from setupCompressionSession).
    private func setupRefinementSessionIfNeeded() {
        // At 90/120Hz a separate quality-1.0 IDR is large enough to disrupt
        // motion. The live firepower encoder already stays at quality 1.0.
        guard quality == "lossless", !gamingBoost, frameRate <= 60 else { return }

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: bitDepth == 10
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : StreamColorPolicy.pixelFormat,
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            compressedDataAllocator: nil,
            outputCallback: encodingOutputCallback,
            refcon: callbackBox.refcon,
            compressionSessionOut: &session
        )
        guard status == noErr, let session = session else {
            debugLog("Refinement session creation failed: \(status) — lossless refresh disabled")
            return
        }

        StreamColorPolicy.configureEncoder(session)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        let profile: CFString = codec == .hevc
            ? (bitDepth == 10 ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel)
            : kVTProfileLevel_H264_Main_AutoLevel
        guard VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile) == noErr else {
            VTCompressionSessionInvalidate(session)
            return
        }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Every refinement frame is a standalone IDR at maximum quality. It
        // has no persistent bitrate state and cannot reduce the live session.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: 1.0 as CFNumber)
        guard VTCompressionSessionPrepareToEncodeFrames(session) == noErr else {
            VTCompressionSessionInvalidate(session)
            return
        }

        refinementSession = session
        hasRefinementSession = true
        lastRefinementSubmitNs = 0
    }

    /// Encode the (static) frame through the quality-1.0 refinement session
    /// as a forced IDR. Caller is responsible for also requesting a keyframe
    /// on the main session so the decoder's reference chain restarts cleanly
    /// when motion resumes.
    @discardableResult
    func encodeRefinement(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, contentRevision: UUID? = nil) -> Bool {
        guard !CaptureOnlyDiagnostic.enabled else { return false }
        let lockStart = DispatchTime.now().uptimeNanoseconds
        sessionLock.lock()
        timing.record("sessionLockWaitNs", value: DispatchTime.now().uptimeNanoseconds - lockStart)
        defer { sessionLock.unlock() }
        guard let session = refinementSession else { return false }

        let now = DispatchTime.now().uptimeNanoseconds
        guard lastRefinementSubmitNs == 0 ||
                now - lastRefinementSubmitNs >= Self.refinementMinIntervalNs else {
            return false
        }

        let inFlight = OSAtomicAdd32(0, &inFlightFrames)
        guard inFlight < maxInFlightFrames else { timing.record("refinementCapacitySkip"); return false }
        OSAtomicIncrement32(&inFlightFrames)
        timing.record("inFlight", value: UInt64(inFlight + 1))

        let captureNanos = now
        guard let pixelBuffer = processedInput(pixelBuffer, revision: contentRevision) else {
            timing.record("preprocessFailure")
            OSAtomicDecrement32(&inFlightFrames)
            onPipelineFailure?(); return false
        }
        timing.record("preprocessNs", value: DispatchTime.now().uptimeNanoseconds - captureNanos)
        let refconValue = UnsafeMutableRawPointer(bitPattern: UInt(captureNanos))
        let submitStart = DispatchTime.now().uptimeNanoseconds
        timing.submitted(token: captureNanos, now: submitStart)
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: CMTime(value: 1, timescale: CMTimeScale(frameRate)),
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            sourceFrameRefcon: refconValue,
            infoFlagsOut: nil
        )
        timing.record("vtSubmitCallNs", value: DispatchTime.now().uptimeNanoseconds - submitStart)
        if status != noErr {
            timing.removeSubmission(token: captureNanos)
            timing.record("submitError")
            OSAtomicDecrement32(&inFlightFrames)
            return false
        } else {
            lastRefinementSubmitNs = now
            debugLog("Lossless refinement IDR submitted")
            return true
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, contentRevision: UUID? = nil, isKeepalive: Bool = false) {
        guard !CaptureOnlyDiagnostic.enabled else { return }
        // Mutual exclusion with updateSettings()/deinit: the session must not
        // be invalidated while a frame submission is in progress.
        let lockStart = DispatchTime.now().uptimeNanoseconds
        sessionLock.lock()
        timing.record("sessionLockWaitNs", value: DispatchTime.now().uptimeNanoseconds - lockStart)
        defer { sessionLock.unlock() }

        guard let session = compressionSession else { return }

        // VideoToolbox can accept frames faster than it can emit them. Keep the
        // encoder near-live instead of letting old frames queue internally.
        let inFlight = OSAtomicAdd32(0, &inFlightFrames)
        // A duplicate must not consume the capacity needed by arriving motion.
        guard !isKeepalive || inFlight == 0 else { timing.record("keepaliveCapacitySkip"); return }
        guard inFlight < maxInFlightFrames else { timing.record("frameCapacitySkip"); return }
        OSAtomicIncrement32(&inFlightFrames)
        timing.record("inFlight", value: UInt64(inFlight + 1))

        let duration = CMTime(value: 1, timescale: CMTimeScale(frameRate))

        // Use system uptime clock — MUST match DispatchTime.now().uptimeNanoseconds.
        // The timestamp is packed into the refcon POINTER VALUE itself (VT
        // treats it as opaque and never dereferences it): zero allocation per
        // frame, nothing to free, and the double-free failure class that
        // crashed session rebuilds is structurally impossible.
        let captureNanos = DispatchTime.now().uptimeNanoseconds
        guard let pixelBuffer = processedInput(pixelBuffer, revision: contentRevision) else {
            timing.record("preprocessFailure")
            OSAtomicDecrement32(&inFlightFrames)
            onPipelineFailure?()
            return
        }
        timing.record("preprocessNs", value: DispatchTime.now().uptimeNanoseconds - captureNanos)
        let refconValue = UnsafeMutableRawPointer(bitPattern: UInt(captureNanos))

        let diagnosticFrame = framePairDiagnostic.captureInput(pixelBuffer, timestamp: captureNanos)
        let shouldForceKeyframe = stateLock.withLock { state -> Bool in
            guard state.pendingForceKeyframe else { return false }
            state.pendingForceKeyframe = false
            return true
        }
        let frameProperties: CFDictionary? = (shouldForceKeyframe || diagnosticFrame)
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil

        let submitStart = DispatchTime.now().uptimeNanoseconds
        timing.submitted(token: captureNanos, now: submitStart)
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: frameProperties,
            sourceFrameRefcon: refconValue,
            infoFlagsOut: nil
        )
        timing.record("vtSubmitCallNs", value: DispatchTime.now().uptimeNanoseconds - submitStart)
        if status != noErr {
            timing.removeSubmission(token: captureNanos)
            timing.record("submitError")
            OSAtomicDecrement32(&inFlightFrames)
            framePairDiagnostic.cancel(timestamp: captureNanos)
            if bitDepth == 10 { onPipelineFailure?() }
        }
    }

    deinit {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        VTSessionRetirement.retire([compressionSession, refinementSession].compactMap { $0 }, keepAlive: callbackBox)
        compressionSession = nil
        refinementSession = nil
    }
}

// Static start code to avoid repeated allocations
private let nalStartCode: [UInt8] = [0, 0, 0, 1]

private let encodingOutputCallback: VTCompressionOutputCallback = { (outputCallbackRefCon, sourceFrameRefCon, status, _, sampleBuffer) in
    // nil while or after the encoder is torn down: the frame is simply dropped.
    guard let refcon = outputCallbackRefCon,
          let encoder = EncoderCallbackBox<VideoEncoder>.from(refcon).owner else {
        return
    }

    // Timestamp is packed in the refcon pointer value (see encode()) — no
    // allocation, nothing to free.
    let timestamp: UInt64
    if let refcon = sourceFrameRefCon {
        timestamp = UInt64(UInt(bitPattern: refcon))
    } else {
        timestamp = DispatchTime.now().uptimeNanoseconds
    }
    OSAtomicDecrement32(&encoder.inFlightFrames)
    encoder.timing.completed(token: timestamp, now: DispatchTime.now().uptimeNanoseconds)
    if status != noErr || sampleBuffer == nil { encoder.timing.record("callbackFailure") }
    encoder.recordEncodeOutput(latencyNs: DispatchTime.now().uptimeNanoseconds &- timestamp)

    guard status == noErr,
          let sampleBuffer = sampleBuffer else {
        encoder.framePairDiagnostic.cancel(timestamp: timestamp)
        if status != noErr && encoder.bitDepth == 10 { encoder.onPipelineFailure?() }
        return
    }

    // Extract encoded data
    guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }

    var lengthAtOffset: Int = 0
    var totalLength: Int = 0
    var dataPointer: UnsafeMutablePointer<Int8>?

    let statusCode = CMBlockBufferGetDataPointer(
        dataBuffer,
        atOffset: 0,
        lengthAtOffsetOut: &lengthAtOffset,
        totalLengthOut: &totalLength,
        dataPointerOut: &dataPointer
    )

    guard statusCode == kCMBlockBufferNoErr,
          let dataPointer = dataPointer else {
        return
    }

    // Check if this is a keyframe
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
    let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

    // Pre-allocate estimated size to reduce reallocations
    let estimatedSize = totalLength + (isKeyframe ? 256 : 0) + 32
    var frameData = Data(capacity: estimatedSize)

    if isKeyframe {
        if let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) {
            // Prepend parameter sets: VPS/SPS/PPS for HEVC, SPS/PPS for H.264.
            var parameterSetCount: Int = 0
            let countStatus: OSStatus
            if encoder.codec == .hevc {
                countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDescription, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: nil)
            } else {
                countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &parameterSetCount, nalUnitHeaderLengthOut: nil)
            }
            if countStatus != noErr {
                debugLog("Parameter set count query failed: \(countStatus) — keyframe sent without SPS/PPS")
                parameterSetCount = 0
            }

            for i in 0..<parameterSetCount {
                var parameterSetPointer: UnsafePointer<UInt8>?
                var parameterSetSize: Int = 0
                if encoder.codec == .hevc {
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(formatDescription, parameterSetIndex: i, parameterSetPointerOut: &parameterSetPointer, parameterSetSizeOut: &parameterSetSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                } else {
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(formatDescription, parameterSetIndex: i, parameterSetPointerOut: &parameterSetPointer, parameterSetSizeOut: &parameterSetSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                }

                if let pointer = parameterSetPointer {
                    frameData.append(contentsOf: nalStartCode)
                    frameData.append(pointer, count: parameterSetSize)
                }
            }
        }
    }

    // Convert length-prefixed NAL units to Annex-B format (start codes)
    var offset = 0
    while offset < totalLength {
        // Read 4-byte length
        var nalLength: UInt32 = 0
        memcpy(&nalLength, dataPointer.advanced(by: offset), 4)
        nalLength = UInt32(bigEndian: nalLength)
        offset += 4

        // Add start code and NAL unit data
        frameData.append(contentsOf: nalStartCode)
        let nalPointer = UnsafeRawPointer(dataPointer.advanced(by: offset))
        frameData.append(nalPointer.assumingMemoryBound(to: UInt8.self), count: Int(nalLength))
        offset += Int(nalLength)
    }

    encoder.framePairDiagnostic.captureOutput(frameData, timestamp: timestamp, isKeyframe: isKeyframe)
    encoder.onEncodedFrame?(frameData, timestamp, isKeyframe)
}
