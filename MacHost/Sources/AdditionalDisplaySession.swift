import Foundation
import CoreGraphics

/// An independent capture/encoder/listener for one extra virtual display.
/// The first display keeps the existing AppDelegate pipeline for compatibility.
final class AdditionalDisplaySession {
    let index: Int
    let port: UInt16
    let displayManager: VirtualDisplayManager
    private(set) var capture: ScreenCapture?
    private(set) var server: StreamingServer?
    private var logicalSize = StreamResolutionPolicy.Size(width: 1920, height: 1200)
    private var physicalSize = StreamResolutionPolicy.Size(width: 1920, height: 1200)
    private var clientRenderSize: StreamResolutionPolicy.Size?
    private var codec: StreamCodec = .hevc
    private var hiDPI = false
    private var refreshRate = 60
    private let settings: DisplaySettings
    private var profile: DisplayProfile { settings.profile(for: index) }

    init(index: Int, port: UInt16, settings: DisplaySettings) {
        self.index = index
        self.port = port
        self.settings = settings
        self.displayManager = VirtualDisplayManager(slot: index)
    }

    private func streamSize(codec: StreamCodec) -> StreamResolutionPolicy.Size {
        StreamResolutionPolicy.resolve(
            logical: logicalSize,
            physical: physicalSize,
            clientRender: clientRenderSize,
            hiDPI: hiDPI,
            refreshRate: refreshRate,
            bitrateMbps: profile.effectiveBitrate,
            quality: profile.effectiveQuality,
            gamingBoost: profile.gamingBoost,
            codec: codec
        )
    }

