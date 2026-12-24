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

/// Chooses a duplicate-frame cadence without ever throttling real capture
/// frames.  Keeping one quarter of the configured cadence while idle helps
/// keep VideoToolbox and the client decoder out of their deepest power state;
/// real activity returns to the target cadence immediately, with no encoder or
/// capture-session rebuild.
struct FramePacingClock {
    static let activeHoldNs: UInt64 = 1_500_000_000

    /// Reserve the next encode opportunity for fresh post-input pixels. Bound
    /// this grace period so an input that changes nothing cannot stop warm-up.
    static func mayReplay(nowNs: UInt64, pendingWakeRequestNs: UInt64?) -> Bool {
        guard let requested = pendingWakeRequestNs else { return true }
        return nowNs >= requested && nowNs - requested >= 100_000_000
    }

    static func warmIdleFrameRate(targetFrameRate: Int) -> Int {
        let target = max(targetFrameRate, 1)
        return min(target, max(15, target / 4))
    }

    /// Only duplicate replay uses this interval. Fresh captures bypass it.
    /// Keeping the existing warm cadence avoids a cold encoder on motion resume.
    static func replayIntervalNs(targetFrameRate: Int) -> UInt64 {
        UInt64(max(1_000_000, 1_000_000_000 / warmIdleFrameRate(targetFrameRate: targetFrameRate)))
    }

    static func isActive(
        nowNs: UInt64,
        lastActivityNs: UInt64,
        holdNs: UInt64 = activeHoldNs
    ) -> Bool {
        guard lastActivityNs > 0, nowNs >= lastActivityNs else { return false }
        return nowNs - lastActivityNs <= holdNs
    }

    static func submissionIntervalNs(
        targetFrameRate: Int,
        nowNs: UInt64,
        lastActivityNs: UInt64,
        holdNs: UInt64 = activeHoldNs
    ) -> UInt64 {
        let fps = isActive(
            nowNs: nowNs,
            lastActivityNs: lastActivityNs,
            holdNs: holdNs
        ) ? max(targetFrameRate, 1) : warmIdleFrameRate(targetFrameRate: targetFrameRate)
        return UInt64(max(1_000_000, 1_000_000_000 / fps))
    }

    /// The capture callback can publish a newer submission after the timer
    /// samples `nowNs` but before it acquires the cache lock. Treat that as a
    /// recent submission instead of allowing unsigned subtraction to wrap.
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
    private let colorDiagnostic = CaptureColorDiagnostic()
    private var stream: SCStream?
    private var streamOutput: StreamOutput?
    private var streamDelegate: StreamDelegate?
    private var streamQueue: DispatchQueue?
    private var suspendedStream: SCStream?
    private var receiverStopTask: Task<Void, Never>?
    private var encoder: VideoEncoder?
    var shadowLiftAmount: Double? {
        didSet { encoder?.shadowLiftAmount = shadowLiftAmount; liveTiles?.shadowLiftAmount = shadowLiftAmount }
    }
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
        let contentRevision: UUID
        let enqueuedAtNs = DispatchTime.now().uptimeNanoseconds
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
        var contentRevision = UUID()
        var lastSubmissionNs: UInt64 = 0
        var lastActivityNs: UInt64 = 0
        var pendingWakeRequestNs: UInt64?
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

    /// Pre-arms full-rate pacing before an Android touch event is injected.
    /// The cached frame is deliberately not encoded here: occupying a
    /// VideoToolbox in-flight slot with a stale image can delay the first real
    /// post-input frame. The warm-idle cadence keeps the codec ready already.
    func noteInteractiveActivity() {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let wokeFromIdle = cachedFrameLock.withLockUnchecked { state -> Bool in
            let wasActive = FramePacingClock.isActive(
                nowNs: nowNs,
                lastActivityNs: state.lastActivityNs
            )
            state.lastActivityNs = nowNs
            if !wasActive || state.pendingWakeRequestNs != nil {
                state.pendingWakeRequestNs = nowNs
            }
            return !wasActive
        }
        if wokeFromIdle {
            debugLog("Frame pacing wake requested by client input")
        }
    }

