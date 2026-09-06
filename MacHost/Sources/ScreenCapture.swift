import Foundation
@preconcurrency import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreGraphics
import CoreVideo
import IOSurface
import os

// MARK: - SCStreamDelegate

private class StreamDelegate: NSObject, SCStreamDelegate {
    var onStreamError: ((Error) -> Void)?

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let nsError = error as NSError
        debugLog("SCStream stopped with error — domain: \(nsError.domain), code: \(nsError.code), description: \(nsError.localizedDescription)")
        onStreamError?(error)
    }
}

/// Makes the continuous frame timer tolerant of concurrent timestamp writes.
/// The capture callback can publish a newer submission after the timer samples
/// `nowNs` but before it acquires the cache lock; that ordering must be treated
/// as "a frame was just submitted", never as unsigned subtraction.
struct FramePacingClock {
    static func shouldSubmit(
        nowNs: UInt64,
        lastSubmissionNs: UInt64,
        intervalNs: UInt64
    ) -> Bool {
        if lastSubmissionNs == 0 { return true }
        guard nowNs >= lastSubmissionNs else { return false }
        return nowNs - lastSubmissionNs >= intervalNs
    }
}

// MARK: - ScreenCapture

class ScreenCapture {
    private var stream: SCStream?
    private var streamOutput: StreamOutput?
    private var streamDelegate: StreamDelegate?
    private var streamQueue: DispatchQueue?
    private var suspendedStream: SCStream?
    private var encoder: VideoEncoder?
    private var display: SCDisplay?
    private var virtualDisplayID: CGDirectDisplayID?
    private var refreshRate: Int = 60
    private var preferredEncodeSize: (width: Int, height: Int)?

    // Thread-safe state for cross-thread access (frame output queue + main queue)
    private let stateLock = OSAllocatedUnfairLock(initialState: FrameMonitorState())

    private struct FrameMonitorState {
        var lastFrameTime: DispatchTime?
        var hasReceivedFirstFrame = false
    }
    private let lifecycleLock = OSAllocatedUnfairLock(
        initialState: CaptureLifecycleController()
    )

    private struct KeyframeRequestState {
        var pendingEncoderCreationRequest = false
        var lastKeyframeOrReplayRequestNs: UInt64 = 0
    }
    private let keyframeRequestLock = OSAllocatedUnfairLock(initialState: KeyframeRequestState())
    private static let keyframeRequestThrottleNs: UInt64 = 1_500_000_000
    private static let forcedKeyframeRequestThrottleNs: UInt64 = 750_000_000

    // Main-thread-only state
    private var frameMonitorTimer: DispatchSourceTimer?
    private var restartAttempted = false

    // CGDisplayStream fallback
    private var cgDisplayStream: CGDisplayStream?

    // Streaming parameters (saved for restart)
    private weak var currentServer: StreamingServer?
    private var currentBitrateMbps: Int = 20
    private var currentQuality: String = "medium"
    private var currentGamingBoost: Bool = false
    private var currentFrameRate: Int = 60

    // The encoder bitrate and frame rate are always the user's configured
    // values. There is no idle/performance mode state machine.

    // Encoding pipeline state (captured by frame handler closure).
    //
    // Latest-wins frame slot: the capture callback always OVERWRITES the slot
    // with the newest frame; the drain loop on encodeQueue always encodes
    // whatever is newest when the encoder frees up. Properties:
    //   - encoder never idles while frames exist (full throughput),
    //   - a frame is only ever "dropped" by being replaced with a NEWER one
    //     (freshness — the opposite of dropping the new frame when busy),
    //   - queue depth is structurally 1, so no latency can accumulate here.
    private struct PendingEncodeFrame {
        let buffer: CVPixelBuffer
        let pts: CMTime
    }

    private struct EncodeSlot {
        var pending: PendingEncodeFrame?
        var draining = false
    }
    // uncheckedState: CVPixelBuffer is not Sendable; access is confined to
    // the capture callback queue and encodeQueue, guarded by this lock.
    private let encodeSlotLock = OSAllocatedUnfairLock(uncheckedState: EncodeSlot())
    private var encodeQueue: DispatchQueue?
    private struct CachedFrameState {
        var pixelBuffer: CVPixelBuffer?
        var lastSubmissionNs: UInt64 = 0
    }
    private let cachedFrameLock = OSAllocatedUnfairLock(
        uncheckedState: CachedFrameState()
    )
    private var framePacingTimer: DispatchSourceTimer?
    /// Lossless preset: pending static-refinement work. Rescheduled on every
    /// live frame; fires only once the screen has been still for 1.5s.
    private var refinementWork: DispatchWorkItem?
    private var skippedIdleFrames: UInt64 = 0
    private var captureStatsStart = DispatchTime.now()
    private var capturedFrameCount: UInt64 = 0
    private var submittedFrameCount: UInt64 = 0
    private var pendingDropFrameCount: UInt64 = 0
    private var idleSkipFrameCount: UInt64 = 0

