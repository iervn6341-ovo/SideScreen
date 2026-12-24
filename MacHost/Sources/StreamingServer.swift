import Foundation
import Network

private enum WireMessage {
    static let legacyVideoFrame: UInt8 = 0
    static let displayConfig: UInt8 = 1
    static let touchEvent: UInt8 = 2
    static let ping: UInt8 = 4
    static let pong: UInt8 = 5
    static let videoFrameWithMetadata: UInt8 = 6
    static let keyframeRequest: UInt8 = 7
    static let clientSupportsFrameMetadata: UInt8 = 8
    /// Client→server, payload-free (old hosts consume 1 byte safely):
    /// "this device has no HEVC decoder".
    static let clientAvcOnly: UInt8 = 9
    /// Server→client, 1-byte payload (StreamCodec.wireId). Sent ONLY to
    /// clients that sent clientAvcOnly — old clients disconnect on unknown
    /// message types, so this must never be sent unsolicited.
    static let codecSelected: UInt8 = 10
    /// Server→client, 1-byte payload (fps). The host's configured refresh
    /// rate, so the client can drive its display mode / decoder to the same
    /// target instead of guessing from panel capabilities. Sent ONLY to
    /// clients that advertised clientSupportsTargetFps (same compatibility
    /// rule as codecSelected).
    static let targetFps: UInt8 = 11
    /// Client→server, payload-free opt-in for targetFps (old hosts consume
    /// one unknown byte safely, same convention as types 8/9).
    static let clientSupportsTargetFps: UInt8 = 12
    /// Client→server, payload-free. The host replies with requestRenderSize,
    /// which makes the following payload-bearing message safe for old hosts.
    static let clientSupportsRenderSize: UInt8 = 13
    /// Server→client, payload-free, sent only after type 13 was advertised.
    static let requestRenderSize: UInt8 = 14
    /// Client→server: type + width(Int32 BE) + height(Int32 BE).
    static let clientRenderSize: UInt8 = 15
    // Payload-free opt-in; legacy hosts can ignore it. Only opted-in clients
    // receive bitDepthSelected, before display config / the first frame.
    static let clientMain10: UInt8 = 16
    static let bitDepthSelected: UInt8 = 17
    static let clientNeedsEightBit: UInt8 = 18
    /// One strip's access unit over TCP (USB tile mode): type, tile, flags, size(4), payload.
    static let tileFrame: UInt8 = 21
}

private extension NWEndpoint {
    var isLoopback: Bool {
        switch self {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let v4): return v4.isLoopback
            case .ipv6(let v6): return v6.isLoopback
            case .name(let name, _): return name == "localhost"
            @unknown default: return false
            }
        default:
            return false
        }
    }
}

class StreamingServer {
    var diagnosticLabel: String { "port=\(port)" }
    private let timing: PipelineTiming
    private let port: UInt16
    private var controlPort: UInt16 { port == UInt16.max ? port : port &+ 1 }
    private var listener: NWListener?
    private var controlListener: NWListener?
    private var connection: NWConnection?
    private var controlConnection: NWConnection?
    private var controlConnectionAcceptedAtNs: UInt64 = 0
    // A checklist socket reads one config byte and immediately closes. Keep
    // loopback newcomers provisional until they either send client data or
    // remain open after the checklist has read its response.
    private var pendingLoopbackConnections: [UUID: NWConnection] = [:]
    var onClientConnected: (() -> Void)?
    var onClientDisconnected: (() -> Void)?
    /// Fired once per connection during protocol startup, BEFORE the display
    /// config is sent, for every outcome (.hevc or .h264) — so the capture
    /// pipeline can also revert to HEVC after an AVC-only client goes away.
    var onCodecNegotiated: ((StreamCodec) -> Void)?
    /// Asynchronously prepares capture + encoder at the negotiated dimensions.
    /// Completion returns the exact dimensions that will be present in the SPS.
    var onStreamPreparationRequested: ((StreamCodec, Int, Int?, Int?, @escaping (Int, Int, Int) -> Void) -> Void)?
    // Touch callback: (x1, y1, action, pointerCount, x2, y2)
    var onTouchEvent: ((Float, Float, Int, Int, Float, Float) -> Void)?
    var onStats: ((Double, Double) -> Void)?
    var onKeyframeRequested: ((Bool) -> Void)?
    // Whether host wants to receive touch events from client. Ping/pong is
    // handled regardless. When false, incoming touch frames are dropped
    // immediately without parsing or dispatching to main queue.
    var touchEnabled: Bool = true

    /// User setting, read at each negotiation. 10-bit costs a Metal conversion
    /// per frame; streaming a video drew about 65% GPU against 27% with the
    /// same video on the Mac's own screen (2026-11-01).
    static let prefersEightBitKey = "SideScreen_preferEightBit"
    static var prefersEightBit: Bool { UserDefaults.standard.bool(forKey: prefersEightBitKey) }

    // Wireless auth: when non-nil, non-loopback connections must present this
    // 32-byte token before being allowed to proceed. nil means wireless mode
    // is inactive — non-loopback connections are rejected immediately.
    var expectedAuthToken: Data?
    var onWirelessClientPaired: ((String) -> Void)?

    /// Host-configured refresh rate, forwarded to capable clients so their
    /// render pipeline targets the same rate as the capture/encode pipeline.
    var targetFps: Int = 60

    // MARK: - UDP video transport (wireless only)
    //
    // WiFi + TCP suffers head-of-line blocking: one lost segment stalls ALL
    // later frames until retransmission (≥1 RTT), turning a single radio
    // hiccup into a visible latency spike. The video stream is loss-tolerant
    // by design (latest-wins capture + keyframe recovery), so on wireless the
    // video frames move onto UDP datagrams and whatever the radio drops is
    // simply dropped — the client detects the gap and requests a keyframe.
    // USB stays on TCP: loopback never loses packets, has no HOL problem,
    // and adb only forwards TCP anyway.
    //
    // Self-negotiating and backward compatible: the client proves support by
    // sending an authenticated hello datagram ("SSUD" + 32-byte token) to
    // port+2. Old clients never send one (host keeps TCP video); old hosts
    // have no UDP listener (client's hello goes nowhere, TCP continues).
    //
    // Datagram layout: [frameId u32 BE][fragIdx u16 BE][fragCount u16 BE]
    //                  [flags u8: bit0=keyframe][reserved u8][payload ≤1200]
    private var udpListener: NWListener?
    private var udpConnection: NWConnection?
    private var udpActive = false  // read/written on frameQueue
    private var udpInFlightFrames = 0
    private var udpFrameId: UInt32 = 0
    private var udpSessionToken = Data()
    private var udpV2Allowed = false
    private var udpV2Disabled = false
    private var udpLastHelloNs: UInt64 = 0
    private var udpLeaseTimer: DispatchSourceTimer?
    private static let udpHelloMagic: [UInt8] = Array("SSUD".utf8)
    private static let udpPayloadSize = 1200

    // MARK: Tile mode (dirty-region strips)
    //
    // Negotiated with "tiles": N in the hello and capabilities. While active,
    // each strip is an independent stream: datagram flags bit1 marks a tile
    // datagram and the reserved byte carries the strip index; every strip has
    // its own frameId sequence and its own IDR recovery. Full frames are not
    // sent. Old clients never advertise tiles and see no change. USB has no
    // UDP path, so a client that sent "tileTcp" gets its strips as TCP messages:
    // a full frame took about 50 ms there, against about 17 ms for strips.
    private var clientSupportsTiles = false
    /// The receiver shows a frame's strips together ("tileSync" capability).
    private var clientSyncsTiles = false
    private var clientAcceptsTcpTiles = false
    // TCP strips (frameQueue). A dropped strip waits for its IDR: later P-frames
    // would decode against a reference the receiver never got.
    private let maxTileTcpInFlight = 12
    private var tileTcpInFlight = 0
    private var tileTcpBroken = Set<Int>()
    private var tileTcpKeyframeRequestNs: [Int: UInt64] = [:]
    private var tileModeActive = false // frameQueue
    private var tileFrameIds: [UInt32] = []
    private var lastCountedTileGroup: UInt32 = 0 // frameQueue
    /// Fired on frameQueue when tile mode starts or stops for this client.
    var onTileModeChanged: ((Bool) -> Void)?
    /// Receiver lost a strip's reference chain (tile index).
    var onTileKeyframeRequested: ((Int) -> Void)?
    private var udpPort: UInt16 { port == 0 ? (udpListener?.port?.rawValue ?? 0) : (port >= UInt16.max - 1 ? port : port + 2) }

