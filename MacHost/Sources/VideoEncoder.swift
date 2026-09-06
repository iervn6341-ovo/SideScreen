import Foundation
import VideoToolbox
import CoreMedia
import os

class VideoEncoder {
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

    /// Serializes ALL VTCompressionSession lifecycle operations against frame
    /// submission. updateSettings() runs on the main thread (UI observers) and
    /// used to invalidate + replace the session WHILE encode() was submitting
    /// a frame on the encode queue. VideoToolbox is not internally
    /// synchronized for that: the race double-freed the frame refcon and
    /// crashed with a malloc abort (observed in the field when dragging the
    /// bitrate slider mid-stream). The VT output callback never takes this
    /// lock, so CompleteFrames inside the critical section cannot deadlock.
    private let sessionLock = NSLock()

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
            debugLog("Encoder: out=\(String(format: "%.1f", fps))fps, avgEncode=\(String(format: "%.1f", avgMs))ms")
        }
    }

    init(width: Int, height: Int, codec: StreamCodec = .hevc, bitrateMbps: Int = 20, quality: String = "ultralow", gamingBoost: Bool = false, frameRate: Int = 60) {
        self.width = width
        self.height = height
        self.codec = codec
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
        setupCompressionSession()
    }

    func updateSettings(bitrateMbps: Int, quality: String, gamingBoost: Bool) {
        sessionLock.lock()
        defer { sessionLock.unlock() }

        self.bitrateMbps = bitrateMbps
        self.quality = gamingBoost ? "ultralow" : quality
        self.gamingBoost = gamingBoost

        // Drain pending frames BEFORE invalidation. Only after CompleteFrames
        // returns have all output callbacks fired — resetting the in-flight
        // counter any earlier races the callbacks' decrements.
        if let session = compressionSession {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        if let refine = refinementSession {
            VTCompressionSessionCompleteFrames(refine, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(refine)
            refinementSession = nil
            hasRefinementSession = false
        }
        inFlightFrames = 0
        setupCompressionSession()
    }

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
            encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: encodingOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )

        guard status == noErr, let session = session else {
            debugLog("Failed to create compression session: \(status)")
            return
        }

        compressionSession = session

        // Ultra-low latency config for real-time streaming
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        // H.264 Main profile: decodable by every AVC hardware decoder
        // (Baseline/Main/High all accept Main-constrained streams' feature
        // set we use). High adds 8x8 transform that some low-end vendor OMX
        // decoders reject — not worth the marginal gain for screen content.
        let profile: CFString = codec == .hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_Main_AutoLevel
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)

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
        // Lossless is the explicit firepower profile: a very high VBR ceiling
        // prevents AverageBitRate from quantizing away detail even when the
        // full Retina frame changes at once. VBR does not pad static frames.
        let maximumQuality = quality == "lossless" && !gamingBoost
        let effectiveBitrate = maximumQuality ? max(bitrateMbps, 1_000) : max(bitrateMbps, 5)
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
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaximizePowerEfficiency, value: kCFBooleanFalse)

        // Gaming boost = latency first: explicitly let VT shorten encode time
        // at some quality cost (complements the ultralow quality preset).
        if gamingBoost {
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        }

        // Critical for low latency - NO frame reordering (no B-frames)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        // ALWAYS zero frame delay for real-time streaming (not just gaming boost)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)

        // Quality based on preset
        var qualityValue: Float
        if gamingBoost {
            qualityValue = 0.62  // Low latency, but still readable for text/UI
        } else {
            qualityValue = switch quality {
            case "ultralow": 0.58  // Still fast but better text readability
            case "low": 0.65
            case "medium": 0.8   // Sharp text for productivity
            case "high": 0.9     // Very sharp, higher bitrate
            // Explicit firepower mode. This is maximum-quality HEVC/H.264
            // within the negotiated 8-bit 4:2:0 hardware profile; it is not a
            // mathematically lossless RGB transport.
            case "lossless": 1.0
            default: 0.5
            }
        }
        // The user's quality setting is authoritative — no hidden clamp.
        // High settings at 90/120fps can push hardware encode time past the
        // frame budget; the per-second encoder log makes that visible.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: qualityValue as CFNumber)

        VTCompressionSessionPrepareToEncodeFrames(session)

        setupRefinementSessionIfNeeded()

        let mode = gamingBoost ? "🎮 GAMING BOOST" : quality.uppercased()
        debugLog("VideoToolbox encoder configured (\(codec == .hevc ? "H.265" : "H.264"), \(effectiveBitrate)Mbps VBR target, \(frameRate)fps, \(mode), q=\(qualityValue), refine=\(refinementSession != nil))")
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
            encoderSpecification: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: encodingOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &session
        )
        guard status == noErr, let session = session else {
            debugLog("Refinement session creation failed: \(status) — lossless refresh disabled")
            return
        }

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        let profile: CFString = codec == .hevc
            ? kVTProfileLevel_HEVC_Main_AutoLevel
            : kVTProfileLevel_H264_Main_AutoLevel
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        // Every refinement frame is a standalone IDR at maximum quality. It
        // has no persistent bitrate state and cannot reduce the live session.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: 1.0 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)

        refinementSession = session
        hasRefinementSession = true
        lastRefinementSubmitNs = 0
    }

    /// Encode the (static) frame through the quality-1.0 refinement session
    /// as a forced IDR. Caller is responsible for also requesting a keyframe
    /// on the main session so the decoder's reference chain restarts cleanly
    /// when motion resumes.
    @discardableResult
    func encodeRefinement(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime) -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let session = refinementSession else { return false }

        let now = DispatchTime.now().uptimeNanoseconds
        guard lastRefinementSubmitNs == 0 ||
                now - lastRefinementSubmitNs >= Self.refinementMinIntervalNs else {
            return false
        }

        let inFlight = OSAtomicAdd32(0, &inFlightFrames)
        guard inFlight < maxInFlightFrames else { return false }
        OSAtomicIncrement32(&inFlightFrames)

        let captureNanos = now
        let refconValue = UnsafeMutableRawPointer(bitPattern: UInt(captureNanos))
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: CMTime(value: 1, timescale: CMTimeScale(frameRate)),
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            sourceFrameRefcon: refconValue,
            infoFlagsOut: nil
        )
        if status != noErr {
            OSAtomicDecrement32(&inFlightFrames)
            return false
        } else {
            lastRefinementSubmitNs = now
            debugLog("Lossless refinement IDR submitted")
            return true
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime) {
        // Mutual exclusion with updateSettings()/deinit: the session must not
        // be invalidated while a frame submission is in progress.
        sessionLock.lock()
        defer { sessionLock.unlock() }

        guard let session = compressionSession else { return }

        // VideoToolbox can accept frames faster than it can emit them. Keep the
        // encoder near-live instead of letting old frames queue internally.
        let inFlight = OSAtomicAdd32(0, &inFlightFrames)
        guard inFlight < maxInFlightFrames else { return }
        OSAtomicIncrement32(&inFlightFrames)

        let duration = CMTime(value: 1, timescale: CMTimeScale(frameRate))

        // Use system uptime clock — MUST match DispatchTime.now().uptimeNanoseconds.
        // The timestamp is packed into the refcon POINTER VALUE itself (VT
        // treats it as opaque and never dereferences it): zero allocation per
        // frame, nothing to free, and the double-free failure class that
        // crashed session rebuilds is structurally impossible.
        let captureNanos = DispatchTime.now().uptimeNanoseconds
        let refconValue = UnsafeMutableRawPointer(bitPattern: UInt(captureNanos))

        let shouldForceKeyframe = stateLock.withLock { state -> Bool in
            guard state.pendingForceKeyframe else { return false }
            state.pendingForceKeyframe = false
            return true
        }
        let frameProperties: CFDictionary? = shouldForceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil

        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: frameProperties,
            sourceFrameRefcon: refconValue,
            infoFlagsOut: nil
        )
        if status != noErr {
            OSAtomicDecrement32(&inFlightFrames)
        }
    }

    deinit {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let session = compressionSession {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        if let refine = refinementSession {
            VTCompressionSessionCompleteFrames(refine, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(refine)
            refinementSession = nil
        }
    }
}

// Static start code to avoid repeated allocations
private let nalStartCode: [UInt8] = [0, 0, 0, 1]

private let encodingOutputCallback: VTCompressionOutputCallback = { (outputCallbackRefCon, sourceFrameRefCon, status, _, sampleBuffer) in
    guard let refcon = outputCallbackRefCon else {
        return
    }

    let encoder = Unmanaged<VideoEncoder>.fromOpaque(refcon).takeUnretainedValue()

    // Timestamp is packed in the refcon pointer value (see encode()) — no
    // allocation, nothing to free.
    let timestamp: UInt64
    if let refcon = sourceFrameRefCon {
        timestamp = UInt64(UInt(bitPattern: refcon))
    } else {
        timestamp = DispatchTime.now().uptimeNanoseconds
    }
    OSAtomicDecrement32(&encoder.inFlightFrames)
    encoder.recordEncodeOutput(latencyNs: DispatchTime.now().uptimeNanoseconds &- timestamp)

    guard status == noErr,
          let sampleBuffer = sampleBuffer else {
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

    encoder.onEncodedFrame?(frameData, timestamp, isKeyframe)
}