    func start(token: Data?, onTouch: @escaping (Float, Float, Int, Int, Float, Float) -> Void,
               onConnectionChanged: @escaping (Bool) -> Void,
               onCaptureMethodChanged: @escaping (String) -> Void,
               onStats: @escaping (Double, Double) -> Void,
               onWirelessClientPaired: @escaping (String) -> Void) async throws {
        let size = profile.resolutionSize
        logicalSize = .init(width: size.width, height: size.height)
        hiDPI = profile.hiDPI
        refreshRate = profile.effectiveRefreshRate
        do {
            try displayManager.createDisplay(
                width: size.width, height: size.height,
                refreshRate: refreshRate, hiDPI: hiDPI,
                name: "SideScreen \(index + 1)"
            )
            try? displayManager.disableMirrorMode()
            try await Task.sleep(nanoseconds: 500_000_000)
            displayManager.restoreDisplayPosition()
            guard let displayID = displayManager.displayID else {
                throw VirtualDisplayError.displayNotCreated
            }
            let dimensions = ScreenCapture.physicalSize(for: displayID)
            physicalSize = .init(width: dimensions.width, height: dimensions.height)

            let newCapture = try await ScreenCapture()
            capture = newCapture
            newCapture.shadowLiftAmount = profile.effectiveShadowLift / 100
            newCapture.onCaptureMethodChanged = onCaptureMethodChanged
            let initial = streamSize(codec: .hevc)
            try await newCapture.setupForVirtualDisplay(
                displayID, refreshRate: refreshRate,
                encodeWidth: initial.width, encodeHeight: initial.height
            )

            let newServer = StreamingServer(port: port)
            server = newServer
            newServer.targetFps = refreshRate
            newServer.touchEnabled = profile.touchEnabled
            newServer.expectedAuthToken = token
            newServer.onWirelessClientPaired = onWirelessClientPaired
            newServer.setDisplaySize(width: initial.width, height: initial.height, rotation: profile.rotation)
            newServer.onClientConnected = { [weak newCapture] in
                DispatchQueue.main.async {
                    newCapture?.setReceiverConnected(true)
                    newCapture?.resetKeyframeRequestThrottle()
                    newCapture?.requestKeyframeOrReplayCachedFrame(force: true)
                    onConnectionChanged(true)
                }
            }
            newServer.onClientDisconnected = { [weak newCapture] in
                DispatchQueue.main.async {
                    newCapture?.setReceiverConnected(false)
                    onConnectionChanged(false)
                }
            }
            newServer.onKeyframeRequested = { [weak newCapture] force in
                newCapture?.requestKeyframeOrReplayCachedFrame(force: force)
            }
            newServer.onTouchEvent = onTouch
            newServer.onStats = onStats
            newServer.onStreamPreparationRequested = {
                [weak self, weak newCapture] codec, depth, clientWidth, clientHeight, completion in
                guard let self, let newCapture else {
                    completion(0, 0, 8)
                    return
                }
                self.clientRenderSize = clientWidth.flatMap { width in
                    clientHeight.map { .init(width: width, height: $0) }
                }
                self.codec = codec
                let output = self.streamSize(codec: codec)
                let bitrate = self.profile.effectiveBitrate
                let quality = self.profile.effectiveQuality
                let boost = self.profile.gamingBoost
                Task {
                    do {
                        try await newCapture.reconfigureStream(
                            width: output.width, height: output.height,
                            codec: codec, bitDepth: depth,
                            bitrateMbps: bitrate, quality: quality,
                            gamingBoost: boost, frameRate: self.refreshRate
                        )
                        completion(output.width, output.height, newCapture.bitDepth)
                    } catch {
                        if depth == 10 {
                            do {
                                try await newCapture.reconfigureStream(
                                    width: output.width, height: output.height,
                                    codec: codec, bitDepth: 8,
                                    bitrateMbps: bitrate, quality: quality,
                                    gamingBoost: boost, frameRate: self.refreshRate
                                )
                                completion(output.width, output.height, 8)
                                return
                            } catch { debugLog("Display \(self.index + 1) 8-bit recovery failed: \(error)") }
                        }
                        debugLog("Display \(self.index + 1) stream preparation failed: \(error)")
                        completion(0, 0, 8)
                    }
                }
            }

            newServer.onDeviceIdentified = { [weak self] id in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.settings.rememberDevice(id, for: self.index)
                }
            }
            newCapture.automaticBitrateEnabled = { [weak self] in self?.settings.automaticBitrate == true }
            try await newServer.start()
            newCapture.startStreaming(
                to: newServer,
                bitrateMbps: profile.effectiveBitrate,
                quality: profile.effectiveQuality,
                gamingBoost: profile.gamingBoost,
                frameRate: refreshRate
            )
            debugLog("Display \(index + 1) started on port \(port), displayID=\(displayID)")
        } catch {
            stop()
            throw error
        }
    }

    func updateProfile() {
        guard let capture, let server else { return }
        let output = streamSize(codec: codec)
        let codec = codec
        let current = capture.encodeSize(for: codec)
        if capture.codec == codec, current.width == output.width, current.height == output.height,
           server.hasDisplaySize(width: output.width, height: output.height, rotation: profile.rotation) {
            capture.updateEncoderSettings(bitrateMbps: profile.effectiveBitrate,
                                          quality: profile.effectiveQuality, gamingBoost: profile.gamingBoost)
            return
        }
        let paused = server.beginStreamReconfiguration()
        Task { [weak capture] in
            guard let capture else { return }
            do {
                try await capture.reconfigureStream(
                    width: output.width, height: output.height, codec: codec,
                    bitrateMbps: self.profile.effectiveBitrate,
                    quality: self.profile.effectiveQuality,
                    gamingBoost: self.profile.gamingBoost,
                    frameRate: self.refreshRate
                )
                server.updateDisplaySize(
                    width: output.width, height: output.height,
                    rotation: self.profile.rotation, bitDepth: capture.bitDepth
                )
            } catch {
                debugLog("Display \(self.index + 1) profile update failed: \(error)")
                if paused { server.cancelStreamReconfiguration() }
            }
        }
    }

    func stop() {
        displayManager.saveDisplayPosition()
        capture?.stopStreaming()
        server?.stop()
        server = nil
        capture = nil
        displayManager.destroyDisplay()
    }
}