    private let frameQueue = DispatchQueue(label: "frameQueue", qos: .userInteractive)
    private let receiveQueue = DispatchQueue(label: "receiveQueue", qos: .userInteractive)
    private let controlQueue = DispatchQueue(label: "controlQueue", qos: .userInteractive)
    private let networkQueue = DispatchQueue(label: "networkQueue", qos: .userInteractive)
    private var droppedFrames: UInt64 = 0
    private var statsRateWindow = ActiveRateWindow(
        reportIntervalNs: 1_000_000_000,
        idleResetNs: 500_000_000
    )
    private var displayWidth = 1920
    private var displayHeight = 1080
    private var rotation = 0
    private var isReceiving = false
    private var isControlReceiving = false
    private var isStopped = false
    private var connectionReady = false
    private var earlyDisplayConfigSent = false
    private var waitingForSyncFrame = false
    private var clientSupportsFrameMetadata = false
    private var clientIsAvcOnly = false
    private var clientSupportsMain10 = false
    private var clientBitDepthNegotiation = false
    private var selectedBitDepth = 8
    private var clientSupportsTargetFps = false
    private var clientSupportsRenderSize = false
    private var clientRenderWidth: Int?
    private var clientRenderHeight: Int?
    private var renderSizeNegotiationTimedOut = false
    private var startupPreparationInProgress = false
    private var capabilityRevision: UInt64 = 0
    private var startupCodecSent = false
    private var activeStreamReconfigurationInProgress = false
    private var extensionRequested = false
    private var extensionAnswered = false
    private var extensionCapabilitiesReceived = false
    private var decoderWidth: Int?
    private var decoderHeight: Int?
    var onReceiverFeedback: ((ReceiverFeedback) -> Void)?
    var onReceiverTelemetry: ((Double, Double, Int) -> Void)?
    var onDeviceIdentified: ((String) -> Void)?
    private var inputBuffer = Data()
    private var controlInputBuffer = Data()
    private struct PendingFrame {
        let data: Data
        let timestamp: UInt64
        let isKeyframe: Bool
    }
    // Send-side in-flight window. 3 proved too tight in practice (WiFi jitter
    // regularly bursts past it, triggering needless sync recoveries); the
    // 150ms stale-frame guard is what actually bounds latency here.
    private let maxSendInFlightFrames = 4
    private let maxNonKeyframeSendAgeNs: UInt64 = 150_000_000
    private let syncRecoveryRequestIntervalNs: UInt64 = 750_000_000
    private var sendInFlightCount = 0
    private var pendingFrame: PendingFrame?
    private let captureGate = TransportFrameGate()
    var canAcceptCaptureFrame: Bool { captureGate.isOpen }
    var onSendCapacityAvailable: (() -> Void)?

    private func refreshCaptureGate() {
        if captureGate.update(tcpFrames: sendInFlightCount, pending: pendingFrame != nil, udp: udpActive, udpFrames: udpInFlightFrames) {
            onSendCapacityAvailable?()
        }
    }
    private var sendGeneration: UInt64 = 0
    private var lastSyncRecoveryRequestNs: UInt64 = 0

    init(port: UInt16) {
        self.port = port
        self.timing = PipelineTiming(label: "port=\(port)/send")
    }

    var boundPort: UInt16? { listener?.port?.rawValue }