    private func logCaptureStatsIfNeeded(label: String) {
        let now = DispatchTime.now()
        let elapsed = Double(now.uptimeNanoseconds - captureStatsStart.uptimeNanoseconds) / 1_000_000_000
        guard elapsed >= 1.0 else { return }

        let capturedFPS = Double(capturedFrameCount) / elapsed
        let submittedFPS = Double(submittedFrameCount) / elapsed
        debugLog(
            "Capture[\(label)]: sc=\(String(format: "%.1f", capturedFPS))fps, " +
                "submitted=\(String(format: "%.1f", submittedFPS))fps, " +
                "replaced=\(pendingDropFrameCount), idleSkip=\(idleSkipFrameCount)"
        )

        captureStatsStart = now
        capturedFrameCount = 0
        submittedFrameCount = 0
        pendingDropFrameCount = 0
        idleSkipFrameCount = 0
    }

    private enum SCStreamFrameDisposition: Equatable {
        case skip
        case content
    }

    private func frameDisposition(_ sampleBuffer: CMSampleBuffer) -> SCStreamFrameDisposition {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]],
              let frameInfo = attachments.first else { return .content }

        if let statusRaw = frameInfo[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            idleSkipFrameCount += 1
            if status == .idle {
                skippedIdleFrames += 1
                if skippedIdleFrames <= 3 || skippedIdleFrames % 240 == 0 {
                    debugLog(
                        "Skipping idle SCStream event with no IOSurface " +
                            "(skipped=\(skippedIdleFrames))"
                    )
                }
            }
            return .skip
        }

        // SCFrameStatus.complete is authoritative: Apple defines it as a newly
        // generated video frame. dirtyRects can be empty for cursor-only
        // updates, so filtering complete frames by dirtyRects throttles the
        // cursor to the idle path even though a fresh IOSurface exists.
        return .content
    }

    /// Callback when capture method changes (e.g. SCStream → CGDisplayStream fallback)
    var onCaptureMethodChanged: ((String) -> Void)?

    /// Force the encoder to emit an IDR keyframe on the next frame.
    /// If the encoder hasn't been created yet (request arrived before
    /// startStreaming), the request is stored and applied at encoder init.
    func requestKeyframe() {
        if let encoder {
            encoder.requestKeyframe()
            return
        }
        keyframeRequestLock.withLock { $0.pendingEncoderCreationRequest = true }
    }

    /// A newly connected decoder has no reference state, so its first IDR
    /// must never be suppressed by recovery traffic from the previous client.
    func resetKeyframeRequestThrottle() {
        keyframeRequestLock.withLock { $0.lastKeyframeOrReplayRequestNs = 0 }
    }

    /// Force a keyframe for the next captured frame, AND immediately re-encode
    /// the last cached frame as a forced keyframe if the display is currently
    /// idle. Without this, a client connecting during a static screen would
    /// wait up to one full GOP duration before its decoder could start.
    func requestKeyframeOrReplayCachedFrame(force: Bool = false) {
        let now = DispatchTime.now().uptimeNanoseconds
        let shouldRequest = keyframeRequestLock.withLock { state -> Bool in
            let throttle = force
                ? Self.forcedKeyframeRequestThrottleNs
                : Self.keyframeRequestThrottleNs
            if state.lastKeyframeOrReplayRequestNs > 0,
               now - state.lastKeyframeOrReplayRequestNs < throttle {
                return false
            }
            state.lastKeyframeOrReplayRequestNs = now
            return true
        }
        guard shouldRequest else { return }

        requestKeyframe()

        guard let encoder,
              let cached = cachedFrameLock.withLockUnchecked({ $0.pixelBuffer }) else {
            return
        }

        let pts = CMTime(
            value: CMTimeValue(DispatchTime.now().uptimeNanoseconds / 1000),
            timescale: 1_000_000
        )

        encodeQueue?.async {
            encoder.encode(pixelBuffer: cached, presentationTimeStamp: pts)
        }
    }

    var displayWidth: Int {
        guard let id = virtualDisplayID else { return display?.width ?? 0 }
        return ScreenCapture.physicalSize(for: id).width
    }
    var displayHeight: Int {
        guard let id = virtualDisplayID else { return display?.height ?? 0 }
        return ScreenCapture.physicalSize(for: id).height
    }

    /// Codec for the current encode session. Switching restarts the stream.
    private(set) var codec: StreamCodec = .hevc

    /// Encode dimensions for a codec. HiDPI virtual displays still render at
    /// 2x internally, but the stream uses the bounded size selected by the app
    /// instead of always pushing the full Retina pixel load at 90/120Hz. H.264
    /// is additionally clamped for weak AVC decoders.
    func encodeSize(for codec: StreamCodec) -> (width: Int, height: Int) {
        let phys = preferredEncodeSize ?? (displayWidth, displayHeight)
        switch codec {
        case .hevc: return phys
        case .h264: return CodecLimits.clampForAvc(width: phys.0, height: phys.1)
        }
    }

    /// Returns physical pixel dimensions for a display ID.
    /// CGDisplayPixelsWide/High return logical pixels on HiDPI displays — use
    /// CGDisplayModeGetPixelWidth/Height to always get the true physical size.
    static func physicalSize(for displayID: CGDirectDisplayID) -> (width: Int, height: Int) {
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            let w = mode.pixelWidth
            let h = mode.pixelHeight
            if w > 0 && h > 0 { return (w, h) }
        }
        // Mode lookup failed — falling back to logical pixels (may be stale on HiDPI display)
        debugLog("physicalSize fallback for display \(displayID) — CGDisplayCopyDisplayMode returned nil")
        return (Int(CGDisplayPixelsWide(displayID)), Int(CGDisplayPixelsHigh(displayID)))
    }

    init() async throws {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        debugLog("ScreenCapture init — macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
    }

    /// Setup screen capture for a specific virtual display
    func setupForVirtualDisplay(
        _ displayID: CGDirectDisplayID,
        refreshRate: Int = 60,
        encodeWidth: Int? = nil,
        encodeHeight: Int? = nil
    ) async throws {
        self.virtualDisplayID = displayID
        self.refreshRate = refreshRate
        if let encodeWidth, let encodeHeight, encodeWidth > 0, encodeHeight > 0 {
            self.preferredEncodeSize = (encodeWidth, encodeHeight)
        } else {
            self.preferredEncodeSize = nil
        }
        try await setupDisplay()
        try await setupStream()
    }

    // MARK: - SCShareableContent with timeout

    private func getShareableContentWithTimeout(seconds: Int = 10) async throws -> SCShareableContent {
        try await withThrowingTaskGroup(of: SCShareableContent.self) { group in
            group.addTask {
                try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                throw NSError(domain: "ScreenCapture", code: 10,
                    userInfo: [NSLocalizedDescriptionKey: "SCShareableContent timed out after \(seconds)s (possible Apple bug FB12114396)"])
            }

            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    // MARK: - Display setup

    private func setupDisplay() async throws {
        guard let virtualDisplayID = virtualDisplayID else {
            throw NSError(domain: "ScreenCapture", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Virtual display ID not set"])
        }

        for attempt in 1...5 {
            let content: SCShareableContent
            do {
                content = try await getShareableContentWithTimeout(seconds: 10)
            } catch {
                debugLog("SCShareableContent attempt \(attempt) failed: \(error.localizedDescription)")
                if attempt < 5 {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    continue
                }
                throw error
            }

            debugLog("SCShareableContent returned \(content.displays.count) displays: \(content.displays.map { $0.displayID })")

            if let virtualDisplay = content.displays.first(where: { $0.displayID == virtualDisplayID }) {
                display = virtualDisplay
                debugLog("Capturing virtual display: \(virtualDisplay.width)x\(virtualDisplay.height) (ID: \(virtualDisplayID))")
                return
            }

            if attempt < 5 {
                debugLog("Virtual display \(virtualDisplayID) not found in attempt \(attempt), retrying...")
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        throw NSError(domain: "ScreenCapture", code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Virtual display with ID \(virtualDisplayID) not found after 5 attempts"])
    }

    // MARK: - Stream setup

    private func setupStream() async throws {
        guard let display = display, let virtualDisplayID else {
            throw NSError(domain: "ScreenCapture", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Display not initialized"])
        }

        // Physical pixels for full Retina sharpness, clamped when H.264 (SCStream scales)
        let (width, height) = encodeSize(for: codec)
        let sourceSize = Self.physicalSize(for: virtualDisplayID)
        let fps = refreshRate

        streamOutput = StreamOutput()

        let delegate = StreamDelegate()
        delegate.onStreamError = { [weak self] _ in
            guard let self = self else { return }
            let shouldIgnore = self.lifecycleLock.withLock {
                $0.shouldIgnoreStreamStop
            }
            if shouldIgnore {
                debugLog(
                    "SCStream stop ignored during sleep, intentional recovery, " +
                        "or inactive capture"
                )
            } else {
                debugLog("Unexpected SCStream stop — attempting fallback")
                self.attemptFallbackCapture()
            }
        }
        streamDelegate = delegate

        let filter = SCContentFilter(display: display, excludingWindows: [])

        let config = makeStreamConfiguration(
            width: width,
            height: height,
            sourceSize: sourceSize,
            fps: fps
        )

        let scStream = SCStream(filter: filter, configuration: config, delegate: delegate)
        let outputQueue = DispatchQueue(label: "com.sidescreen.scstream.frames", qos: .userInteractive)
        streamQueue = outputQueue
        try scStream.addStreamOutput(streamOutput!, type: .screen, sampleHandlerQueue: outputQueue)

        stream = scStream
        debugLog(
            "Stream configured: \(width)x\(height) @ \(fps)fps " +
                "(source \(sourceSize.width)x\(sourceSize.height), scalesToFit=\(config.scalesToFit), with delegate)"
        )
    }

    private func makeStreamConfiguration(
        width: Int,
        height: Int,
        sourceSize: (width: Int, height: Int),
        fps: Int
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 1)))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.showsCursor = true
        // cached frame + VT in-flight frames + latest-wins slot need six
        // surfaces at 120 Hz. Two extra surfaces keep ScreenCaptureKit fed.
        config.queueDepth = 8
        config.capturesAudio = false
        config.backgroundColor = .clear
        config.scalesToFit = width != sourceSize.width || height != sourceSize.height
        return config
    }

    /// Atomically aligns ScreenCaptureKit and VideoToolbox to the size selected
    /// during client renderer negotiation. Frame delivery is detached while the
    /// SCStream configuration changes, so an old-sized IOSurface can never be
    /// submitted to the new encoder session.
    func reconfigureStream(
        width: Int,
        height: Int,
        codec newCodec: StreamCodec,
        bitrateMbps: Int,
        quality: String,
        gamingBoost: Bool,
        frameRate: Int
    ) async throws {
        guard width > 0, height > 0, let displayID = virtualDisplayID else {
            throw NSError(
                domain: "ScreenCapture",
                code: 20,
                userInfo: [NSLocalizedDescriptionKey: "Invalid negotiated stream dimensions"]
            )
        }

        let oldSize = encodeSize(for: codec)
        currentBitrateMbps = bitrateMbps
        currentQuality = quality
        currentGamingBoost = gamingBoost
        currentFrameRate = frameRate

        if oldSize.width == width, oldSize.height == height, codec == newCodec {
            encoder?.updateSettings(
                bitrateMbps: bitrateMbps,
                quality: quality,
                gamingBoost: gamingBoost
            )
            encoder?.requestKeyframe()
            return
        }

        stopFramePacingTimer()
        refinementWork?.cancel()
        refinementWork = nil
        streamOutput?.onFrameReceived = nil
        encodeSlotLock.withLockUnchecked { $0 = EncodeSlot() }
        cachedFrameLock.withLockUnchecked { $0 = CachedFrameState() }

        let wasFallback = lifecycleLock.withLock { $0.fallbackActive }
        if wasFallback {
            cgDisplayStream?.stop()
            cgDisplayStream = nil
            lifecycleLock.withLock { $0.endFallback() }
        } else if let stream {
            let sourceSize = Self.physicalSize(for: displayID)
            let config = makeStreamConfiguration(
                width: width,
                height: height,
                sourceSize: sourceSize,
                fps: frameRate
            )
            do {
                try await stream.updateConfiguration(config)
            } catch {
                configureFrameHandler(label: "reconfigure-failed")
                throw error
            }
        }

        preferredEncodeSize = (width, height)
        codec = newCodec
        refreshRate = frameRate

        let server = currentServer
        let newEncoder = VideoEncoder(
            width: width,
            height: height,
            codec: newCodec,
            bitrateMbps: bitrateMbps,
            quality: quality,
            gamingBoost: gamingBoost,
            frameRate: frameRate
        )
        newEncoder.onEncodedFrame = { [weak server] data, timestamp, isKeyframe in
            server?.sendFrame(data, timestamp: timestamp, isKeyframe: isKeyframe)
        }
        newEncoder.requestKeyframe()
        encoder = newEncoder
        configureFrameHandler(label: "negotiated")

        if wasFallback {
            attemptFallbackCapture()
        }

        debugLog(
            "Negotiated pipeline configured: \(width)x\(height), codec=\(newCodec), " +
                "quality=\(quality), client-aligned capture/encode"
        )
    }

    // MARK: - Shared frame handler (used by both startStreaming and restartStream)

    private func configureFrameHandler(label: String) {
        stopFramePacingTimer()
        let queue = DispatchQueue(label: "encodeQueue.\(label)", qos: .userInteractive)
        encodeQueue = queue
        encodeSlotLock.withLockUnchecked { $0 = EncodeSlot() }
        cachedFrameLock.withLockUnchecked { $0 = CachedFrameState() }
        captureStatsStart = DispatchTime.now()
        capturedFrameCount = 0
        submittedFrameCount = 0
        pendingDropFrameCount = 0
        idleSkipFrameCount = 0

        streamOutput?.onFrameReceived = { [weak self] sampleBuffer in
            guard let self = self else { return }
            self.capturedFrameCount += 1
            self.logCaptureStatsIfNeeded(label: label)

            // Thread-safe update of frame monitor state
            let isFirst = self.stateLock.withLock { state -> Bool in
                state.lastFrameTime = DispatchTime.now()
                if !state.hasReceivedFirstFrame {
                    state.hasReceivedFirstFrame = true
                    return true
                }
                return false
            }

            if isFirst {
                debugLog("First frame received from SCStream (\(label))")
                self.onCaptureMethodChanged?("SCStream")
                DispatchQueue.main.async { [weak self] in
                    self?.restartAttempted = false
                }
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

            let disposition = self.frameDisposition(sampleBuffer)
            guard disposition != .skip else { return }

            let buffer: CVPixelBuffer
            let submissionNs = DispatchTime.now().uptimeNanoseconds
            if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                self.cachedFrameLock.withLockUnchecked { state in
                    state.pixelBuffer = imageBuffer
                    state.lastSubmissionNs = submissionNs
                }
                buffer = imageBuffer
            } else if let cached = self.cachedFrameLock.withLockUnchecked({ state -> CVPixelBuffer? in
                guard let cached = state.pixelBuffer else { return nil }
                state.lastSubmissionNs = submissionNs
                return cached
            }) {
                buffer = cached
            } else {
                return
            }

            // Latest-wins: overwrite the slot (replacing an unencoded older
            // frame if one is waiting) and kick the drain loop if idle.
            let (replacedOldFrame, startDrain) = self.encodeSlotLock.withLockUnchecked {
                slot -> (Bool, Bool) in
                let replaced = slot.pending != nil
                slot.pending = PendingEncodeFrame(
                    buffer: buffer,
                    pts: pts
                )
                if slot.draining { return (replaced, false) }
                slot.draining = true
                return (replaced, true)
            }

            self.submittedFrameCount += 1
            if replacedOldFrame {
                self.pendingDropFrameCount += 1
            }
            if startDrain {
                queue.async { [weak self] in
                    self?.drainEncodeSlot()
                }
            }

            self.scheduleRefinementIfIdle(on: queue)
        }

        startFramePacingTimer(on: queue, label: label)
    }

    /// Keep the configured stream cadence even when ScreenCaptureKit stops
    /// producing buffers for an unchanged screen. Repeated frames go through
    /// the normal VBR session, so they are tiny inter frames rather than CBR
    /// padding that could saturate the link and collapse FPS.
    private func startFramePacingTimer(on queue: DispatchQueue, label: String) {
        let fps = max(currentFrameRate, 1)
        let intervalNs = max(1_000_000, 1_000_000_000 / fps)
        let intervalNsUnsigned = UInt64(intervalNs)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .nanoseconds(intervalNs),
            repeating: .nanoseconds(intervalNs),
            leeway: .milliseconds(1)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let shouldEncode = self.lifecycleLock.withLock {
                $0.isStreaming && !$0.isSleepSuspended
            }
            guard shouldEncode else { return }

            let nowNs = DispatchTime.now().uptimeNanoseconds
            let cached = self.cachedFrameLock.withLockUnchecked { state -> CVPixelBuffer? in
                guard let buffer = state.pixelBuffer else { return nil }
                guard FramePacingClock.shouldSubmit(
                    nowNs: nowNs,
                    lastSubmissionNs: state.lastSubmissionNs,
                    intervalNs: intervalNsUnsigned
                ) else {
                    return nil
                }
                state.lastSubmissionNs = nowNs
                return buffer
            }
            guard let cached else { return }

            let pts = CMTime(
                value: CMTimeValue(nowNs / 1_000),
                timescale: 1_000_000
            )
            self.encoder?.encode(pixelBuffer: cached, presentationTimeStamp: pts)
        }
        timer.resume()
        framePacingTimer = timer
        debugLog("Continuous frame pacing enabled: \(fps)fps (\(label))")
    }

    private func stopFramePacingTimer() {
        framePacingTimer?.cancel()
        framePacingTimer = nil
    }

    /// Lossless preset only. Schedules a quality-1.0 refinement IDR to fire
    /// if no further frames arrive within 1.5s (screen has settled); every
    /// live frame cancels and reschedules it, so it never runs during motion.
    /// After the refinement is sent, the main session is asked to open with a
    /// keyframe when motion resumes, restarting the decoder's reference chain
    /// cleanly from the refined image.
    private func scheduleRefinementIfIdle(on queue: DispatchQueue) {
        refinementWork?.cancel()
        guard let encoder, encoder.hasRefinementSession else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  let buffer = self.cachedFrameLock.withLockUnchecked({ $0.pixelBuffer }),
                  let encoder = self.encoder else {
                return
            }
            let pts = CMTime(
                value: CMTimeValue(DispatchTime.now().uptimeNanoseconds / 1000),
                timescale: 1_000_000
            )
            if encoder.encodeRefinement(pixelBuffer: buffer, presentationTimeStamp: pts) {
                encoder.requestKeyframe()
            }
        }
        refinementWork = work
        queue.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Runs on encodeQueue. Encodes the newest pending frame until the slot
    /// is empty, then parks (draining=false). The capture callback restarts
    /// it on the next frame. Serial encodeQueue + the draining flag guarantee
    /// a single drain loop at a time.
    private func drainEncodeSlot() {
        while true {
            let next = encodeSlotLock.withLockUnchecked { slot -> PendingEncodeFrame? in
                if let frame = slot.pending {
                    slot.pending = nil
                    return frame
                }
                slot.draining = false
                return nil
            }
            guard let frame = next else { break }
            encoder?.encode(pixelBuffer: frame.buffer, presentationTimeStamp: frame.pts)
        }
    }

    // MARK: - Start streaming

    func startStreaming(to server: StreamingServer?, bitrateMbps: Int = 20, quality: String = "medium", gamingBoost: Bool = false, frameRate: Int = 60) {
        // Save parameters for potential restart
        currentServer = server
        currentBitrateMbps = bitrateMbps
        currentQuality = quality
        currentGamingBoost = gamingBoost
        currentFrameRate = frameRate
        lifecycleLock.withLock { $0.startStreaming() }

        let (width, height) = encodeSize(for: codec)

        encoder = VideoEncoder(width: width, height: height, codec: codec, bitrateMbps: bitrateMbps, quality: quality, gamingBoost: gamingBoost, frameRate: frameRate)
        encoder?.onEncodedFrame = { [weak server] data, timestamp, isKeyframe in
            server?.sendFrame(data, timestamp: timestamp, isKeyframe: isKeyframe)
        }

        // Apply any keyframe request that arrived before the encoder existed
        let shouldForceInitialKeyframe = keyframeRequestLock.withLock { state -> Bool in
            guard state.pendingEncoderCreationRequest else { return false }
            state.pendingEncoderCreationRequest = false
            return true
        }
        if shouldForceInitialKeyframe {
            encoder?.requestKeyframe()
        }

        // Reset frame monitor state
        stateLock.withLock { state in
            state.lastFrameTime = nil
            state.hasReceivedFirstFrame = false
        }

        configureFrameHandler(label: "initial")
        Task {
            do {
                try await stream?.startCapture()
                debugLog("SCStream capture started — starting frame flow monitor (3s interval, 5s timeout)")
                startFrameMonitor()
            } catch {
                debugLog("Failed to start SCStream capture: \(error)")
                debugLog("Attempting CGDisplayStream fallback due to start failure")
                attemptFallbackCapture()
            }
        }
    }

    // MARK: - Continuous frame-flow monitor

    private func startFrameMonitor() {
        stopFrameMonitor()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 3.0, repeating: 3.0)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }

            let shouldMonitor = self.lifecycleLock.withLock {
                $0.isStreaming &&
                    !$0.fallbackActive &&
                    !$0.isSleepSuspended &&
                    !$0.recoveryInProgress
            }
            guard shouldMonitor else {
                self.stopFrameMonitor()
                return
            }

            let stalled: Bool
            let lastTime = self.stateLock.withLock { $0.lastFrameTime }
            if let last = lastTime {
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - last.uptimeNanoseconds) / 1_000_000_000
                stalled = elapsed > 5.0
                if stalled {
                    debugLog("Frame flow stalled — no frames for \(String(format: "%.1f", elapsed))s, triggering fallback")
                }
            } else {
                stalled = true
                debugLog("Frame flow stalled — no frames ever received after 5s, triggering fallback")
            }

            if stalled {
                let hasHadFrames = self.stateLock.withLock { $0.hasReceivedFirstFrame }

                if hasHadFrames {
                    // A static Surface remains visible on Android and the TCP
                    // control channel keeps the connection alive. Re-encoding
                    // the cached frame here created periodic IDRs and made the
                    // next burst of motion fight a keyframe backlog.
                    self.stateLock.withLock { $0.lastFrameTime = DispatchTime.now() }
                    // Keep monitoring — real errors are handled by the SCStream error delegate
                } else {
                    self.stopFrameMonitor()
                    if !self.restartAttempted {
                        debugLog("Attempting SCStream restart...")
                        self.restartStream()
                    } else {
                        debugLog("Restart already attempted — falling back to CGDisplayStream")
                        self.attemptFallbackCapture()
                    }
                }
            }
        }
        timer.resume()
        frameMonitorTimer = timer
    }

    private func stopFrameMonitor() {
        frameMonitorTimer?.cancel()
        frameMonitorTimer = nil
    }

    // MARK: - Stream restart

    private func restartStream() {
        guard let recoveryToken = lifecycleLock.withLock({
            $0.beginRuntimeRecovery()
        }) else {
            debugLog("SCStream restart skipped — capture is sleeping, inactive, or already recovering")
            return
        }

        restartAttempted = true
        stopFrameMonitor()
        stateLock.withLock { $0.hasReceivedFirstFrame = false }
        let previousStream = detachSCStream()
        scheduleSCStreamRecovery(
            token: recoveryToken,
            label: "restart",
            delayNs: 0,
            previousStream: previousStream
        )
    }

    private func detachSCStream() -> SCStream? {
        streamOutput?.onFrameReceived = nil
        let previousStream = stream
        stream = nil
        streamOutput = nil
        streamDelegate = nil
        streamQueue = nil
        display = nil
        return previousStream
    }

    private func scheduleSCStreamRecovery(
        token: UInt64,
        label: String,
        delayNs: UInt64,
        previousStream: SCStream?
    ) {
        Task { [weak self] in
            guard let self else { return }

            try? await previousStream?.stopCapture()
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard self.lifecycleLock.withLock({
                $0.isCurrentRecovery(token)
            }) else {
                debugLog("SCStream \(label) recovery cancelled")
                return
            }

            do {
                try await self.setupDisplay()
                guard self.lifecycleLock.withLock({
                    $0.isCurrentRecovery(token)
                }) else {
                    debugLog("SCStream \(label) recovery cancelled after display lookup")
                    return
                }

                try await self.setupStream()
                guard self.lifecycleLock.withLock({
                    $0.isCurrentRecovery(token)
                }) else {
                    let staleStream = self.detachSCStream()
                    try? await staleStream?.stopCapture()
                    debugLog("SCStream \(label) recovery cancelled after setup")
                    return
                }

                // Re-attach encoding pipeline using shared handler
                self.configureFrameHandler(label: label)
                self.encoder?.requestKeyframe()
                self.stateLock.withLock { state in
                    state.lastFrameTime = nil
                    state.hasReceivedFirstFrame = false
                }

                guard let recoveredStream = self.stream else {
                    throw NSError(
                        domain: "ScreenCapture",
                        code: 11,
                        userInfo: [NSLocalizedDescriptionKey: "SCStream missing after recovery setup"]
                    )
                }
                try await recoveredStream.startCapture()

                let completed = self.lifecycleLock.withLock {
                    $0.completeRecovery(token)
                }
                guard completed else {
                    try? await recoveredStream.stopCapture()
                    debugLog("SCStream \(label) recovery superseded after start")
                    return
                }

                await MainActor.run {
                    self.startFrameMonitor()
                }
                debugLog("SCStream \(label) recovery succeeded")
            } catch {
                let shouldFallback = self.lifecycleLock.withLock {
                    $0.failRecovery(token)
                }
                guard shouldFallback else {
                    debugLog("Ignoring stale SCStream \(label) recovery error: \(error)")
                    return
                }

                debugLog(
                    "SCStream \(label) recovery failed: \(error) — " +
                        "falling back to CGDisplayStream"
                )
                await MainActor.run {
                }
                self.attemptFallbackCapture()
            }
        }
    }

    // MARK: - System sleep / wake

    /// System and display sleep intentionally invalidate capture surfaces.
    /// Mark the stop as expected before releasing SCStream so its delegate
    /// cannot mistake sleep for a runtime failure and select the fallback.
    func prepareForSystemSleep() {
        let (shouldSuspend, wasFallback) = lifecycleLock.withLock { lifecycle in
            let wasFallback = lifecycle.fallbackActive
            return (lifecycle.prepareForSleep(), wasFallback)
        }
        guard shouldSuspend else { return }

        debugLog("System/display sleep — suspending capture without fallback")
        stopFrameMonitor()
        stopFramePacingTimer()
        refinementWork?.cancel()
        refinementWork = nil

        suspendedStream = detachSCStream()
        if wasFallback {
            cgDisplayStream?.stop()
            cgDisplayStream = nil
        }
        stateLock.withLock { state in
            state.lastFrameTime = nil
            state.hasReceivedFirstFrame = false
        }
    }

    /// WindowServer needs a brief settle period after wake. Recreate the
    /// shareable-content snapshot and SCStream instead of preserving stale
    /// display surfaces from before sleep.
    func resumeAfterSystemWake() {
        guard let recoveryToken = lifecycleLock.withLock({
            $0.beginWakeRecovery()
        }) else {
            return
        }

        debugLog("System/display wake — scheduling SCStream recovery")
        let previousStream = suspendedStream
        suspendedStream = nil
        scheduleSCStreamRecovery(
            token: recoveryToken,
            label: "wake",
            delayNs: 250_000_000,
            previousStream: previousStream
        )
    }

    // MARK: - CGDisplayStream fallback

    private func attemptFallbackCapture() {
        guard let displayID = virtualDisplayID else {
            debugLog("Fallback skipped — no displayID")
            return
        }

        guard lifecycleLock.withLock({ $0.beginFallback() }) else {
            debugLog("Fallback skipped — capture is sleeping, inactive, recovering, or already active")
            return
        }

        // Stop SCStream synchronously (nil out output first to prevent new frames)
        stopFrameMonitor()
        let previousStream = detachSCStream()
        Task {
            try? await previousStream?.stopCapture()
        }

        // CGDisplayStream scales natively via outputWidth/Height, so the
        // AVC clamp applies here exactly as in the SCStream path.
        let (width, height) = encodeSize(for: codec)

        debugLog("CGDisplayStream fallback — display \(displayID) (\(width)x\(height))")

        let pixelFormat = Int32(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
        let queue = DispatchQueue(label: "com.sidescreen.cgdisplaystream", qos: .userInteractive)

        guard let displayStream = CGDisplayStream(
            dispatchQueueDisplay: displayID,
            outputWidth: width,
            outputHeight: height,
            pixelFormat: pixelFormat,
            properties: nil,
            queue: queue,
            handler: { [weak self] _, _, frameSurface, _ in
                guard let self = self, let surface = frameSurface else { return }
                let shouldEncode = self.lifecycleLock.withLock {
                    $0.isStreaming && $0.fallbackActive && !$0.isSleepSuspended
                }
                guard shouldEncode else { return }

                var unmanagedPB: Unmanaged<CVPixelBuffer>?
                let attrs: [String: Any] = [
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
                ]
                let cvReturn = CVPixelBufferCreateWithIOSurface(
                    kCFAllocatorDefault,
                    surface,
                    attrs as CFDictionary,
                    &unmanagedPB
                )

                guard cvReturn == kCVReturnSuccess, let pb = unmanagedPB?.takeRetainedValue() else { return }

                // Use CMClock for accurate timestamps instead of raw Mach time
                let pts = CMClockGetTime(CMClockGetHostTimeClock())
                self.cachedFrameLock.withLockUnchecked { state in
                    state.pixelBuffer = pb
                    state.lastSubmissionNs = DispatchTime.now().uptimeNanoseconds
                }
                self.encoder?.encode(pixelBuffer: pb, presentationTimeStamp: pts)
            }
        ) else {
            debugLog("Failed to create CGDisplayStream — fallback unavailable")
            lifecycleLock.withLock { $0.endFallback() }
            return
        }

        let startResult = displayStream.start()
        if startResult == .success {
            let stillActive = lifecycleLock.withLock {
                $0.isStreaming && $0.fallbackActive && !$0.isSleepSuspended
            }
            guard stillActive else {
                displayStream.stop()
                debugLog("CGDisplayStream fallback cancelled before activation")
                return
            }
            cgDisplayStream = displayStream
            debugLog("CGDisplayStream fallback started successfully")
            onCaptureMethodChanged?("CGDisplayStream (fallback)")
        } else {
            debugLog("CGDisplayStream.start() failed: \(startResult)")
            lifecycleLock.withLock { $0.endFallback() }
        }
    }

    // MARK: - Settings update

    func updateEncoderSettings(bitrateMbps: Int, quality: String, gamingBoost: Bool) {
        currentBitrateMbps = bitrateMbps
        currentQuality = quality
        currentGamingBoost = gamingBoost
        encoder?.updateSettings(
            bitrateMbps: bitrateMbps,
            quality: quality,
            gamingBoost: gamingBoost
        )
    }

    /// Switch the wire codec. No-op when unchanged. When changed mid-stream,
    /// rebuilds the encoder at the codec's encode size and restarts capture so
    /// SCStream delivers buffers at the (possibly clamped) dimensions. The
    /// client's keyframe-request loop (force, 750 ms interval) bridges the
    /// restart gap — the decoder drops frames until the first new keyframe.
    /// Note: if the CGDisplayStream fallback is active, restartStream() only
    /// rebuilds the SCStream path; the rare fallback+codec-switch combination
    /// recovers on the next fallback restart rather than immediately.
    func setCodec(_ newCodec: StreamCodec) {
        guard newCodec != codec else { return }
        debugLog("Switching stream codec: \(codec) -> \(newCodec)")
        codec = newCodec

        guard encoder != nil else { return }  // not streaming yet; startStreaming will pick it up

        let (width, height) = encodeSize(for: newCodec)
        let server = currentServer
        stopFramePacingTimer()
        cachedFrameLock.withLockUnchecked { $0 = CachedFrameState() }
        let newEncoder = VideoEncoder(
            width: width,
            height: height,
            codec: newCodec,
            bitrateMbps: currentBitrateMbps,
            quality: currentQuality,
            gamingBoost: currentGamingBoost,
            frameRate: currentFrameRate
        )
        newEncoder.onEncodedFrame = { [weak server] data, timestamp, isKeyframe in
            server?.sendFrame(data, timestamp: timestamp, isKeyframe: isKeyframe)
        }
        newEncoder.requestKeyframe()
        self.encoder = newEncoder

        restartStream()
    }

    // MARK: - Stop streaming

    func stopStreaming() {
        let wasFallback = lifecycleLock.withLock { lifecycle -> Bool in
            let wasFallback = lifecycle.fallbackActive
            lifecycle.stopStreaming()
            return wasFallback
        }

        // Cancel frame flow monitor
        stopFrameMonitor()
        stopFramePacingTimer()
        refinementWork?.cancel()
        refinementWork = nil

        // Stop SCStream
        let previousStream = detachSCStream()
        let sleepingStream = suspendedStream
        suspendedStream = nil
        Task {
            do {
                try await previousStream?.stopCapture()
                try await sleepingStream?.stopCapture()
            } catch {
                debugLog("Failed to stop SCStream capture: \(error)")
            }
        }

        // Stop CGDisplayStream fallback
        if wasFallback {
            cgDisplayStream?.stop()
            cgDisplayStream = nil
            debugLog("CGDisplayStream fallback stopped")
        }

        // Reset state
        stateLock.withLock { state in
            state.lastFrameTime = nil
            state.hasReceivedFirstFrame = false
        }
        restartAttempted = false
    }
}

// MARK: - StreamOutput

class StreamOutput: NSObject, SCStreamOutput {
    var onFrameReceived: ((CMSampleBuffer) -> Void)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        onFrameReceived?(sampleBuffer)
    }
}