    private func logCaptureStatsIfNeeded(label: String) {
        let now = DispatchTime.now()
        let elapsed = Double(now.uptimeNanoseconds - captureStatsStart.uptimeNanoseconds) / 1_000_000_000
        guard elapsed >= 1.0 else { return }

        let capturedFPS = Double(capturedFrameCount) / elapsed
        let submittedFPS = Double(submittedFrameCount) / elapsed
        debugLog(
            "Capture[\(currentServer?.diagnosticLabel ?? "unassigned")/\(label)]: sc=\(String(format: "%.1f", capturedFPS))fps, " +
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

    // MARK: - Tile encoding (see TileEncoder)

    /// Live strips while the server runs tile mode for this display; the
    /// full-frame encoder is idle meanwhile.
    private let liveTilesLock = NSLock()
    private var liveTilesStorage: TileEncoder?
    private var liveTiles: TileEncoder? {
        get { liveTilesLock.lock(); defer { liveTilesLock.unlock() }; return liveTilesStorage }
        set { liveTilesLock.lock(); liveTilesStorage = newValue; liveTilesLock.unlock() }
    }
    /// Capture queue only: M0 shadow measurement next to the full-frame encoder.
    private var shadowTiles: TileEncoder?

    private static func dirtyRects(_ sampleBuffer: CMSampleBuffer) -> [CGRect]? {
        let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]])?.first
        return (info?[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
    }

    private func makeTileEncoder() -> TileEncoder? {
        let (width, height) = encodeSize(for: codec)
        let tiles = TileEncoder(width: width, height: height, frameRate: currentFrameRate,
                                quality: VideoEncoder.compressionQuality(for: currentQuality, gamingBoost: currentGamingBoost),
                                bitrateMbps: currentBitrateMbps, bitDepth: bitDepth,
                                label: currentServer?.diagnosticLabel ?? "unassigned")
        tiles?.shadowLiftAmount = shadowLiftAmount
        return tiles
    }

    /// Tile sessions fix size, depth and rate caps at creation. Rebuild live
    /// tiles after a pipeline change: an 8-bit tile encoder made just before
    /// the switch to 10-bit rejected every capture (black Android, 2026-10-30).
    private func rebuildLiveTilesIfStale() {
        guard let tiles = liveTiles, let server = currentServer else { return }
        let (width, height) = encodeSize(for: codec)
        let quality = VideoEncoder.compressionQuality(for: currentQuality, gamingBoost: currentGamingBoost)
        guard tiles.layout.width != width || tiles.layout.height != height || tiles.bitDepth != bitDepth
            || tiles.frameRate != currentFrameRate || tiles.bitrateMbps != currentBitrateMbps
            || tiles.requestedQuality != quality else { return }
        debugLog("Tiles[\(server.diagnosticLabel)]: pipeline changed — rebuilding strips")
        setTileMode(true, server: server)
    }

    /// Server callback (frameQueue). Tile mode is HEVC only (8- or 10-bit).
    private func setTileMode(_ active: Bool, server: StreamingServer) {
        guard active, codec == .hevc, let tiles = makeTileEncoder() else {
            if liveTiles != nil { debugLog("Tiles: live tiles stopped") }
            liveTiles = nil
            if active { debugLog("Tiles: unavailable (codec/session) — staying on full frames") }
            encoder?.requestKeyframe()
            return
        }
        tiles.onTile = { [weak server] tile, data, timestamp, isKeyframe, group in
            server?.sendTileFrame(tile: tile, data: data, timestamp: timestamp, isKeyframe: isKeyframe, group: group)
        }
        server.sendTileLayout(tiles.layout)
        liveTiles = tiles
        // Negotiation may have finished while these sessions were being made:
        // its own check then found no live tiles, and this encoder still has
        // the old depth and rejects every capture (black Android, 2026-10-31).
        rebuildLiveTilesIfStale()
        guard liveTiles === tiles else { return }
        // A static screen produces no captures: start every strip from the cached frame.
        if let cached = cachedFrameLock.withLockUnchecked({ $0.pixelBuffer }) {
            tiles.submit(cached, dirtyRects: nil, captureNs: DispatchTime.now().uptimeNanoseconds)
        }
    }

    /// Receiver lost one strip's chain (or all of them).
    func requestTileKeyframe(_ tile: Int?) {
        guard let tiles = liveTiles else { return }
        tiles.requestKeyframe(tile: tile)
        tiles.replayPendingKeyframes(timestampNs: DispatchTime.now().uptimeNanoseconds)
    }

    private func feedShadowTiles(_ sampleBuffer: CMSampleBuffer) {
        guard TileEncoder.shadowExperimentEnabled, liveTiles == nil, let frame = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            if shadowTiles != nil { shadowTiles = nil; debugLog("Tiles: shadow measurement stopped") }
            return
        }
        if shadowTiles?.layout.width != CVPixelBufferGetWidth(frame) || shadowTiles?.layout.height != CVPixelBufferGetHeight(frame)
            || shadowTiles?.bitDepth != bitDepth {
            shadowTiles = makeTileEncoder()
        }
        shadowTiles?.submit(frame, dirtyRects: Self.dirtyRects(sampleBuffer), captureNs: DispatchTime.now().uptimeNanoseconds)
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
        if liveTiles != nil { requestTileKeyframe(nil); return }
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
              let cached = cachedFrameLock.withLockUnchecked({ state in
                  state.pixelBuffer.map { ($0, state.contentRevision) }
              }) else {
            return
        }

        let pts = CMTime(
            value: CMTimeValue(DispatchTime.now().uptimeNanoseconds / 1000),
            timescale: 1_000_000
        )

        encodeQueue?.async { [weak self] in
            guard let self, self.lifecycleLock.withLock({ $0.canSubmitFrames }),
                  self.cachedFrameLock.withLockUnchecked({ $0.contentRevision == cached.1 }) else { return }
            encoder.encode(pixelBuffer: cached.0, presentationTimeStamp: pts, contentRevision: cached.1)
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
    private(set) var bitDepth = 8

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

        let output = StreamOutput()
        streamOutput = output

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
        try scStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: outputQueue)

        stream = scStream
        debugLog(
            "Stream configured: \(width)x\(height) @ \(fps)fps " +
                "(source \(sourceSize.width)x\(sourceSize.height), scalesToFit=\(config.scalesToFit), with delegate)"
        )
    }