    func start(startupTimeout: TimeInterval = 5) async throws {
        guard listener == nil else {
            throw NSError(domain: "StreamingServer", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Server is already starting or running"])
        }
        try Task.checkCancellation()
        // A server stopped just before (restart) may still hold these ports.
        if port != 0 {
            await ListenerReleaseTracker.waitForRelease(of: [port, controlPort, udpPort], timeout: 2)
            try Task.checkCancellation()
        }
        isStopped = false
        do {
            let video = try NWListener(using: makeTCPParameters(serviceClass: .interactiveVideo),
                                       on: NWEndpoint.Port(rawValue: port)!)
            listener = video
            video.newConnectionHandler = { [weak self] in self?.handleConnection($0) }
            // Await each listener before reporting success. A failed control
            // bind must release the already-bound video port too.
            try await awaitReady(video, port: port, timeout: startupTimeout)
            if controlPort != port && port != 0 {
                let control = try NWListener(using: makeTCPParameters(serviceClass: .signaling),
                                             on: NWEndpoint.Port(rawValue: controlPort)!)
                controlListener = control
                control.newConnectionHandler = { [weak self] in self?.handleControlConnection($0) }
                try await awaitReady(control, port: controlPort, timeout: startupTimeout)
            }
            try Task.checkCancellation()
            guard !isStopped, listener === video else { throw CancellationError() }
            if expectedAuthToken != nil { startUdpVideoListener() }
        } catch {
            stop()
            throw error
        }
    }

    private func awaitReady(_ listener: NWListener, port: UInt16, timeout: TimeInterval) async throws {
        let gate = ListenerStartupGate()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                debugLog("TCP listener ready on port \(listener.port?.rawValue ?? port)")
                gate.resolve(.success(()))
            case .waiting(let error):
                if case .posix(.EADDRINUSE) = error {
                    gate.resolve(.failure(StreamingServerStartError.listenerFailed(port: port, underlying: error)))
                } else { gate.noteWaitingError(error) }
            case .failed(let error):
                gate.resolve(.failure(StreamingServerStartError.listenerFailed(port: port, underlying: error)))
            case .cancelled:
                gate.resolve(.failure(StreamingServerStartError.cancelledBeforeReady(port: port)))
            default: break
            }
        }
        let expiry = DispatchWorkItem { gate.resolveTimeout(port: port) }
        networkQueue.asyncAfter(deadline: .now() + max(0, timeout), execute: expiry)
        defer { expiry.cancel(); listener.stateUpdateHandler = nil }
        listener.start(queue: networkQueue)
        try await gate.wait()
        try Task.checkCancellation()
    }

    private func startUdpVideoListener() {
        do {
            let params = NWParameters.udp
            params.allowLocalEndpointReuse = true
            params.serviceClass = .interactiveVideo
            params.includePeerToPeer = true
            let listener = try NWListener(using: params, on: NWEndpoint.Port(integerLiteral: udpPort))
            listener.newConnectionHandler = { [weak self] conn in
                self?.handleUdpConnection(conn)
            }
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    debugLog("UDP video listener on port \(self?.udpPort ?? 0)")
                case .failed(let error):
                    debugLog("UDP video listener failed: \(error) — wireless stays on TCP")
                default:
                    break
                }
            }
            listener.start(queue: networkQueue)
            udpListener = listener
        } catch {
            debugLog("UDP video listener unavailable: \(error) — wireless stays on TCP")
        }
    }

    private func handleUdpConnection(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .failed, .cancelled:
                if self.udpConnection === conn {
                    self.fallbackFromUDP(reason: "socket failure")
                    debugLog("UDP video path lost — falling back to TCP video")
                }
            default:
                break
            }
        }
        conn.start(queue: networkQueue)
        receiveUdpHello(on: conn)
    }

    private func receiveUdpHello(on conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self, let conn, error == nil else { return }

            if let data, data.count == 36, self.connection != nil {
                let v2 = data.prefix(4) == Data("SSU2".utf8)
                let validV2 = v2 && self.udpV2Allowed && !self.udpV2Disabled &&
                    WirelessAuth.validate(Data(data.dropFirst(4)), expected: self.udpSessionToken)
                let validLegacy = !v2 && !self.udpV2Allowed && Array(data.prefix(4)) == Self.udpHelloMagic &&
                    self.expectedAuthToken.map { WirelessAuth.validate(Data(data.dropFirst(4)), expected: $0) } == true
                if validV2 || validLegacy {
                    let changed = self.udpConnection !== conn
                    if changed {
                        self.udpConnection?.cancel()
                        self.udpConnection = conn
                        debugLog("UDP video path active (authenticated hello from \(conn.endpoint), v2=\(validV2))")
                    }
                    if validV2 {
                        self.udpLastHelloNs = DispatchTime.now().uptimeNanoseconds
                        conn.send(content: Data("SSA2".utf8), completion: .idempotent)
                        self.startUDPLease()
                    }
                    self.frameQueue.async {
                        guard self.udpConnection === conn else { return }
                        self.udpActive = true
                        if changed {
                            self.udpInFlightFrames = 0
                            self.pendingFrame = nil
                            self.waitingForSyncFrame = true
                            self.onKeyframeRequested?(true)
                        }
                        self.refreshCaptureGate()
                        self.updateTileMode()
                    }
                }
            }

            // Keep listening: the client re-hellos every ~2s as keepalive.
            self.receiveUdpHello(on: conn)
        }
    }

    private func startUDPLease() {
        guard udpLeaseTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: networkQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if DispatchTime.now().uptimeNanoseconds - self.udpLastHelloNs > 3_000_000_000 {
                self.udpV2Disabled = true
                self.fallbackFromUDP(reason: "UDP heartbeat expired")
            }
        }
        udpLeaseTimer = timer; timer.resume()
    }

    private func fallbackFromUDP(reason: String) {
        udpLeaseTimer?.cancel(); udpLeaseTimer = nil
        let old = udpConnection; udpConnection = nil; old?.cancel()
        let notice = udpV2Allowed ? StreamExtension.encode(["version": 1, "kind": "transport", "mode": "tcp"]) : nil
        let control = connection
        frameQueue.async { [weak self, weak control] in
            guard let self, let control, self.connection === control, !self.isStopped else { return }
            // Notify before the first TCP keyframe; keep header/payload framing ordered.
            if let connection = self.connection, let notice {
                connection.send(content: notice, completion: .idempotent)
            }
            self.udpActive = false
            self.udpInFlightFrames = 0
            self.waitingForSyncFrame = true
            self.pendingFrame = nil
            self.refreshCaptureGate()
            self.updateTileMode()
            self.onKeyframeRequested?(true)
        }
        debugLog("UDP fallback: \(reason)")
    }

    /// frameQueue only. `notify` is false when a new session replaces the
    /// old one: the new client has not opted into extension messages yet.
    private func updateTileMode(notify: Bool = true) {
        let overTCP = clientAcceptsTcpTiles && connectionReady && connection?.endpoint.isLoopback == true
        let active = clientSupportsTiles && (udpActive || overTCP) && connection != nil && !isStopped
        guard active != tileModeActive else { return }
        tileModeActive = active // tileFrameIds kept: see sendTileLayout
        debugLog("Tiles[\(diagnosticLabel)]: tile mode \(active ? "on" : "off")")
        // Tell a still-connected receiver to return to full frames.
        if !active, notify, let connection,
           let message = StreamExtension.encode(["version": 1, "kind": "tileLayout", "off": true]) {
            connection.send(content: message, completion: .idempotent)
        }
        onTileModeChanged?(active)
    }

    /// Strip geometry for the receiver; queued before any tile datagram.
    func sendTileLayout(_ layout: TileLayout) {
        frameQueue.async { [weak self] in
            guard let self, self.tileModeActive, let connection = self.connection else { return }
            var object = layout.extensionObject
            if self.clientSyncsTiles { object["sync"] = 1 }
            guard let message = StreamExtension.encode(object) else { return }
            // Ids stay monotonic across re-layouts: strip datagrams sent before
            // this message can reach the client's fresh reassemblers after it
            // (UDP still queued behind TCP), and a reset to 0 would then make
            // every later frame look old — a strip dropped without a loss.
            if self.tileFrameIds.count != layout.strips.count {
                self.tileFrameIds = Array(repeating: 0, count: layout.strips.count)
            }
            connection.send(content: message, completion: .idempotent)
        }
    }

    /// One strip's Annex-B access unit, fragmented like full frames but
    /// tagged with its strip index. Fire-and-forget on the active UDP flow.
    func sendTileFrame(tile: Int, data: Data, timestamp: UInt64, isKeyframe: Bool, group: TileFrameGroup) {
        frameQueue.async { [weak self] in
            guard let self, self.tileModeActive,
                  self.tileFrameIds.indices.contains(tile), tile < 256 else { return }
            let data = self.clientSyncsTiles ? group.wirePrefix + data : data
            guard self.udpActive, let conn = self.udpConnection else {
                self.sendTileFrameTCP(tile: tile, data: data, timestamp: timestamp, isKeyframe: isKeyframe,
                                  countFrame: self.countsAsNewFrame(group))
                return
            }
            let payloadSize = Self.udpPayloadSize
            let total = (data.count + payloadSize - 1) / payloadSize
            guard total > 0, total <= Int(UInt16.max) else { return }
            self.tileFrameIds[tile] &+= 1
            let fid = self.tileFrameIds[tile]
            let flags: UInt8 = (isKeyframe ? 1 : 0) | 2
            conn.batch {
                var offset = data.startIndex
                var idx: UInt16 = 0
                while offset < data.endIndex {
                    let end = min(offset + payloadSize, data.endIndex)
                    var datagram = Data(capacity: 10 + end - offset)
                    withUnsafeBytes(of: fid.bigEndian) { datagram.append(contentsOf: $0) }
                    withUnsafeBytes(of: idx.bigEndian) { datagram.append(contentsOf: $0) }
                    withUnsafeBytes(of: UInt16(total).bigEndian) { datagram.append(contentsOf: $0) }
                    datagram.append(flags)
                    datagram.append(UInt8(tile))
                    datagram.append(contentsOf: data[offset..<end])
                    conn.send(content: datagram, completion: .idempotent)
                    offset = end
                    idx &+= 1
                }
            }
            self.updateStats(bytes: data.count, frameAgeNs: DispatchTime.now().uptimeNanoseconds - timestamp,
                             countFrame: self.countsAsNewFrame(group))
        }
    }

    /// frameQueue only. Strips of one capture count once, matching the tablet's
    /// counter (it showed about 55 while this showed about 210 for 4 strips).
    private func countsAsNewFrame(_ group: TileFrameGroup) -> Bool {
        guard group.id != lastCountedTileGroup else { return false }
        lastCountedTileGroup = group.id
        return true
    }

    /// frameQueue only. TCP cannot lose a strip, but a slow receiver backs it up.
    private func sendTileFrameTCP(tile: Int, data: Data, timestamp: UInt64, isKeyframe: Bool, countFrame: Bool) {
        guard connectionReady, let connection else {
            tileTcpBroken.insert(tile)
            return
        }
        if !isKeyframe, tileTcpBroken.contains(tile) || tileTcpInFlight >= maxTileTcpInFlight {
            droppedFrames += 1
            tileTcpBroken.insert(tile)
            // Throttled: the encoder spaces strip IDRs anyway, and on a still
            // screen a request may be all that ever brings one.
            let now = DispatchTime.now().uptimeNanoseconds
            if now - (tileTcpKeyframeRequestNs[tile] ?? 0) >= 250_000_000 {
                tileTcpKeyframeRequestNs[tile] = now
                onTileKeyframeRequested?(tile)
            }
            return
        }
        tileTcpBroken.remove(tile)
        tileTcpInFlight += 1
        var header = Data([WireMessage.tileFrame, UInt8(tile), isKeyframe ? 1 : 0])
        appendFrameSize(data.count, to: &header)
        let generation = sendGeneration
        connection.batch {
            connection.send(content: header, completion: .contentProcessed { _ in })
            connection.send(content: data, completion: .contentProcessed { [weak self] _ in
                self?.frameQueue.async { [weak self] in
                    guard let self, self.sendGeneration == generation else { return }
                    self.tileTcpInFlight = max(0, self.tileTcpInFlight - 1)
                }
            })
        }
        updateStats(bytes: data.count, frameAgeNs: DispatchTime.now().uptimeNanoseconds - timestamp, countFrame: countFrame)
    }

    /// Fragment one encoded frame into ≤1200-byte datagrams and submit it
    /// immediately. No app-level timer or frame queue is used: fixed pacing
    /// proved counterproductive at 120Hz because scheduler jitter converted
    /// short scene-change bursts into a longer oscillating backlog.
    private func sendFrameUdp(_ frame: PendingFrame, over conn: NWConnection) {
        udpFrameId &+= 1
        let fid = udpFrameId
        let payloadSize = Self.udpPayloadSize
        let total = (frame.data.count + payloadSize - 1) / payloadSize
        guard total > 0, total <= Int(UInt16.max) else { return }
        udpInFlightFrames += 1
        let generation = sendGeneration

        conn.batch {
            var offset = 0
            var idx: UInt16 = 0
            while offset < frame.data.count {
                let end = min(offset + payloadSize, frame.data.count)
                var datagram = Data(capacity: 10 + end - offset)
                withUnsafeBytes(of: fid.bigEndian) { datagram.append(contentsOf: $0) }
                withUnsafeBytes(of: idx.bigEndian) { datagram.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt16(total).bigEndian) { datagram.append(contentsOf: $0) }
                datagram.append(frame.isKeyframe ? 1 : 0)
                datagram.append(0) // reserved
                datagram.append(contentsOf: frame.data[offset..<end])
                if Int(idx) == total - 1 {
                    // Completion bounds local submission, not remote delivery.
                    // One completion per frame avoids per-packet callback overhead.
                    conn.send(content: datagram, completion: .contentProcessed { [weak self, weak conn] error in
                        guard let self, let conn else { return }
                        self.frameQueue.async {
                            guard self.sendGeneration == generation, self.udpConnection === conn else { return }
                            self.udpInFlightFrames = max(0, self.udpInFlightFrames - 1)
                            self.refreshCaptureGate()
                        }
                        if error != nil { self.networkQueue.async {
                            guard self.udpConnection === conn else { return }
                            self.fallbackFromUDP(reason: "UDP send failed")
                        } }
                    })
                } else {
                    conn.send(content: datagram, completion: .idempotent)
                }
                offset = end
                idx &+= 1
            }
        }

        let sendAge = DispatchTime.now().uptimeNanoseconds - frame.timestamp
        updateStats(bytes: frame.data.count, frameAgeNs: sendAge)
    }

    private func makeTCPParameters(serviceClass: NWParameters.ServiceClass) -> NWParameters {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        // Keep the bulk video path and short control path in distinct QoS
        // classes. This affects local scheduling and packet markings on
        // compatible Wi-Fi networks.
        params.serviceClass = serviceClass

        // Accept clients on Apple peer-to-peer Wi-Fi. This only allows inbound
        // connections: nothing is advertised here, so it doesn't start AWDL.
        params.includePeerToPeer = true

        // Optimize TCP for low-latency streaming/control.
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
            tcpOptions.enableFastOpen = true
        }
        return params
    }

    private func handleConnection(_ newConnection: NWConnection) {
        debugLog("[\(self.diagnosticLabel)] New connection incoming from \(newConnection.endpoint)...")
        guard !isStopped else { newConnection.cancel(); return }
        let acceptedAtNs = DispatchTime.now().uptimeNanoseconds

        if newConnection.endpoint.isLoopback {
            admitLoopbackConnection(newConnection, acceptedAtNs: acceptedAtNs)
            return
        }

        activateConnection(newConnection, acceptedAtNs: acceptedAtNs)
    }

    private func admitLoopbackConnection(_ candidate: NWConnection, acceptedAtNs: UInt64) {
        let id = UUID()
        var didSendConfig = false
        pendingLoopbackConnections[id] = candidate
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            guard let self, let candidate, self.pendingLoopbackConnections[id] === candidate else { return }
            switch state {
            case .ready:
                // Real current clients advertise capabilities immediately.
                // Legacy clients send nothing until their display config.
                candidate.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self, weak candidate] data, _, complete, error in
                    guard let self, let candidate else { return }
                    // The legacy admission timer may have promoted this socket
                    // while its first read was still pending. Preserve that read.
                    if self.connection === candidate, self.pendingLoopbackConnections[id] == nil {
                        if let data, !data.isEmpty {
                            self.inputBuffer.append(data)
                            self.processInputBuffer(connection: candidate)
                        }
                        return
                    }
                    guard self.pendingLoopbackConnections[id] === candidate else { return }
                    if complete || error != nil {
                        self.pendingLoopbackConnections.removeValue(forKey: id)
                        candidate.cancel()
                    } else if let data, !data.isEmpty {
                        self.pendingLoopbackConnections.removeValue(forKey: id)
                        self.activateConnection(candidate, acceptedAtNs: acceptedAtNs,
                                                initialInput: data, configAlreadySent: didSendConfig)
                    }
                }

                // The deployed checklist waits 200ms for a config byte. Reply
                // within that window, but do not start capture or replace a
                // real client until the socket proves it is a stream client.
                self.networkQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self, weak candidate] in
                    guard let self, let candidate, self.pendingLoopbackConnections[id] === candidate else { return }
                    var reply = Data([WireMessage.displayConfig])
                    for value in [self.displayWidth, self.displayHeight, self.rotation] {
                        reply.append(contentsOf: withUnsafeBytes(of: Int32(value).bigEndian) { Data($0) })
                    }
                    didSendConfig = true
                    candidate.send(content: reply, completion: .contentProcessed { _ in })
                }

                // A legacy stream client stays connected after the config;
                // the checklist closes as soon as it reads the first byte.
                self.networkQueue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self, weak candidate] in
                    guard let self, let candidate, self.pendingLoopbackConnections[id] === candidate else { return }
                    self.pendingLoopbackConnections.removeValue(forKey: id)
                    self.activateConnection(candidate, acceptedAtNs: acceptedAtNs,
                                            configAlreadySent: didSendConfig)
                }
            case .failed, .cancelled:
                self.pendingLoopbackConnections.removeValue(forKey: id)
            default:
                break
            }
        }
        candidate.start(queue: networkQueue)
    }

    private func activateConnection(_ newConnection: NWConnection, acceptedAtNs: UInt64,
                                    initialInput: Data = Data(), configAlreadySent: Bool = false) {
        debugLog("[\(self.diagnosticLabel)] Activating stream connection (loopback=\(newConnection.endpoint.isLoopback))")

        // Clean up old connection properly
        if let oldConnection = connection {
            isReceiving = false
            oldConnection.cancel()
        }
        // Android starts its control socket while the video socket is still
        // being admitted. Preserve a control connection accepted *after* this
        // video socket; it belongs to the new session, not the previous one.
        if let oldControl = controlConnection, controlConnectionAcceptedAtNs < acceptedAtNs {
            isControlReceiving = false
            oldControl.cancel()
            controlConnection = nil
        }

        connectionReady = false
        // A delayed capability advertisement can arrive after the provisional
        // config. Re-send the negotiated config after those capabilities so
        // codec/bit-depth announcements still precede decoder setup.
        earlyDisplayConfigSent = configAlreadySent && initialInput.isEmpty
        clientSupportsFrameMetadata = false
        extensionRequested = false
        extensionAnswered = false
        extensionCapabilitiesReceived = false
        decoderWidth = nil
        decoderHeight = nil
        clientIsAvcOnly = false
        clientSupportsMain10 = false
        clientBitDepthNegotiation = false
        selectedBitDepth = 8
        clientSupportsTargetFps = false
        clientSupportsRenderSize = false
        clientRenderWidth = nil
        clientRenderHeight = nil
        renderSizeNegotiationTimedOut = false
        startupPreparationInProgress = false
        capabilityRevision = 0
        startupCodecSent = false
        activeStreamReconfigurationInProgress = false
        // New TCP session: drop any previous UDP path. The (re)connecting
        // client re-hellos and re-activates it if supported.
        udpConnection?.cancel()
        udpConnection = nil
        udpFrameId = 0
        udpInFlightFrames = 0
        udpLeaseTimer?.cancel(); udpLeaseTimer = nil
        udpSessionToken = WirelessAuth.generateToken()
        udpV2Allowed = false; udpV2Disabled = false; udpLastHelloNs = 0
        clientSupportsTiles = false
        clientSyncsTiles = false
        clientAcceptsTcpTiles = false
        frameQueue.async { [weak self] in
            guard let self else { return }
            self.udpActive = false
            self.updateTileMode(notify: false)
            self.captureGate.update(tcpFrames: 0, pending: false, udp: false)
            self.statsRateWindow.reset()
            self.totalFrameAgeNs = 0
            self.profiledFrameCount = 0
        }
        waitingForSyncFrame = true
        sendGeneration &+= 1
        udpInFlightFrames = 0
        sendInFlightCount = 0
        tileTcpInFlight = 0
        tileTcpBroken.removeAll()
        tileTcpKeyframeRequestNs.removeAll()
        pendingFrame = nil
        lastSyncRecoveryRequestNs = 0
        inputBuffer.removeAll(keepingCapacity: true)
        if controlConnection == nil { controlInputBuffer.removeAll(keepingCapacity: true) }
        connection = newConnection
        droppedFrames = 0

        connection?.stateUpdateHandler = { [weak self, diagnosticLabel = diagnosticLabel] state in
            debugLog("[\(diagnosticLabel)] Connection state: \(state)")
            switch state {
            case .ready:
                self?.onConnectionReady(newConnection)
            case .failed(let error):
                debugLog("[\(diagnosticLabel)] Connection failed: \(error)")
                self?.endVideoConnection(newConnection)
            case .cancelled:
                debugLog("[\(diagnosticLabel)] Connection cancelled")
                self?.endVideoConnection(newConnection)
            default:
                break
            }
        }

        if case .setup = newConnection.state {
            newConnection.start(queue: networkQueue)
        } else {
            onConnectionReady(newConnection)
        }
        if !initialInput.isEmpty {
            networkQueue.async { [weak self, weak newConnection] in
                guard let self, let newConnection, self.connection === newConnection else { return }
                self.inputBuffer.append(initialInput)
                self.processInputBuffer(connection: newConnection)
            }
        }
    }

    /// Invalidate identity before delivering disconnect. Delayed startup work
    /// must not resurrect a cancelled connection or announce it twice.
    private func endVideoConnection(_ ended: NWConnection) {
        guard connection === ended else { return }
        connection = nil
        connectionReady = false
        startupPreparationInProgress = false
        isReceiving = false
        udpLeaseTimer?.cancel(); udpLeaseTimer = nil
        let oldUDP = udpConnection; udpConnection = nil; oldUDP?.cancel()
        frameQueue.async { [weak self] in
            guard let self, self.connection == nil else { return }
            self.udpActive = false; self.udpInFlightFrames = 0
            self.updateTileMode(notify: false)
            self.pendingFrame = nil
            self.refreshCaptureGate()
        }
        onClientDisconnected?()
    }

    private func handleControlConnection(_ newConnection: NWConnection) {
        debugLog("New control connection incoming...")

        if let oldControl = controlConnection {
            isControlReceiving = false
            oldControl.cancel()
        }

        controlConnection = newConnection
        controlConnectionAcceptedAtNs = DispatchTime.now().uptimeNanoseconds
        controlInputBuffer.removeAll(keepingCapacity: true)

        newConnection.stateUpdateHandler = { [weak self] state in
            debugLog("Control connection state: \(state)")
            switch state {
            case .ready:
                self?.onControlConnectionReady(newConnection)
            case .failed(let error):
                debugLog("Control connection failed: \(error)")
                if self?.controlConnection === newConnection {
                    self?.isControlReceiving = false
                }
            case .cancelled:
                debugLog("Control connection cancelled")
                if self?.controlConnection === newConnection {
                    self?.isControlReceiving = false
                }
            default:
                break
            }
        }

        newConnection.start(queue: networkQueue)
    }

    private func onConnectionReady(_ conn: NWConnection) {
        if conn.endpoint.isLoopback {
            debugLog("Client connected via loopback (USB) — skipping auth")
            beginExistingProtocol(on: conn)
            return
        }
        guard let expected = expectedAuthToken else {
            debugLog("Rejecting non-loopback client: wireless mode not active")
            conn.cancel()
            return
        }
        debugLog("Client connected via LAN — running auth handshake")
        runAuthHandshake(connection: conn, expectedToken: expected, notifyPaired: true) { [weak self, weak conn] _ in
            guard let self = self, let conn = conn else { return }
            self.beginExistingProtocol(on: conn)
        }
    }

    private func onControlConnectionReady(_ conn: NWConnection) {
        if conn.endpoint.isLoopback {
            debugLog("Control client connected via loopback (USB) — skipping auth")
            beginControlProtocol(on: conn)
            return
        }
        guard let expected = expectedAuthToken else {
            debugLog("Rejecting non-loopback control client: wireless mode not active")
            conn.cancel()
            return
        }
        debugLog("Control client connected via LAN — running auth handshake")
        runAuthHandshake(connection: conn, expectedToken: expected, notifyPaired: false) { [weak self, weak conn] _ in
            guard let self = self, let conn = conn else { return }
            self.beginControlProtocol(on: conn)
        }
    }

    private func beginExistingProtocol(on conn: NWConnection) {
        startReceivingTouch()

        // Give new clients a short chance to opt in before the first frame.
        // Legacy clients send no capability message, so we continue shortly
        // after this window with the old frame type.
        networkQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self, weak conn] in
            guard let self = self, let conn = conn else { return }
            self.finishProtocolStartup(on: conn)
        }
    }

    // Capabilities may arrive after the legacy timeout, or during asynchronous
    // encoder preparation. Pause provisionally and discard stale preparation
    // results; never freeze the first fallback size for the whole connection.
    private func capabilitiesChanged() {
        capabilityRevision &+= 1
        if connectionReady {
            earlyDisplayConfigSent = false
            _ = beginStreamReconfiguration()
            debugLog("Late client capabilities — renegotiating stream")
        }
    }

    private func finishProtocolStartup(on conn: NWConnection) {
        guard connection === conn, !isStopped, !connectionReady,
              !startupPreparationInProgress else { return }

        if extensionRequested && !extensionAnswered { return }

        // A capable client answers immediately after receiving type 14. Hold
        // display config until then, with a bounded fallback for broken peers.
        if clientSupportsRenderSize,
           (clientRenderWidth == nil || clientRenderHeight == nil),
           !renderSizeNegotiationTimedOut {
            return
        }

        let codec: StreamCodec = clientIsAvcOnly ? .h264 : .hevc
        if clientIsAvcOnly, !startupCodecSent {
            // Safe to send: this client opted in via type 9. Must precede the
            // display config so the client knows the codec before it sizes
            // and configures its decoder.
            let msg = Data([WireMessage.codecSelected, codec.wireId])
            conn.send(content: msg, completion: .contentProcessed { _ in })
            debugLog("Sent codecSelected: H.264")
            startupCodecSent = true
        }

        startupPreparationInProgress = true
        let revision = capabilityRevision
        if let prepare = onStreamPreparationRequested {
            let limits = StreamExtension.intersect(rendererWidth: clientRenderWidth, rendererHeight: clientRenderHeight,
                                                   decoderWidth: decoderWidth, decoderHeight: decoderHeight)
            let width = limits.0
            let height = limits.1
            let tenBit = clientSupportsMain10 && codec == .hevc && !Self.prefersEightBit
            prepare(codec, tenBit ? 10 : 8, width, height) { [weak self, weak conn] width, height, depth in
                guard let self, let conn else { return }
                self.networkQueue.async {
                    guard self.connection === conn, !self.isStopped, !self.connectionReady else { return }
                    self.startupPreparationInProgress = false
                    guard revision == self.capabilityRevision else {
                        self.finishProtocolStartup(on: conn)
                        return
                    }
                    guard width > 0, height > 0 else {
                        debugLog("Negotiated stream preparation failed — closing client")
                        conn.cancel()
                        return
                    }
                    self.selectedBitDepth = depth
                    self.activeStreamReconfigurationInProgress = false
                    self.setDisplaySize(width: width, height: height, rotation: self.rotation)
                    self.completeProtocolStartup(on: conn, codec: codec)
                }
            }
        } else {
            // Legacy host integration path.
            onCodecNegotiated?(codec)
            startupPreparationInProgress = false
            completeProtocolStartup(on: conn, codec: codec)
        }
    }

    /// One-way downgrade per connection. Never retry a failing Main10 decoder
    /// in a loop; a new connection can probe again.
    func requestEightBitFallback() {
        networkQueue.async { [weak self] in
            guard let self, self.clientSupportsMain10,
                  let connection = self.connection, self.connectionReady else { return }
            self.clientSupportsMain10 = false
            self.beginStreamReconfiguration()
            self.finishProtocolStartup(on: connection)
        }
    }

    private func completeProtocolStartup(on conn: NWConnection, codec: StreamCodec) {
        guard connection === conn, !isStopped, !connectionReady else { return }

        // Before the display config: the client initializes its decoder when
        // the display config arrives, so the fps target must already be known.
        if clientSupportsTargetFps {
            let fps = UInt8(clamping: targetFps)
            conn.send(content: Data([WireMessage.targetFps, fps]), completion: .contentProcessed { _ in })
            debugLog("Sent targetFps: \(fps)")
        }

        if clientBitDepthNegotiation {
            conn.send(content: Data([WireMessage.bitDepthSelected, UInt8(selectedBitDepth)]), completion: .contentProcessed { _ in })
            debugLog("Sent bitDepthSelected: \(selectedBitDepth)")
        }
        debugLog("Client connected - sending display config first")
        if !earlyDisplayConfigSent {
            sendDisplaySize()
        } else {
            debugLog("Client already received display config during USB admission")
        }
        connectionReady = true
        frameQueue.async { [weak self] in self?.updateTileMode() }
        debugLog(
            "Connection ready for frames (metadata=\(clientSupportsFrameMetadata ? "on" : "off"), " +
                "codec=\(codec), clientRender=\(clientRenderWidth ?? 0)x\(clientRenderHeight ?? 0), " +
                "stream=\(displayWidth)x\(displayHeight))"
        )
        onClientConnected?()
    }

    private func runAuthHandshake(
        connection conn: NWConnection,
        expectedToken: Data,
        notifyPaired: Bool,
        onAuthorized: @escaping (String) -> Void
    ) {
        // Read fixed prefix [magic 4][token 32][name_len 1] = 37 bytes.
        conn.receive(minimumIncompleteLength: HandshakeCodec.fixedPrefixLen,
                     maximumLength: HandshakeCodec.fixedPrefixLen) { [weak self] prefixData, _, _, error in
            guard let self = self else { return }
            if let error = error {
                debugLog("Auth read error: \(error)")
                conn.cancel()
                return
            }
            guard let prefix = prefixData, prefix.count == HandshakeCodec.fixedPrefixLen else {
                self.sendAuthResponse(conn, status: .invalidMagic, thenClose: true)
                return
            }
            let prefixBytes = Array(prefix)
            guard Array(prefixBytes[0..<4]) == HandshakeCodec.requestMagic else {
                self.sendAuthResponse(conn, status: .invalidMagic, thenClose: true)
                return
            }
            let nameLen = Int(prefixBytes[36])
            guard (1...64).contains(nameLen) else {
                self.sendAuthResponse(conn, status: .invalidName, thenClose: true)
                return
            }
            // Read variable name.
            conn.receive(minimumIncompleteLength: nameLen, maximumLength: nameLen) { nameData, _, _, error in
                if let error = error {
                    debugLog("Auth name read error: \(error)")
                    conn.cancel()
                    return
                }
                guard let nameData = nameData, nameData.count == nameLen else {
                    self.sendAuthResponse(conn, status: .invalidName, thenClose: true)
                    return
                }
                let full = prefix + nameData
                do {
                    let parsed = try HandshakeCodec.parseRequest(full)
                    if WirelessAuth.validate(parsed.token, expected: expectedToken) {
                        debugLog("Wireless auth OK — device: \(parsed.deviceName)")
                        self.sendAuthResponse(conn, status: .ok, thenClose: false)
                        if notifyPaired {
                            self.onWirelessClientPaired?(parsed.deviceName)
                        }
                        onAuthorized(parsed.deviceName)
                    } else {
                        debugLog("Wireless auth rejected: token mismatch")
                        self.sendAuthResponse(conn, status: .invalidToken, thenClose: true)
                    }
                } catch HandshakeError.invalidMagic {
                    self.sendAuthResponse(conn, status: .invalidMagic, thenClose: true)
                } catch HandshakeError.invalidName {
                    self.sendAuthResponse(conn, status: .invalidName, thenClose: true)
                } catch {
                    self.sendAuthResponse(conn, status: .invalidMagic, thenClose: true)
                }
            }
        }
    }

    private func sendAuthResponse(_ conn: NWConnection, status: HandshakeStatus, thenClose: Bool) {
        let bytes = HandshakeCodec.encodeResponse(status: status)
        conn.send(content: bytes, completion: .contentProcessed { _ in
            if thenClose {
                debugLog("Auth rejected (\(status)), closing connection")
                conn.cancel()
            }
        })
    }

    func hasDisplaySize(width: Int, height: Int, rotation: Int) -> Bool {
        displayWidth == width && displayHeight == height && self.rotation == rotation
    }

    func setDisplaySize(width: Int, height: Int, rotation: Int = 0) {
        displayWidth = width
        displayHeight = height
        self.rotation = rotation
    }

    /// Pause video payloads while capture and VideoToolbox switch dimensions.
    /// Control traffic remains live, so decoder recovery requests still work.
    @discardableResult
    func beginStreamReconfiguration() -> Bool {
        guard connectionReady else { return false }
        connectionReady = false
        activeStreamReconfigurationInProgress = true
        waitingForSyncFrame = true
        pendingFrame = nil
        sendGeneration &+= 1
        udpInFlightFrames = 0
        sendInFlightCount = 0
        captureGate.update(tcpFrames: 0, pending: false, udp: false)
        debugLog("Paused video for negotiated stream reconfiguration")
        return true
    }

    func cancelStreamReconfiguration() {
        guard activeStreamReconfigurationInProgress else { return }
        activeStreamReconfigurationInProgress = false
        connectionReady = true
        waitingForSyncFrame = true
        onKeyframeRequested?(true)
    }

    /// Publish a profile-driven size change only after capture and encoder have
    /// switched. The Android client will rebuild MediaCodec before accepting
    /// the new keyframe.
    func updateDisplaySize(width: Int, height: Int, rotation: Int = 0, bitDepth: Int? = nil) {
        if let bitDepth, bitDepth != selectedBitDepth {
            selectedBitDepth = bitDepth
            if clientBitDepthNegotiation {
                connection?.send(content: Data([WireMessage.bitDepthSelected, UInt8(bitDepth)]),
                    completion: .contentProcessed { _ in })
            }
        }
        setDisplaySize(width: width, height: height, rotation: rotation)
        if activeStreamReconfigurationInProgress {
            activeStreamReconfigurationInProgress = false
            waitingForSyncFrame = true
            sendDisplaySize()
            connectionReady = true
            onKeyframeRequested?(true)
            debugLog("Resumed video with negotiated display config: \(width)x\(height) @ \(rotation)°")
        } else if connectionReady {
            waitingForSyncFrame = true
            sendDisplaySize()
            debugLog("Updated negotiated display config: \(width)x\(height) @ \(rotation)°")
        }
    }

    /// Update rotation and send to connected client
    func updateRotation(_ rotation: Int) {
        self.rotation = rotation
        sendDisplaySize() // Re-send display config with new rotation
    }

    func sendDisplaySize() {
        guard let connection = connection else { return }

        var data = Data()
        data.append(WireMessage.displayConfig) // Type: Display size + rotation
        data.append(contentsOf: withUnsafeBytes(of: Int32(displayWidth).bigEndian) { Data($0) })
        data.append(contentsOf: withUnsafeBytes(of: Int32(displayHeight).bigEndian) { Data($0) })
        data.append(contentsOf: withUnsafeBytes(of: Int32(rotation).bigEndian) { Data($0) })

        connection.send(content: data, completion: .contentProcessed { _ in })
        debugLog("Sent display config: \(displayWidth)x\(displayHeight) @ \(rotation)°")
    }

    private func startReceivingTouch() {
        guard !isReceiving else {
            debugLog("Already receiving touch events")
            return
        }
        isReceiving = true
        debugLog("Starting input receive loop... (touch=\(touchEnabled ? "on" : "off"))")

        // Use loop-based pattern instead of recursion to prevent stack overflow
        receiveQueue.async { [weak self] in
            self?.touchReceiveLoop()
        }
    }

    private func touchReceiveLoop() {
        guard let connection = connection, isReceiving, !isStopped else {
            isReceiving = false
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] data, _, isComplete, error in
            guard let self = self, self.connection === connection,
                  self.isReceiving, !self.isStopped else { return }

            if error != nil || isComplete {
                self.isReceiving = false
                self.inputBuffer.removeAll(keepingCapacity: true)
                // EOF need not transition NWConnection out of .ready. Cancel
                // explicitly so the disconnect callback parks capture even
                // when UDP video would otherwise continue indefinitely.
                self.endVideoConnection(connection)
                connection.cancel()
                return
            }

            if let data = data, !data.isEmpty {
                self.inputBuffer.append(data)
                self.processInputBuffer(connection: connection)
            }

            self.receiveQueue.async {
                self.touchReceiveLoop()
            }
        }
    }

    private func beginControlProtocol(on conn: NWConnection) {
        guard controlConnection === conn, !isStopped else { return }
        startReceivingControl()
        debugLog("Control connection ready for ping/touch/keyframe")
    }

    private func startReceivingControl() {
        guard !isControlReceiving else {
            debugLog("Already receiving control events")
            return
        }
        isControlReceiving = true
        debugLog("Starting control receive loop... (touch=\(touchEnabled ? "on" : "off"))")

        controlQueue.async { [weak self] in
            self?.controlReceiveLoop()
        }
    }

    private func controlReceiveLoop() {
        guard let controlConnection = controlConnection, isControlReceiving, !isStopped else {
            isControlReceiving = false
            return
        }

        controlConnection.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] data, _, isComplete, error in
            guard let self = self, self.isControlReceiving, !self.isStopped else { return }

            if error != nil || isComplete {
                self.isControlReceiving = false
                self.controlInputBuffer.removeAll(keepingCapacity: true)
                return
            }

            if let data = data, !data.isEmpty {
                self.controlInputBuffer.append(data)
                self.processControlInputBuffer(connection: controlConnection)
            }

            self.controlQueue.async {
                self.controlReceiveLoop()
            }
        }
    }

    private func processControlInputBuffer(connection: NWConnection) {
        while let msgType = controlInputBuffer.first {
            switch msgType {
            case WireMessage.touchEvent:
                guard controlInputBuffer.count >= 2 else { return }

                let pointerCount = Int(controlInputByte(at: 1))
                guard pointerCount == 1 || pointerCount == 2 else {
                    debugLog("Invalid control touch pointer count: \(pointerCount)")
                    consumeControlInputBytes(1)
                    continue
                }

                let expectedSize = 2 + pointerCount * 8 + 4
                guard controlInputBuffer.count >= expectedSize else { return }

                let message = Data(controlInputBuffer.prefix(expectedSize))
                consumeControlInputBytes(expectedSize)

                if touchEnabled {
                    handleTouchMessage(message, pointerCount: pointerCount)
                }

            case WireMessage.ping:
                guard controlInputBuffer.count >= 9 else { return }

                let clientTimestamp = Data(controlInputBuffer.dropFirst().prefix(8))
                consumeControlInputBytes(9)

                var pong = Data(capacity: 9)
                pong.append(WireMessage.pong)
                pong.append(clientTimestamp)
                connection.send(content: pong, completion: .contentProcessed { _ in })

            case WireMessage.keyframeRequest:
                guard controlInputBuffer.count >= 2 else { return }

                let flags = controlInputByte(at: 1)
                consumeControlInputBytes(2)
                onKeyframeRequested?((flags & 1) != 0)

            default:
                debugLog("Unknown control input type: \(msgType)")
                consumeControlInputBytes(1)
            }
        }
    }

    private func processInputBuffer(connection: NWConnection) {
        while let msgType = inputBuffer.first {
            switch msgType {
            case WireMessage.touchEvent:
                // Touch event: 1 type + 1 pointerCount + N*(4x+4y) + 4 action.
                // 1 finger: 14 bytes, 2 fingers: 22 bytes.
                guard inputBuffer.count >= 2 else { return }

                let pointerCount = Int(inputByte(at: 1))
                guard pointerCount == 1 || pointerCount == 2 else {
                    debugLog("Invalid touch pointer count: \(pointerCount)")
                    consumeInputBytes(1)
                    continue
                }

                let expectedSize = 2 + pointerCount * 8 + 4
                guard inputBuffer.count >= expectedSize else { return }

                let message = Data(inputBuffer.prefix(expectedSize))
                consumeInputBytes(expectedSize)

                // Drop early if host has touch disabled, after consuming exactly
                // this touch frame so coalesced ping/keyframe messages survive.
                if touchEnabled {
                    handleTouchMessage(message, pointerCount: pointerCount)
                }

            case WireMessage.ping:
                // Ping from client: echo back as pong (type=5) with client's timestamp.
                guard inputBuffer.count >= 9 else { return }

                let clientTimestamp = Data(inputBuffer.dropFirst().prefix(8))
                consumeInputBytes(9)

                var pong = Data(capacity: 9)
                pong.append(WireMessage.pong) // Type: Pong
                pong.append(clientTimestamp)
                let response = pong
                // Video headers and payloads are separate sends on frameQueue.
                // A fallback pong on another queue could land between them and
                // make Android interpret a payload byte as a message type.
                frameQueue.async { [weak self, weak connection] in
                    guard let self, let connection, self.connection === connection else { return }
                    connection.send(content: response, completion: .contentProcessed { _ in })
                }

            case WireMessage.keyframeRequest:
                // Keyframe request from Android decoder. The client sends a
                // two-byte message: type + flags.
                guard inputBuffer.count >= 2 else { return }

                let flags = inputByte(at: 1)
                consumeInputBytes(2)
                onKeyframeRequested?((flags & 1) != 0)

            case 19:
                consumeInputBytes(1)
                if !extensionRequested {
                    capabilitiesChanged()
                    extensionRequested = true
                    if let hello = StreamExtension.encode(["version": 1, "kind": "hello", "fps": targetFps, "width": displayWidth, "height": displayHeight,
                        "udpVideo": 2, "udpPort": Int(udpPort), "udpToken": udpSessionToken.base64EncodedString(),
                        "tiles": TileEncoder.maxStripCount]) {
                        connection.send(content: hello, completion: .contentProcessed { _ in })
                    }
                    networkQueue.asyncAfter(deadline: .now() + .milliseconds(750)) { [weak self, weak connection] in
                        guard let self, let connection, self.connection === connection,
                              !self.extensionAnswered else { return }
                        self.extensionAnswered = true
                        debugLog("Extension capability timeout; using legacy negotiation")
                        self.finishProtocolStartup(on: connection)
                    }
                }

            case 20:
                guard extensionRequested else { connection.cancel(); return }
                guard inputBuffer.count >= 7 else { return }
                guard Data(inputBuffer.dropFirst().prefix(4)) == StreamExtension.magic else {
                    connection.cancel(); return
                }
                let count = Int(inputByte(at: 5)) * 256 + Int(inputByte(at: 6))
                guard (1...4096).contains(count) else { connection.cancel(); return }
                guard inputBuffer.count >= 7 + count else { return }
                let object = StreamExtension.decodeBody(Data(inputBuffer.dropFirst(7).prefix(count)))
                consumeInputBytes(7 + count)
                if let object {
                    switch object["kind"] as? String {
                    case "capabilities":
                        if !extensionCapabilitiesReceived {
                            extensionCapabilitiesReceived = true
                            capabilitiesChanged()
                            extensionAnswered = true
                            udpV2Allowed = object["udpVideo"] as? Int == 2
                            // Any UDP receiver (v2 iPad or legacy-hello Android) may opt in.
                            clientSupportsTiles = object["tiles"] as? Int == TileEncoder.maxStripCount
                            clientSyncsTiles = object["tileSync"] as? Int == 1
                            clientAcceptsTcpTiles = object["tileTcp"] as? Int == 1
                            if let w = object["decodeWidth"] as? Int, let h = object["decodeHeight"] as? Int,
                               (320...16384).contains(w), (320...16384).contains(h) {
                                decoderWidth = w; decoderHeight = h
                                debugLog("Declared decoder limit at \(targetFps)fps: \(w)x\(h); not a throughput measurement")
                            }
                            if let id = object["deviceID"] as? String, UUID(uuidString: id) != nil {
                                onDeviceIdentified?(id)
                            }
                            finishProtocolStartup(on: connection)
                        }
                    case "tileKeyframe":
                        if let tile = object["tile"] as? Int, (0..<TileEncoder.maxStripCount).contains(tile) {
                            onTileKeyframeRequested?(tile)
                        }
                    case "transport":
                        if object["mode"] as? String == "tcp", udpV2Allowed {
                            udpV2Disabled = true
                            fallbackFromUDP(reason: "receiver requested reliable fallback")
                        }
                    case "telemetry":
                        if connectionReady, let feedback = ReceiverFeedback(object) {
                            debugLog("Receiver[\(diagnosticLabel)]: decoded=\(feedback.decodedFPS)fps age=\(feedback.decodeAgeMs)ms pending=\(feedback.pending)")
                            debugLog("Transport[\(diagnosticLabel)]: mode=\(feedback.transport) packets=\(feedback.packets) missing=\(feedback.missingFragments) losses=\(feedback.lossEvents) assemblyMs=\(feedback.assemblyMs) assemblyMaxMs=\(feedback.assemblyMaxMs) decodeDrops=\(feedback.decodeQueueDrops) presentationStage=\(feedback.presentationStage) presentationFps=\(feedback.presentationFPS) presentationJitterMs=\(feedback.presentationJitterMs)")
                            if let stages = ReceiverStageTimings(object) {
                                debugLog(String(format: "Stages[%@]: n=%d total=%.1fms max=%.1fms decode=%.1f gate=%.1f mainQueue=%.1f drawWait=%.1f drawable=%.1f render=%.1f present=%.1f ping=%@ groups=%d/%d partial",
                                                diagnosticLabel, stages.count, stages.totalMs, stages.totalMaxMs, stages.decodeMs, stages.gateMs, stages.mainQueueMs,
                                                stages.drawWaitMs, stages.drawableMs, stages.renderMs, stages.presentMs,
                                                stages.pingMs.map { String(format: "%.1f", $0) } ?? "?",
                                                stages.groupsPartial, stages.groupsComplete + stages.groupsPartial))
                            }
                            // Android only: why strips were given up, and its Wi-Fi lock.
                            if let wifiLock = object["wifiLock"] as? String {
                                func count(_ key: String) -> Int { object[key] as? Int ?? 0 }
                                debugLog("LossReasons[\(diagnosticLabel)]: gapWaited=\(count("lossGapWaited")) gapSkipped=\(count("lossGapSkipped")) deadline=\(count("lossDeadline")) other=\(count("lossOther")) lateFragments=\(count("lateFragments")) deadlineMs=\(count("udpDeadlineMs")) decoderOverflow=\(count("recoverOverflow")) decodeErrors=\(count("recoverDecodeError")) wifiLock=\(wifiLock.prefix(32))")
                            }
                            onReceiverTelemetry?(feedback.decodedFPS, feedback.decodeAgeMs, feedback.pending)
                            onReceiverFeedback?(feedback)
                        }
                    default: break
                    }
                }

            case WireMessage.clientSupportsFrameMetadata:
                // One-byte opt-in from newer clients. Keeping this payload-free
                // lets older hosts safely ignore it without misaligning input.
                consumeInputBytes(1)
                if !clientSupportsFrameMetadata {
                    capabilitiesChanged()
                    clientSupportsFrameMetadata = true
                    debugLog("Client supports video frame metadata")
                }
                finishProtocolStartup(on: connection)

            case WireMessage.clientMain10:
                consumeInputBytes(1)
                if !clientBitDepthNegotiation {
                    capabilitiesChanged()
                    clientBitDepthNegotiation = true
                    clientSupportsMain10 = true
                }

            case WireMessage.clientNeedsEightBit:
                consumeInputBytes(1)
                requestEightBitFallback()

            case WireMessage.clientAvcOnly:
                // Payload-free opt-in (same convention as type 8): the client
                // has no HEVC decoder, stream H.264 instead. Clients send this
                // BEFORE type 8, so it lands before finishProtocolStartup runs.
                consumeInputBytes(1)
                if !clientIsAvcOnly {
                    capabilitiesChanged()
                    clientIsAvcOnly = true
                    debugLog("Client is AVC-only — will negotiate H.264")
                }

            case WireMessage.clientSupportsTargetFps:
                // Payload-free opt-in: client wants the host's configured fps
                // as its render target. Sent BEFORE type 8 (like type 9).
                consumeInputBytes(1)
                if !clientSupportsTargetFps {
                    capabilitiesChanged()
                    clientSupportsTargetFps = true
                    debugLog("Client supports target fps")
                }

            case WireMessage.clientSupportsRenderSize:
                consumeInputBytes(1)
                if !clientSupportsRenderSize {
                    capabilitiesChanged()
                    clientSupportsRenderSize = true
                    debugLog("Client supports render-size negotiation")
                    connection.send(
                        content: Data([WireMessage.requestRenderSize]),
                        completion: .contentProcessed { _ in }
                    )

                    let generation = sendGeneration
                    networkQueue.asyncAfter(deadline: .now() + .milliseconds(750)) { [weak self, weak connection] in
                        guard let self, let connection,
                              self.connection === connection,
                              self.sendGeneration == generation,
                              !self.connectionReady else { return }
                        if self.clientRenderWidth == nil || self.clientRenderHeight == nil {
                            self.renderSizeNegotiationTimedOut = true
                            debugLog("Client render-size response timed out — using host fallback")
                            self.finishProtocolStartup(on: connection)
                        }
                    }
                }

            case WireMessage.clientRenderSize:
                guard inputBuffer.count >= 9 else { return }
                let width = inputBuffer.withUnsafeBytes {
                    Int(Int32(bigEndian: $0.loadUnaligned(fromByteOffset: 1, as: Int32.self)))
                }
                let height = inputBuffer.withUnsafeBytes {
                    Int(Int32(bigEndian: $0.loadUnaligned(fromByteOffset: 5, as: Int32.self)))
                }
                consumeInputBytes(9)
                if (320...16_384).contains(width), (320...16_384).contains(height) {
                    if clientRenderWidth != width || clientRenderHeight != height { capabilitiesChanged() }
                    clientRenderWidth = width
                    clientRenderHeight = height
                    debugLog("Client renderer: \(width)x\(height)")
                } else {
                    renderSizeNegotiationTimedOut = true
                    debugLog("Ignoring invalid client renderer: \(width)x\(height)")
                }
                finishProtocolStartup(on: connection)

            default:
                debugLog("Unknown client input type: \(msgType)")
                consumeInputBytes(1)
            }
        }
    }

    private func handleTouchMessage(_ data: Data, pointerCount: Int) {
        let x1 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2, as: Float.self) }
        let y1 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: Float.self) }

        var x2: Float = 0
        var y2: Float = 0
        if pointerCount >= 2 {
            x2 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 10, as: Float.self) }
            y2 = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 14, as: Float.self) }
        }

        let actionOffset = 2 + pointerCount * 8
        let action = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: actionOffset, as: Int32.self) }

        DispatchQueue.main.async {
            self.onTouchEvent?(x1, y1, Int(action), pointerCount, x2, y2)
        }
    }

    private func inputByte(at offset: Int) -> UInt8 {
        inputBuffer[inputBuffer.index(inputBuffer.startIndex, offsetBy: offset)]
    }

    private func consumeInputBytes(_ count: Int) {
        let endIndex = inputBuffer.index(inputBuffer.startIndex, offsetBy: count)
        inputBuffer.removeSubrange(inputBuffer.startIndex..<endIndex)
    }

    private func controlInputByte(at offset: Int) -> UInt8 {
        controlInputBuffer[controlInputBuffer.index(controlInputBuffer.startIndex, offsetBy: offset)]
    }

    private func consumeControlInputBytes(_ count: Int) {
        let endIndex = controlInputBuffer.index(controlInputBuffer.startIndex, offsetBy: count)
        controlInputBuffer.removeSubrange(controlInputBuffer.startIndex..<endIndex)
    }

    func sendFrame(_ data: Data, timestamp: UInt64, isKeyframe: Bool = false) {
        frameQueue.async { [weak self] in
            guard let self = self else { return }
            defer { self.refreshCaptureGate() }
            guard self.connection != nil, !self.isStopped, self.connectionReady else { return }

            // Tile mode: strips go through sendTileFrame; a stray full frame
            // from the paused full-frame encoder must not reach the receiver.
            if self.tileModeActive { return }
            let frame = PendingFrame(data: data, timestamp: timestamp, isKeyframe: isKeyframe)

            // With short-GOP encoding, a fresh client must start on a keyframe —
            // sending P-frames before the first IDR would feed garbage to its decoder.
            if self.waitingForSyncFrame {
                guard frame.isKeyframe else {
                    self.enterSyncRecovery(reason: "waiting for sync frame")
                    return
                }
                self.waitingForSyncFrame = false
                debugLog("First keyframe sent to new client")
            }

            let ageNs = DispatchTime.now().uptimeNanoseconds - frame.timestamp
            if !frame.isKeyframe && ageNs > self.maxNonKeyframeSendAgeNs {
                self.enterSyncRecovery(reason: "stale encoded frame")
                return
            }

            // Wireless with a negotiated UDP path: fire-and-forget datagrams,
            // no in-flight window (there is nothing to queue behind).
            if self.udpActive, let udp = self.udpConnection {
                guard self.udpInFlightFrames < 2 else {
                    self.enterSyncRecovery(reason: "UDP submission backlog")
                    return
                }
                self.sendFrameUdp(frame, over: udp)
                return
            }

            // Keep only a very shallow Network.framework queue. Never silently
            // replace one encoded P-frame with a later P-frame: P-frames depend
            // on the previous decoded reference, so skipping them causes visible
            // trails until the next keyframe. If we must drop, force a keyframe
            // and wait for it instead.
            if self.sendInFlightCount >= self.maxSendInFlightFrames {
                self.timing.record("sendCapacityHit")
                self.timing.record("pendingBytes", value: UInt64(self.pendingFrame?.data.count ?? 0))
                if frame.isKeyframe {
                    self.pendingFrame = frame
                } else if self.pendingFrame == nil {
                    self.pendingFrame = frame
                } else if self.pendingFrame?.isKeyframe == true {
                    // Dropping this P-frame breaks the references of later
                    // P-frames even if the pending IDR is eventually sent.
                    self.enterSyncRecovery(reason: "reference dropped behind queued keyframe")
                } else {
                    self.enterSyncRecovery(reason: "encoded send backlog")
                }
                return
            }

            self.sendQueuedFrame(frame)
        }
    }

    private func sendQueuedFrame(_ frame: PendingFrame) {
        guard let connection = connection, !isStopped, connectionReady else {
            sendInFlightCount = 0
            pendingFrame = nil
            return
        }

        sendInFlightCount += 1
        timing.record("inFlight", value: UInt64(sendInFlightCount))
        timing.record("pending", value: pendingFrame == nil ? 0 : 1)
        timing.record("pendingBytes", value: UInt64(pendingFrame?.data.count ?? 0))
        let sendStart = DispatchTime.now().uptimeNanoseconds
        let generation = sendGeneration
        let header = makeFrameHeader(payloadSize: frame.data.count, timestamp: frame.timestamp, isKeyframe: frame.isKeyframe)

        // Zero-copy send: header and payload go out as two writes coalesced
        // in one batch. The old path memcpy'd the entire encoded frame into a
        // fresh packet buffer just to prepend a ≤14-byte header — at 120fps
        // that was tens of MB/s of pure copy overhead on the frame queue.
        connection.batch {
            connection.send(content: header, completion: .contentProcessed { _ in })
            connection.send(content: frame.data, completion: .contentProcessed { [weak self] error in
                guard let self = self else { return }
                let completedAt = DispatchTime.now().uptimeNanoseconds
                self.frameQueue.async {
                    guard self.sendGeneration == generation else { return }
                    defer { self.refreshCaptureGate() }
                    self.timing.record("contentProcessedNs", value: completedAt - sendStart)
                    self.timing.record("completionQueueWaitNs", value: DispatchTime.now().uptimeNanoseconds - completedAt)
                    self.timing.record(error == nil ? "sendCompleted" : "sendError")

                    self.sendInFlightCount = max(0, self.sendInFlightCount - 1)

                    if error != nil {
                        self.droppedFrames += 1
                    }

                    if let next = self.pendingFrame,
                       !self.isStopped,
                       self.connectionReady,
                       self.sendInFlightCount < self.maxSendInFlightFrames {
                        self.pendingFrame = nil
                        if DispatchTime.now().uptimeNanoseconds - next.timestamp > self.maxNonKeyframeSendAgeNs {
                            self.enterSyncRecovery(reason: "queued frame expired")
                        } else {
                            self.sendQueuedFrame(next)
                        }
                    }
                }
            })
        }

        // Track frame age at send time for pipeline profiling
        let sendAge = DispatchTime.now().uptimeNanoseconds - frame.timestamp
        updateStats(bytes: frame.data.count, frameAgeNs: sendAge)
    }

    private func enterSyncRecovery(reason: String) {
        droppedFrames += 1
        if pendingFrame != nil {
            droppedFrames += 1
        }
        pendingFrame = nil
        waitingForSyncFrame = true

        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastSyncRecoveryRequestNs >= syncRecoveryRequestIntervalNs {
            lastSyncRecoveryRequestNs = now
            debugLog("Sync[\(diagnosticLabel)]: \(reason) — requesting keyframe")
            onKeyframeRequested?(true)
        }
    }

    /// Frame header only — the payload is sent separately (zero-copy batch).
    private func makeFrameHeader(payloadSize: Int, timestamp: UInt64, isKeyframe: Bool) -> Data {
        if clientSupportsFrameMetadata {
            var header = Data(capacity: 14)
            header.append(WireMessage.videoFrameWithMetadata)
            appendFrameSize(payloadSize, to: &header)
            header.append(isKeyframe ? 1 : 0)
            var captureTimestamp = timestamp.bigEndian
            withUnsafeBytes(of: &captureTimestamp) { header.append(contentsOf: $0) }
            return header
        }

        // Keep legacy frame type 0 for clients that do not advertise
        // metadata support; remove after legacy clients age out.
        var header = Data(capacity: 5)
        header.append(WireMessage.legacyVideoFrame)
        appendFrameSize(payloadSize, to: &header)
        return header
    }

    private func appendFrameSize(_ size: Int, to packet: inout Data) {
        var frameSize = Int32(size).bigEndian
        withUnsafeBytes(of: &frameSize) { packet.append(contentsOf: $0) }
    }

    // Pipeline profiling: track frame age at send time
    private var totalFrameAgeNs: UInt64 = 0
    private var profiledFrameCount: UInt64 = 0

    private func updateStats(bytes: Int, frameAgeNs: UInt64 = 0, countFrame: Bool = true) {
        if frameAgeNs > 0 {
            totalFrameAgeNs += frameAgeNs
            profiledFrameCount += 1
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds

        if let sample = statsRateWindow.record(bytes: bytes, nowNs: nowNs, countFrame: countFrame) {
            onStats?(sample.fps, sample.mbps)

            // Log pipeline latency profile
            if profiledFrameCount > 0 {
                let avgAgeMs = Double(totalFrameAgeNs) / Double(profiledFrameCount) / 1_000_000.0
                debugLog("Pipeline[\(diagnosticLabel)]: \(String(format: "%.1f", sample.fps))fps, \(String(format: "%.1f", sample.mbps))Mbps, avg frame age: \(String(format: "%.1f", avgAgeMs))ms, dropped: \(droppedFrames)")
            }

            droppedFrames = 0
            totalFrameAgeNs = 0
            profiledFrameCount = 0
        }
    }

    func stop() {
        isStopped = true
        networkQueue.sync {
            for pending in pendingLoopbackConnections.values { pending.cancel() }
            pendingLoopbackConnections.removeAll()
        }
        isReceiving = false
        isControlReceiving = false
        // Wait for pending operations before cancelling
        frameQueue.sync {}
        receiveQueue.sync {}
        controlQueue.sync {}

        connection?.cancel()
        controlConnection?.cancel()
        // Through the tracker: the next start() waits until these ports are free.
        ListenerReleaseTracker.cancel(listener)
        ListenerReleaseTracker.cancel(controlListener)
        udpConnection?.cancel()
        udpLeaseTimer?.cancel(); udpLeaseTimer = nil
        ListenerReleaseTracker.cancel(udpListener)
        connection = nil
        controlConnection = nil
        listener = nil
        controlListener = nil
        udpConnection = nil
        udpListener = nil
        udpActive = false
        sendGeneration &+= 1
        udpInFlightFrames = 0
        sendInFlightCount = 0
        pendingFrame = nil
        lastSyncRecoveryRequestNs = 0
    }
}
