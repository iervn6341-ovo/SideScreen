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
    private let port: UInt16
    private var controlPort: UInt16 { port == UInt16.max ? port : port &+ 1 }
    private var listener: NWListener?
    private var controlListener: NWListener?
    private var connection: NWConnection?
    private var controlConnection: NWConnection?
    var onClientConnected: (() -> Void)?
    var onClientDisconnected: (() -> Void)?
    /// Fired once per connection during protocol startup, BEFORE the display
    /// config is sent, for every outcome (.hevc or .h264) — so the capture
    /// pipeline can also revert to HEVC after an AVC-only client goes away.
    var onCodecNegotiated: ((StreamCodec) -> Void)?
    /// Asynchronously prepares capture + encoder at the negotiated dimensions.
    /// Completion returns the exact dimensions that will be present in the SPS.
    var onStreamPreparationRequested: ((StreamCodec, Int?, Int?, @escaping (Int, Int) -> Void) -> Void)?
    // Touch callback: (x1, y1, action, pointerCount, x2, y2)
    var onTouchEvent: ((Float, Float, Int, Int, Float, Float) -> Void)?
    var onStats: ((Double, Double) -> Void)?
    var onKeyframeRequested: ((Bool) -> Void)?
    // Whether host wants to receive touch events from client. Ping/pong is
    // handled regardless. When false, incoming touch frames are dropped
    // immediately without parsing or dispatching to main queue.
    var touchEnabled: Bool = true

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
    private var udpFrameId: UInt32 = 0
    private static let udpHelloMagic: [UInt8] = Array("SSUD".utf8)
    private static let udpPayloadSize = 1200
    private var udpPort: UInt16 { port >= UInt16.max - 1 ? port : port + 2 }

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
    private var waitingForSyncFrame = false
    private var clientSupportsFrameMetadata = false
    private var clientIsAvcOnly = false
    private var clientSupportsTargetFps = false
    private var clientSupportsRenderSize = false
    private var clientRenderWidth: Int?
    private var clientRenderHeight: Int?
    private var renderSizeNegotiationTimedOut = false
    private var startupPreparationInProgress = false
    private var startupCodecSent = false
    private var activeStreamReconfigurationInProgress = false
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
    private var sendGeneration: UInt64 = 0
    private var lastSyncRecoveryRequestNs: UInt64 = 0

    init(port: UInt16) {
        self.port = port
    }

    func start() {
        isStopped = false
        do {
            let params = makeTCPParameters(serviceClass: .interactiveVideo)

            listener = try NWListener(using: params, on: NWEndpoint.Port(integerLiteral: port))

            listener?.newConnectionHandler = { [weak self] newConnection in
                self?.handleConnection(newConnection)
            }

            listener?.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    debugLog("TCP Server listening on port \(self.port)")
                case .failed(let error):
                    debugLog("Server failed: \(error)")
                default:
                    break
                }
            }

            listener?.start(queue: networkQueue)

            if controlPort != port {
                // Keep touch, ping/pong, and recovery requests out of the
                // video access class. On Wi-Fi this lets short control packets
                // jump ahead of a burst of UDP video datagrams.
                let controlParams = makeTCPParameters(serviceClass: .signaling)
                controlListener = try NWListener(using: controlParams, on: NWEndpoint.Port(integerLiteral: controlPort))
                controlListener?.newConnectionHandler = { [weak self] newConnection in
                    self?.handleControlConnection(newConnection)
                }
                controlListener?.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        debugLog("Control TCP server listening on port \(self.controlPort)")
                    case .failed(let error):
                        debugLog("Control server failed: \(error)")
                    default:
                        break
                    }
                }
                controlListener?.start(queue: networkQueue)
            }

            // UDP video path is wireless-only (USB/loopback keeps TCP).
            if expectedAuthToken != nil {
                startUdpVideoListener()
            }
        } catch {
            debugLog("Failed to start server: \(error)")
        }
    }

    private func startUdpVideoListener() {
        do {
            let params = NWParameters.udp
            params.allowLocalEndpointReuse = true
            params.serviceClass = .interactiveVideo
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
                    self.udpConnection = nil
                    self.frameQueue.async { self.udpActive = false }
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

            if let data,
               data.count == 4 + 32,
               Array(data.prefix(4)) == Self.udpHelloMagic,
               let expected = self.expectedAuthToken,
               WirelessAuth.validate(Data(data.dropFirst(4)), expected: expected) {
                if self.udpConnection !== conn {
                    self.udpConnection?.cancel()
                    self.udpConnection = conn
                    debugLog("UDP video path active (authenticated hello from \(conn.endpoint))")
                }
                self.frameQueue.async { self.udpActive = true }
            }

            // Keep listening: the client re-hellos every ~2s as keepalive.
            self.receiveUdpHello(on: conn)
        }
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
                // Duplicate delivery is harmless (the client de-duplicates by
                // fragment index), so no per-datagram completion closure is needed.
                conn.send(content: datagram, completion: .idempotent)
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

        // Optimize TCP for low-latency streaming/control.
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.noDelay = true
            tcpOptions.enableFastOpen = true
        }
        return params
    }

    private func handleConnection(_ newConnection: NWConnection) {
        debugLog("New connection incoming...")

        // Clean up old connection properly
        if let oldConnection = connection {
            isReceiving = false
            oldConnection.cancel()
        }
        if let oldControl = controlConnection {
            isControlReceiving = false
            oldControl.cancel()
        }

        connectionReady = false
        clientSupportsFrameMetadata = false
        clientIsAvcOnly = false
        clientSupportsTargetFps = false
        clientSupportsRenderSize = false
        clientRenderWidth = nil
        clientRenderHeight = nil
        renderSizeNegotiationTimedOut = false
        startupPreparationInProgress = false
        startupCodecSent = false
        activeStreamReconfigurationInProgress = false
        // New TCP session: drop any previous UDP path. The (re)connecting
        // client re-hellos and re-activates it if supported.
        udpConnection?.cancel()
        udpConnection = nil
        udpFrameId = 0
        frameQueue.async { [weak self] in
            guard let self else { return }
            self.udpActive = false
            self.statsRateWindow.reset()
            self.totalFrameAgeNs = 0
            self.profiledFrameCount = 0
        }
        waitingForSyncFrame = true
        sendGeneration &+= 1
        sendInFlightCount = 0
        pendingFrame = nil
        lastSyncRecoveryRequestNs = 0
        inputBuffer.removeAll(keepingCapacity: true)
        controlInputBuffer.removeAll(keepingCapacity: true)
        connection = newConnection
        controlConnection = nil
        droppedFrames = 0

        connection?.stateUpdateHandler = { [weak self] state in
            debugLog("Connection state: \(state)")
            switch state {
            case .ready:
                self?.onConnectionReady(newConnection)
            case .failed(let error):
                debugLog("Connection failed: \(error)")
                if self?.connection === newConnection {
                    self?.onClientDisconnected?()
                }
            case .cancelled:
                debugLog("Connection cancelled")
                if self?.connection === newConnection {
                    self?.onClientDisconnected?()
                }
            default:
                break
            }
        }

        connection?.start(queue: networkQueue)
    }

    private func handleControlConnection(_ newConnection: NWConnection) {
        debugLog("New control connection incoming...")

        if let oldControl = controlConnection {
            isControlReceiving = false
            oldControl.cancel()
        }

        controlConnection = newConnection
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

    private func finishProtocolStartup(on conn: NWConnection) {
        guard connection === conn, !isStopped, !connectionReady,
              !startupPreparationInProgress else { return }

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
        if let prepare = onStreamPreparationRequested {
            prepare(codec, clientRenderWidth, clientRenderHeight) { [weak self, weak conn] width, height in
                guard let self, let conn else { return }
                self.networkQueue.async {
                    guard self.connection === conn, !self.isStopped, !self.connectionReady else { return }
                    self.startupPreparationInProgress = false
                    guard width > 0, height > 0 else {
                        debugLog("Negotiated stream preparation failed — closing client")
                        conn.cancel()
                        return
                    }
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

    private func completeProtocolStartup(on conn: NWConnection, codec: StreamCodec) {
        guard connection === conn, !isStopped, !connectionReady else { return }

        // Before the display config: the client initializes its decoder when
        // the display config arrives, so the fps target must already be known.
        if clientSupportsTargetFps {
            let fps = UInt8(clamping: targetFps)
            conn.send(content: Data([WireMessage.targetFps, fps]), completion: .contentProcessed { _ in })
            debugLog("Sent targetFps: \(fps)")
        }

        debugLog("Client connected - sending display config first")
        sendDisplaySize()
        connectionReady = true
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
        sendInFlightCount = 0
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
    func updateDisplaySize(width: Int, height: Int, rotation: Int = 0) {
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
            guard let self = self, self.isReceiving, !self.isStopped else { return }

            if error != nil || isComplete {
                self.isReceiving = false
                self.inputBuffer.removeAll(keepingCapacity: true)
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
                connection.send(content: pong, completion: .contentProcessed { _ in })

            case WireMessage.keyframeRequest:
                // Keyframe request from Android decoder. The client sends a
                // two-byte message: type + flags.
                guard inputBuffer.count >= 2 else { return }

                let flags = inputByte(at: 1)
                consumeInputBytes(2)
                onKeyframeRequested?((flags & 1) != 0)

            case WireMessage.clientSupportsFrameMetadata:
                // One-byte opt-in from newer clients. Keeping this payload-free
                // lets older hosts safely ignore it without misaligning input.
                consumeInputBytes(1)
                if !clientSupportsFrameMetadata {
                    clientSupportsFrameMetadata = true
                    debugLog("Client supports video frame metadata")
                }
                finishProtocolStartup(on: connection)

            case WireMessage.clientAvcOnly:
                // Payload-free opt-in (same convention as type 8): the client
                // has no HEVC decoder, stream H.264 instead. Clients send this
                // BEFORE type 8, so it lands before finishProtocolStartup runs.
                consumeInputBytes(1)
                if !clientIsAvcOnly {
                    clientIsAvcOnly = true
                    debugLog("Client is AVC-only — will negotiate H.264")
                }

            case WireMessage.clientSupportsTargetFps:
                // Payload-free opt-in: client wants the host's configured fps
                // as its render target. Sent BEFORE type 8 (like type 9).
                consumeInputBytes(1)
                if !clientSupportsTargetFps {
                    clientSupportsTargetFps = true
                    debugLog("Client supports target fps")
                }

            case WireMessage.clientSupportsRenderSize:
                consumeInputBytes(1)
                if !clientSupportsRenderSize {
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
            guard self.connection != nil, !self.isStopped, self.connectionReady else { return }

            let frame = PendingFrame(data: data, timestamp: timestamp, isKeyframe: isKeyframe)

            // With short-GOP encoding, a fresh client must start on a keyframe —
            // sending P-frames before the first IDR would feed garbage to its decoder.
            if self.waitingForSyncFrame {
                guard frame.isKeyframe else {
                    self.droppedFrames += 1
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
                self.sendFrameUdp(frame, over: udp)
                return
            }

            // Keep only a very shallow Network.framework queue. Never silently
            // replace one encoded P-frame with a later P-frame: P-frames depend
            // on the previous decoded reference, so skipping them causes visible
            // trails until the next keyframe. If we must drop, force a keyframe
            // and wait for it instead.
            if self.sendInFlightCount >= self.maxSendInFlightFrames {
                if frame.isKeyframe {
                    self.pendingFrame = frame
                } else if self.pendingFrame == nil {
                    self.pendingFrame = frame
                } else if self.pendingFrame?.isKeyframe == true {
                    self.droppedFrames += 1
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
                self.frameQueue.async {
                    guard self.sendGeneration == generation else { return }

                    self.sendInFlightCount = max(0, self.sendInFlightCount - 1)

                    if error != nil {
                        self.droppedFrames += 1
                    }

                    if let next = self.pendingFrame,
                       !self.isStopped,
                       self.connectionReady,
                       self.sendInFlightCount < self.maxSendInFlightFrames {
                        self.pendingFrame = nil
                        self.sendQueuedFrame(next)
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
            debugLog("Entering sync recovery: \(reason) — requesting keyframe")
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

    private func updateStats(bytes: Int, frameAgeNs: UInt64 = 0) {
        if frameAgeNs > 0 {
            totalFrameAgeNs += frameAgeNs
            profiledFrameCount += 1
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds

        if let sample = statsRateWindow.record(bytes: bytes, nowNs: nowNs) {
            onStats?(sample.fps, sample.mbps)

            // Log pipeline latency profile
            if profiledFrameCount > 0 {
                let avgAgeMs = Double(totalFrameAgeNs) / Double(profiledFrameCount) / 1_000_000.0
                debugLog("Pipeline: \(String(format: "%.1f", sample.fps))fps, \(String(format: "%.1f", sample.mbps))Mbps, avg frame age: \(String(format: "%.1f", avgAgeMs))ms, dropped: \(droppedFrames)")
            }

            droppedFrames = 0
            totalFrameAgeNs = 0
            profiledFrameCount = 0
        }
    }

    func stop() {
        isStopped = true
        isReceiving = false
        isControlReceiving = false
        // Wait for pending operations before cancelling
        frameQueue.sync {}
        receiveQueue.sync {}
        controlQueue.sync {}

        connection?.cancel()
        controlConnection?.cancel()
        listener?.cancel()
        controlListener?.cancel()
        udpConnection?.cancel()
        udpListener?.cancel()
        connection = nil
        controlConnection = nil
        listener = nil
        controlListener = nil
        udpConnection = nil
        udpListener = nil
        udpActive = false
        sendGeneration &+= 1
        sendInFlightCount = 0
        pendingFrame = nil
        lastSyncRecoveryRequestNs = 0
    }
}