    /// Half a frame. The virtual display already refreshes at `fps`, so this
    /// never adds frames. Asking for exactly one frame made ScreenCaptureKit
    /// treat slightly early updates as too soon: they arrived 6-8 ms later and
    /// 2-4 of 55 a second were skipped (2026-12-24).
    static func captureInterval(fps: Int) -> CMTime {
        CMTime(value: 1, timescale: CMTimeScale(max(fps, 1) * 2))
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
        config.minimumFrameInterval = Self.captureInterval(fps: fps)
        StreamColorPolicy.configureCapture(config, bitDepth: bitDepth)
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
        bitDepth requestedBitDepth: Int? = nil,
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
        let desiredDepth = newCodec == .hevc ? (requestedBitDepth ?? bitDepth) : 8
        currentBitrateMbps = bitrateMbps
        currentQuality = quality
        currentGamingBoost = gamingBoost
        currentFrameRate = frameRate

        if oldSize.width == width, oldSize.height == height, codec == newCodec, bitDepth == desiredDepth {
            encoder?.updateSettings(
                bitrateMbps: bitrateMbps,
                quality: quality,
                gamingBoost: gamingBoost
            )
            encoder?.requestKeyframe()
            rebuildLiveTilesIfStale()
            return
        }

        stopFramePacingTimer()
        refinementWork?.cancel()
        refinementWork = nil
        streamOutput?.onFrameReceived = nil
        encodeSlotLock.withLockUnchecked { $0 = EncodeSlot() }
        cachedFrameLock.withLockUnchecked { $0 = CachedFrameState() }

        let server = currentServer
        let newEncoder = VideoEncoder(
            width: width,
            height: height,
            codec: newCodec,
            bitDepth: desiredDepth,
            bitrateMbps: bitrateMbps,
            quality: quality,
            gamingBoost: gamingBoost,
            frameRate: frameRate, diagnosticLabel: server?.diagnosticLabel ?? "unassigned"
        )
        newEncoder.shadowLiftAmount = shadowLiftAmount
        newEncoder.onEncodedFrame = { [weak server] data, timestamp, isKeyframe in
            server?.sendFrame(data, timestamp: timestamp, isKeyframe: isKeyframe)
        }
        guard newEncoder.isReady else {
            configureFrameHandler(label: "encoder-failed")
            throw NSError(domain: "ScreenCapture", code: 21,
                userInfo: [NSLocalizedDescriptionKey: "Hardware encoder unavailable"])
        }
        let previousDepth = bitDepth
        bitDepth = newEncoder.bitDepth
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
                bitDepth = previousDepth
                configureFrameHandler(label: "reconfigure-failed")
                throw error
            }
        }

        preferredEncodeSize = (width, height)
        codec = newCodec
        refreshRate = frameRate

        newEncoder.onPipelineFailure = { [weak server] in server?.requestEightBitFallback() }
        newEncoder.requestKeyframe()
        encoder = newEncoder
        configureFrameHandler(label: "negotiated")
        rebuildLiveTilesIfStale()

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
            guard let self = self, self.lifecycleLock.withLock({ $0.canSubmitFrames }) else { return }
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

            // Preserve SCStream delivery and its monitor/statistics while removing
            // all application pixel processing and video submission from this run.
            guard !CaptureOnlyDiagnostic.enabled else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if let display = self.display {
                let size = self.encodeSize(for: self.codec)
                self.colorDiagnostic.poll(display: display, width: size.0, height: size.1)
            }

            let disposition = self.frameDisposition(sampleBuffer)
            guard disposition != .skip else { return }
            self.feedShadowTiles(sampleBuffer)

            let buffer: CVPixelBuffer
            var contentRevision = UUID()
            let submissionNs = DispatchTime.now().uptimeNanoseconds
            var wakeLatencyNs: UInt64?
            var resumedWithoutInput = false
            if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
                StreamColorPolicy.labelCapturedBuffer(imageBuffer)
                self.cachedFrameLock.withLockUnchecked { state in
                    let wasActive = FramePacingClock.isActive(
                        nowNs: submissionNs,
                        lastActivityNs: state.lastActivityNs
                    )
                    if let requestNs = state.pendingWakeRequestNs,
                       submissionNs >= requestNs {
                        wakeLatencyNs = submissionNs - requestNs
                        state.pendingWakeRequestNs = nil
                    } else if !wasActive {
                        resumedWithoutInput = true
                    }
                    state.pixelBuffer = imageBuffer
                    state.contentRevision = contentRevision
                    state.lastSubmissionNs = submissionNs
                    state.lastActivityNs = submissionNs
                }
                buffer = imageBuffer
            } else if let cached = self.cachedFrameLock.withLockUnchecked({ state -> CVPixelBuffer? in
                guard let cached = state.pixelBuffer else { return nil }
                state.lastSubmissionNs = submissionNs
                contentRevision = state.contentRevision
                return cached
            }) {
                buffer = cached
            } else {
                return
            }

            if let wakeLatencyNs {
                let wakeLatencyMs = Double(wakeLatencyNs) / 1_000_000
                debugLog("First real frame after input in \(String(format: "%.1f", wakeLatencyMs))ms")
            } else if resumedWithoutInput {
                debugLog("Frame pacing resumed from warm idle on a real capture frame")
            }

            // Tile mode: only dirty strips are encoded, straight from here.
            if let tiles = self.liveTiles {
                if CMSampleBufferGetImageBuffer(sampleBuffer) != nil {
                    tiles.submit(buffer, dirtyRects: Self.dirtyRects(sampleBuffer), captureNs: submissionNs)
                } else {
                    tiles.replayPendingKeyframes(timestampNs: submissionNs)
                }
                return
            }

            // Latest-wins: overwrite the slot (replacing an unencoded older
            // frame if one is waiting) and kick the drain loop if idle.
            let (replacedOldFrame, startDrain) = self.encodeSlotLock.withLockUnchecked {
                slot -> (Bool, Bool) in
                let replaced = slot.pending != nil
                slot.pending = PendingEncodeFrame(
                    buffer: buffer,
                    pts: pts,
                    contentRevision: contentRevision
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

    /// Replay unchanged content at the warm cadence even during activity.
    /// Fresh SCStream frames bypass this timer and are submitted immediately.
    private func startFramePacingTimer(on queue: DispatchQueue, label: String) {
        guard !CaptureOnlyDiagnostic.enabled else { return }
        guard lifecycleLock.withLock({ $0.isStreaming && !$0.isReceiverSuspended }) else { return }
        let fps = max(currentFrameRate, 1)
        let intervalNs = max(1_000_000, 1_000_000_000 / fps)
        let idleFPS = FramePacingClock.warmIdleFrameRate(targetFrameRate: fps)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + .nanoseconds(intervalNs),
            repeating: .nanoseconds(intervalNs),
            leeway: .milliseconds(1)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let shouldEncode = self.lifecycleLock.withLock {
                $0.canSubmitFrames
            }
            guard shouldEncode else { return }
            guard self.currentServer?.canAcceptCaptureFrame != false else { return }

            // Tile mode sends nothing for unchanged content, except a slow
            // refresh so a strip whose last update was lost heals on a still screen.
            if let tiles = self.liveTiles {
                tiles.refreshIdle(nowNs: DispatchTime.now().uptimeNanoseconds)
                return
            }
            guard !self.encodeSlotLock.withLockUnchecked({ $0.pending != nil }),
                  self.encoder?.canAcceptKeepalive == true else { return }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            let cached = self.cachedFrameLock.withLockUnchecked { state -> (CVPixelBuffer, UUID)? in
                guard FramePacingClock.mayReplay(nowNs: nowNs, pendingWakeRequestNs: state.pendingWakeRequestNs) else { return nil }
                guard let buffer = state.pixelBuffer else { return nil }
                let requiredIntervalNs = FramePacingClock.replayIntervalNs(targetFrameRate: fps)
                guard FramePacingClock.shouldSubmit(
                    nowNs: nowNs,
                    lastSubmissionNs: state.lastSubmissionNs,
                    intervalNs: requiredIntervalNs
                ) else {
                    return nil
                }
                state.lastSubmissionNs = nowNs
                return (buffer, state.contentRevision)
            }
            guard let cached else { return }

            let pts = CMTime(
                value: CMTimeValue(nowNs / 1_000),
                timescale: 1_000_000
            )
            self.encoder?.encode(pixelBuffer: cached.0, presentationTimeStamp: pts, contentRevision: cached.1, isKeepalive: true)
        }
        timer.resume()
        framePacingTimer = timer
        debugLog(
            "Frame pacing: fresh target=\(fps)fps, duplicate cap=\(idleFPS)fps, " +
                "warmIdle=\(idleFPS)fps, hold=\(Double(FramePacingClock.activeHoldNs) / 1_000_000_000)s " +
                "(\(label))"
        )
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
                  self.lifecycleLock.withLock({ $0.canSubmitFrames }),
                  self.currentServer?.canAcceptCaptureFrame != false,
                  !self.encodeSlotLock.withLockUnchecked({ $0.pending != nil }),
                  let cached = self.cachedFrameLock.withLockUnchecked({ state in
                      let now = DispatchTime.now().uptimeNanoseconds
                      guard !FramePacingClock.isActive(nowNs: now, lastActivityNs: state.lastActivityNs),
                            FramePacingClock.mayReplay(nowNs: now, pendingWakeRequestNs: state.pendingWakeRequestNs) else { return nil as (CVPixelBuffer, UUID)? }
                      return state.pixelBuffer.map { ($0, state.contentRevision) }
                  }),
                  let encoder = self.encoder else {
                return
            }
            let pts = CMTime(
                value: CMTimeValue(DispatchTime.now().uptimeNanoseconds / 1000),
                timescale: 1_000_000
            )
            if encoder.encodeRefinement(pixelBuffer: cached.0, presentationTimeStamp: pts, contentRevision: cached.1) {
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
            guard lifecycleLock.withLock({ $0.canSubmitFrames }) else { continue }
            guard currentServer?.canAcceptCaptureFrame != false else { continue }
            encoder?.recordCaptureQueueWait(DispatchTime.now().uptimeNanoseconds - frame.enqueuedAtNs)
            encoder?.encode(pixelBuffer: frame.buffer, presentationTimeStamp: frame.pts, contentRevision: frame.contentRevision)
        }
    }

    // MARK: - Start streaming

    var automaticBitrateEnabled: (() -> Bool)?
    private var receiverRate = ReceiverRatePolicy()
    private var autoWasEnabled = false

    private func handleReceiverTelemetry(_ feedback: ReceiverFeedback) {
        // Settings and encoder reconfiguration are driven on the main queue.
        let enabled = automaticBitrateEnabled?() == true
        if !enabled {
            if autoWasEnabled {
                encoder?.updateSettings(bitrateMbps: currentBitrateMbps, quality: currentQuality, gamingBoost: currentGamingBoost)
            }
            autoWasEnabled = false; receiverRate = ReceiverRatePolicy()
            return
        }
        if !autoWasEnabled {
            autoWasEnabled = true
            encoder?.updateAutomaticBitrate(currentBitrateMbps)
        }
        let changed = receiverRate.update(ceiling: currentBitrateMbps, ageMs: feedback.decodeAgeMs,
                                          pending: feedback.pending, fps: currentFrameRate,
                                          assemblyMaxMs: feedback.assemblyMaxMs, lossEvents: feedback.lossEvents,
                                          decodeQueueDrops: feedback.decodeQueueDrops, hasDecodedFrames: feedback.decodedFPS > 0)
        // Reassert after a manual quality/bitrate update may have replaced VT.
        let accepted = encoder?.updateAutomaticBitrate(receiverRate.current) == true
        if let rate = changed { debugLog("Receiver auto bitrate: \(rate)Mbps accepted=\(accepted)") }
    }

    func startStreaming(to server: StreamingServer?, bitrateMbps: Int = 20, quality: String = "medium", gamingBoost: Bool = false, frameRate: Int = 60) {
        // Save parameters for potential restart
        currentServer = server
        server?.onSendCapacityAvailable = { [weak self] in
            guard let self else { return }
            // Resume the newest cached raw pixels immediately when transport
            // drains. No timer, encoder reset, or idle-to-motion cooldown.
            self.encodeQueue?.async { [weak self] in
                guard let self, self.lifecycleLock.withLock({ $0.canSubmitFrames }),
                      self.currentServer?.canAcceptCaptureFrame != false,
                      let cached = self.cachedFrameLock.withLockUnchecked({ state in
                          state.pixelBuffer.map { ($0, state.contentRevision) }
                      }) else { return }
                self.encoder?.encode(pixelBuffer: cached.0, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), contentRevision: cached.1)
            }
        }
        receiverRate = ReceiverRatePolicy(); autoWasEnabled = false
        server?.onTileModeChanged = { [weak self, weak server] active in
            guard let self, let server else { return }
            self.setTileMode(active, server: server)
        }
        server?.onTileKeyframeRequested = { [weak self] tile in self?.requestTileKeyframe(tile) }
        server?.onReceiverFeedback = { [weak self] feedback in
            DispatchQueue.main.async { [weak self] in self?.handleReceiverTelemetry(feedback) }
        }
        currentBitrateMbps = bitrateMbps
        currentQuality = quality
        currentGamingBoost = gamingBoost
        currentFrameRate = frameRate
        lifecycleLock.withLock { $0.startStreaming(receiverConnected: false) }

        let (width, height) = encodeSize(for: codec)

        encoder = VideoEncoder(width: width, height: height, codec: codec, bitDepth: bitDepth, bitrateMbps: bitrateMbps, quality: quality, gamingBoost: gamingBoost, frameRate: frameRate, diagnosticLabel: server?.diagnosticLabel ?? "unassigned")
        encoder?.shadowLiftAmount = shadowLiftAmount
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

        // Keep the virtual desktop and prepared encoder, but do not capture
        // until protocol negotiation has admitted a receiver.
        debugLog("Capture prepared — waiting for a receiver")
        if CaptureOnlyDiagnostic.enabled {
            debugLog("Capture-only[\(server?.diagnosticLabel ?? "unassigned")]: starting capture without receiver")
            setReceiverConnected(true)
        }
    }

    /// Called on the main queue by connection callbacks. This is never used
    /// for static content: connected idle streams keep their encoder warm.
    func setReceiverConnected(_ connected: Bool) {
        // A tablet may time out because this diagnostic intentionally sends no
        // video. Keep capture alive so that timeout cannot change the test arm.
        if CaptureOnlyDiagnostic.enabled && !connected { return }
        if connected {
            guard let token = lifecycleLock.withLock({ $0.resumeForReceiver() }) else { return }
            let previous = detachSCStream()
            scheduleSCStreamRecovery(token: token, label: "receiver", delayNs: 0, previousStream: previous)
        } else {
            let wasFallback = lifecycleLock.withLock { $0.fallbackActive }
            guard lifecycleLock.withLock({ $0.suspendForReceiver() }) else { return }
            stopFrameMonitor()
            stopFramePacingTimer()
            refinementWork?.cancel()
            refinementWork = nil
            encodeSlotLock.withLockUnchecked { $0.pending = nil }
            cachedFrameLock.withLockUnchecked { $0 = CachedFrameState() }
            let previous = detachSCStream()
            let sleeping = suspendedStream
            suspendedStream = nil
            let earlierStop = receiverStopTask
            receiverStopTask = Task { @MainActor in
                await earlierStop?.value
                try? await previous?.stopCapture()
                try? await sleeping?.stopCapture()
            }
            if wasFallback {
                cgDisplayStream?.stop()
                cgDisplayStream = nil
            }
            // Serialize after any already-running encode, without blocking UI.
            let encoder = encoder
            encodeQueue?.async { encoder?.clearProcessedFrame() }
            debugLog("Receiver disconnected — capture and encoding suspended; desktop retained")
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
                $0.canSubmitFrames &&
                    !$0.fallbackActive &&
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
        Task { @MainActor [weak self] in
            guard let self else { return }

            await self.receiverStopTask?.value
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

        let pixelFormat = Int32(bitDepth == 10 ? kCVPixelFormatType_ARGB2101010LEPacked : StreamColorPolicy.pixelFormat)
        let queue = DispatchQueue(label: "com.sidescreen.cgdisplaystream", qos: .userInteractive)

        guard let displayStream = CGDisplayStream(
            dispatchQueueDisplay: displayID,
            outputWidth: width,
            outputHeight: height,
            pixelFormat: pixelFormat,
            properties: StreamColorPolicy.fallbackProperties,
            queue: queue,
            handler: { [weak self] _, _, frameSurface, _ in
                guard let self = self, let surface = frameSurface else { return }
                let shouldEncode = self.lifecycleLock.withLock {
                    $0.canSubmitFrames && $0.fallbackActive
                }
                guard shouldEncode else { return }

                guard !CaptureOnlyDiagnostic.enabled else { return }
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
                StreamColorPolicy.labelCapturedBuffer(pb)

                // Use CMClock for accurate timestamps instead of raw Mach time
                let pts = CMClockGetTime(CMClockGetHostTimeClock())
                let revision = UUID()
                self.cachedFrameLock.withLockUnchecked { state in
                    state.contentRevision = revision
                    state.pixelBuffer = pb
                    state.lastSubmissionNs = DispatchTime.now().uptimeNanoseconds
                }
                if self.currentServer?.canAcceptCaptureFrame != false {
                    self.encoder?.encode(pixelBuffer: pb, presentationTimeStamp: pts, contentRevision: revision)
                }
            }
        ) else {
            debugLog("Failed to create CGDisplayStream — fallback unavailable")
            lifecycleLock.withLock { $0.endFallback() }
            return
        }

        let startResult = displayStream.start()
        if startResult == .success {
            let stillActive = lifecycleLock.withLock {
                $0.canSubmitFrames && $0.fallbackActive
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
        rebuildLiveTilesIfStale() // strip rate caps are fixed per session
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
        bitDepth = 8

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
            frameRate: currentFrameRate, diagnosticLabel: server?.diagnosticLabel ?? "unassigned"
        )
        newEncoder.shadowLiftAmount = shadowLiftAmount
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
        encodeSlotLock.withLockUnchecked { $0.pending = nil }
        cachedFrameLock.withLockUnchecked { $0 = CachedFrameState() }
        let stoppedEncoder = encoder
        encodeQueue?.async { stoppedEncoder?.clearProcessedFrame() }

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
