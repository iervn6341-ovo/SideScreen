import Combine
import Foundation
import Network
import UIKit
import VideoToolbox

// Data.removeFirst advances its slice start without releasing the consumed prefix.
// A persistent TCP buffer must periodically copy only its unread bytes.
enum StreamReceiveBufferStorage {
    static let compactAfter = 256 * 1024

    static func discardPrefix(_ count: Int, from buffer: inout Data) {
        buffer.removeFirst(count)
        if buffer.isEmpty {
            buffer = Data()
        } else if buffer.startIndex >= compactAfter {
            buffer = buffer.withUnsafeBytes { bytes in
                Data(bytes: bytes.baseAddress!, count: bytes.count)
            }
        }
    }
}

final class StreamSession: ObservableObject {
    enum State: Equatable {
        case disconnected
        case connecting
        case authenticating
        case streaming
        case failed(String)
    }

    @Published private(set) var state: State = .disconnected
    @Published private(set) var displayWidth = 0
    @Published private(set) var displayHeight = 0
    @Published private(set) var receivedFPS = 0.0
    @Published private(set) var receivedMbps = 0.0
    @Published private(set) var roundTripMs: Double?
    @Published private(set) var linkName = "—"
    let renderer = FrameRenderer()

    private let queue = DispatchQueue(label: "com.sidescreen.ios.stream", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let decoder = VideoDecoder()
    private var connection: NWConnection?
    private var peerHost: NWEndpoint.Host?
    // Set for a session over Apple peer-to-peer Wi-Fi: every connection stays on it.
    private var peerInterface: NWInterface?
    private var awdlLink: AWDLLink?
    // Set while an AWDL attempt can still fall back to the router.
    private var lanRetry: (() -> Void)?
    /// One attempt, from opening the connection to the Mac's display config.
    private static let connectTimeout: TimeInterval = 8
    private var connectDeadline: DispatchWorkItem?
    private var udpOffer: (port: UInt16, token: Data)?
    private var udp: NWConnection?
    private var udpHello = Data()
    private var udpAcknowledgedAt: UInt64 = 0
    private var udpStartedAt: UInt64 = 0
    private var udpActive = false
    private var udpDisabled = false
    private var assembly = DatagramVideoBuffer()
    // Tile mode: one reassembly buffer and decoder per strip (Mac "tileLayout").
    static let supportedTiles = 4
    private var tileBuffers: [DatagramVideoBuffer] = []
    private var tileDecoders: [VideoDecoder] = []
    private var tileRecoveryNs: [UInt64] = []
    private var tileRecoveryRetry = Set<Int>()
    private var expiryScheduled = false
    private var decodeBusy = false
    private var udpFrames: [DatagramVideoBuffer.Frame] = []
    private var udpAwaitingSync = true
    private var presentationCount = 0
    private var presentationLastMs = 0.0
    private var presentationDeltas: [Double] = []
    private var stageSamples: [PresentationStages] = []
    private var lastPingMs: Double?
    private var decodePending = 0
    private var decodeQueueDrops = 0
    private var lastDecoderSubmittedFrameID: UInt32 = 0
    private var buffer = Data()
    private var streamIsHEVC = true
    private var authenticated = false
    private var extensionReady = false
    private var lastRecoveryNs: UInt64 = 0
    private var recoveryRetry: DispatchWorkItem?
    private var recoveryStartedNs: UInt64 = 0
    private var decodeStatsAt: UInt64 = 0
    private var decodeCount = 0
    private var decodeAgeSum = 0.0
    private var renderPixels = (width: UInt32(1024), height: UInt32(768))
    private var pingTimer: DispatchSourceTimer?
    private var statsStartedNs: UInt64 = 0
    private var statsFrames = 0
    private var statsBytes = 0

    init() {
        decoder.onRecoveryNeeded = { [weak self] in
            self?.queue.async { [weak self] in
                guard let self, let conn = self.connection, self.authenticated else { return }
                self.requestRecovery(on: conn)
            }
        }
        decoder.onDecodeTiming = { [weak self] age, pending in
            self?.queue.async { [weak self] in
                guard let self, self.extensionReady, self.connection != nil else { return }
                self.decodeCount += 1; self.decodeAgeSum += age
                self.decodePending = pending

            }
        }
        decoder.onImage = { [weak self] image, received, _ in self?.renderer.show(image, receivedNs: received) }
        renderer.onStages = { [weak self] stages in
            self?.queue.async { [weak self] in
                guard let self, self.authenticated else { return }
                self.stageSamples.append(stages)
                if self.stageSamples.count > 240 { self.stageSamples.removeFirst() }
            }
        }
        renderer.onPresented = { [weak self] milliseconds in
            self?.queue.async { [weak self] in
                guard let self, self.authenticated else { return }
                self.presentationCount += 1
                if self.presentationLastMs > 0, milliseconds > self.presentationLastMs,
                   milliseconds - self.presentationLastMs < 1000 {
                    self.presentationDeltas.append(milliseconds - self.presentationLastMs)
                    if self.presentationDeltas.count > 240 { self.presentationDeltas.removeFirst() }
                }
                self.presentationLastMs = milliseconds
            }
        }
    }

    /// Over AWDL when the Mac answers on it, otherwise through the router.
    func connect(to mac: PairedMac) {
        let pixels = Self.screenPixels()
        let deviceName = UIDevice.current.name
        queue.async { [weak self] in
            guard let self else { return }
            self.disconnectOnQueue()
            self.setState(.connecting)
            self.lanRetry = { [weak self] in
                self?.openConnection(to: mac, host: NWEndpoint.Host(mac.host), interface: nil, pixels: pixels, deviceName: deviceName)
            }
            let link = AWDLLink(queue: self.queue)
            self.awdlLink = link
            link.open(macHost: mac.host) { [weak self, weak link] result in
                guard let self, let link, self.awdlLink === link else { return }
                switch result {
                case .success(let path):
                    self.openConnection(to: mac, host: path.host, interface: path.interface, pixels: pixels, deviceName: deviceName)
                case .failure:
                    self.retryOverLAN()
                }
            }
        }
    }

    /// To exactly this address: the router, or a USB network.
    func connectDirectly(to mac: PairedMac) {
        let pixels = Self.screenPixels()
        let deviceName = UIDevice.current.name
        queue.async { [weak self] in
            guard let self else { return }
            self.disconnectOnQueue()
            self.setState(.connecting)
            self.openConnection(to: mac, host: NWEndpoint.Host(mac.host), interface: nil, pixels: pixels, deviceName: deviceName)
        }
    }

    private func retryOverLAN() {
        let retry = lanRetry
        lanRetry = nil
        closeAWDLLink()
        retry?()
    }

    private static func screenPixels() -> (width: UInt32, height: UInt32) {
        let screen = UIScreen.main
        return (width: UInt32(max(320, min(16384, Int(screen.bounds.width * screen.scale)))),
                height: UInt32(max(320, min(16384, Int(screen.bounds.height * screen.scale)))))
    }

    private func closeAWDLLink() {
        awdlLink?.close()
        awdlLink = nil
        peerInterface = nil
    }

    private func keepOnPeerInterface(_ parameters: NWParameters) {
        guard let peerInterface else { return }
        parameters.includePeerToPeer = true
        parameters.requiredInterface = peerInterface
    }

    private func openConnection(to mac: PairedMac, host: NWEndpoint.Host, interface: NWInterface?,
                                pixels: (width: UInt32, height: UInt32), deviceName: String) {
        peerHost = host
        peerInterface = interface
        renderPixels = pixels
        DispatchQueue.main.async { self.linkName = interface == nil ? "區網／USB" : "AWDL" }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.serviceClass = .interactiveVideo
        (parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        keepOnPeerInterface(parameters)
        let conn = NWConnection(host: host, port: NWEndpoint.Port(rawValue: mac.port)!,
                                using: parameters)
        connection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, self.connection === conn else { return }
            switch state {
            case .ready:
                self.setState(.authenticating)
                self.send(self.authRequest(for: mac, deviceName: deviceName), on: conn)
                self.receive(on: conn)
            case .failed(let error): self.fail(error.localizedDescription, on: conn)
            // No other route can rescue a pinned connection, so don't wait forever.
            case .waiting(let error) where self.peerInterface != nil: self.fail(error.localizedDescription, on: conn)
            case .cancelled: break
            default: break
            }
        }
        conn.start(queue: queue)
        // A LAN connection with no route waits forever, and nothing else ends it.
        let deadline = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.fail("連線逾時。請確認 Mac 已按 Start，且與此裝置在同一個 Wi-Fi。", on: conn)
        }
        connectDeadline?.cancel()
        connectDeadline = deadline
        queue.asyncAfter(deadline: .now() + Self.connectTimeout, execute: deadline)
    }

    func disconnect() {
        queue.async { [weak self] in self?.disconnectOnQueue() }
    }

    private func disconnectOnQueue() {
        lanRetry = nil
        connectDeadline?.cancel(); connectDeadline = nil
        pingTimer?.cancel()
        pingTimer = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        stopUDP()
        closeAWDLLink()
        authenticated = false
        extensionReady = false
        udpDisabled = false; udpOffer = nil
        lastRecoveryNs = 0
        recoveryRetry?.cancel(); recoveryRetry = nil; recoveryStartedNs = 0
        decodeStatsAt = 0; decodeCount = 0; decodeAgeSum = 0
        buffer.removeAll(keepingCapacity: false)
        statsStartedNs = 0
        statsFrames = 0
        statsBytes = 0
        decoder.reset()
        renderer.clear()
        DispatchQueue.main.async {
            self.displayWidth = 0
            self.displayHeight = 0
            self.receivedFPS = 0
            self.receivedMbps = 0
            self.roundTripMs = nil
        }
        setState(.disconnected)
    }

    private func authRequest(for mac: PairedMac, deviceName: String) -> Data {
        var nameBytes: [UInt8] = []
        for character in deviceName {
            let bytes = Array(String(character).utf8)
            if nameBytes.count + bytes.count > 64 { break }
            nameBytes.append(contentsOf: bytes)
        }
        let safeName = nameBytes.isEmpty ? Array("iPhone".utf8) : nameBytes
        return Data(Array("SSWA".utf8) + Array(mac.token) + [UInt8(safeName.count)] + safeName)
    }

    private func receive(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self, weak conn] data, _, complete, error in
            guard let self, let conn, self.connection === conn else { return }
            if let data { self.buffer.append(data) }
            self.consumeReceived(on: conn, complete: complete, error: error)
        }
    }

    private func consumeReceived(on conn: NWConnection, complete: Bool, error: NWError?) {
        guard connection === conn else { return }
        // At most one compressed frame is submitted to the decoder at a time.
        // Pause parsing AND socket reads until it finishes, preserving P-frame
        // dependencies when TCP coalesces many frames in one receive callback.
        // No timer or idle polling: completion immediately resumes processing.
        guard processBuffer(on: conn, resume: { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.queue.async { self.consumeReceived(on: conn, complete: complete, error: error) }
        }) else { return }
        if let error { fail(error.localizedDescription, on: conn); return }
        if complete { fail("Mac 已中斷連線。", on: conn); return }
        receive(on: conn)
    }

    @discardableResult
    private func processBuffer(on conn: NWConnection, resume: @escaping () -> Void) -> Bool {
        if !authenticated {
            guard buffer.count >= 5 else { return true }
            let response = Array(buffer.prefix(5))
            StreamReceiveBufferStorage.discardPrefix(5, from: &buffer)
            guard Array(response.prefix(4)) == Array("SSWR".utf8) else {
                fail("Mac 回傳的驗證格式不正確。", on: conn); return false
            }
            guard response[4] == 0 else {
                fail(response[4] == 1 ? "配對金鑰已失效，請重新掃描 QR code。" : "Mac 拒絕連線。", on: conn)
                return false
            }
            authenticated = true
            lanRetry = nil
            statsStartedNs = DispatchTime.now().uptimeNanoseconds
            startPingTimer(on: conn)
            // Capability bytes must be ordered before type 8, which can finish startup.
            var capabilities = Data([19, 12]) // host target FPS
            if !VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) {
                capabilities.append(9) // request H.264
                streamIsHEVC = false
                decoder.setCodec(.h264)
            } else {
                streamIsHEVC = true
                decoder.setCodec(.hevc)
            }
            capabilities.append(13) // ask host to request device render size
            capabilities.append(8)  // video frame metadata
            send(capabilities, on: conn)
        }

        while !buffer.isEmpty {
            let type = buffer[buffer.startIndex]
            switch type {
            case 0, 6:
                let headerLength = type == 6 ? 14 : 5
                guard buffer.count >= headerLength else { return true }
                let size = Int(readU32(offset: 1))
                guard size > 0 && size <= 64 * 1024 * 1024 else {
                    fail("收到無效的影像大小。", on: conn); return false
                }
                guard buffer.count >= headerLength + size else { return true }
                let start = buffer.index(buffer.startIndex, offsetBy: headerLength)
                let end = buffer.index(start, offsetBy: size)
                let frame = Data(buffer[start..<end])
                let isSync = type == 6 ? VideoFrameWire.isSync(buffer)
                    : Self.containsSyncNAL(frame, hevc: streamIsHEVC)
                recordFrame(bytes: size)
                StreamReceiveBufferStorage.discardPrefix(headerLength + size, from: &buffer)
                if udpActive { continue } // drain pre-switch TCP data without mixing reference chains
                decoder.decode(frame, isSync: isSync, completion: resume)
                return false // decoder completion resumes the remaining bytes
            case 1:
                guard buffer.count >= 13 else { return true }
                let width = Int(readU32(offset: 1))
                let height = Int(readU32(offset: 5))
                guard (1...16384).contains(width), (1...16384).contains(height) else {
                    fail("Mac 回傳的顯示尺寸無效。", on: conn); return false
                }
                StreamReceiveBufferStorage.discardPrefix(13, from: &buffer)
                DispatchQueue.main.async {
                    self.displayWidth = width
                    self.displayHeight = height
                }
                connectDeadline?.cancel(); connectDeadline = nil
                setState(.streaming)
                startUDPIfOffered(on: conn)
            case 5:
                guard buffer.count >= 9 else { return true }
                let sent = readU64LE(offset: 1)
                let now = DispatchTime.now().uptimeNanoseconds
                if sent <= now && now - sent < 30_000_000_000 {
                    let milliseconds = Double(now - sent) / 1_000_000
                    lastPingMs = milliseconds
                    DispatchQueue.main.async { self.roundTripMs = milliseconds }
                }
                StreamReceiveBufferStorage.discardPrefix(9, from: &buffer)
            case 10:
                guard buffer.count >= 2 else { return true }
                streamIsHEVC = buffer[buffer.index(after: buffer.startIndex)] == 0
                decoder.setCodec(streamIsHEVC ? .hevc : .h264)
                StreamReceiveBufferStorage.discardPrefix(2, from: &buffer)
            case 11, 17:
                guard buffer.count >= 2 else { return true }
                StreamReceiveBufferStorage.discardPrefix(2, from: &buffer)
            case 20:
                guard buffer.count >= 7 else { return true }
                guard Data(buffer.dropFirst().prefix(4)) == Data("SSX1".utf8) else {
                    fail("擴充協定識別不符。", on: conn); return false
                }
                let length = Int(buffer[buffer.index(buffer.startIndex, offsetBy: 5)]) * 256 +
                    Int(buffer[buffer.index(buffer.startIndex, offsetBy: 6)])
                guard (1...4096).contains(length) else { fail("擴充訊息過大。", on: conn); return false }
                guard buffer.count >= 7 + length else { return true }
                let body = Data(buffer.dropFirst(7).prefix(length))
                StreamReceiveBufferStorage.discardPrefix(7 + length, from: &buffer)
                if let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   message["version"] as? Int == 1, message["kind"] as? String == "hello" {
                    extensionReady = true
                    if message["udpVideo"] as? Int == 2,
                       let port = message["udpPort"] as? Int, (1...65535).contains(port),
                       let token = message["udpToken"] as? String,
                       let data = Data(base64Encoded: token), data.count == 32 {
                        udpOffer = (UInt16(port), data)
                    }
                    let defaults = UserDefaults.standard
                    let id = defaults.string(forKey: "streamDeviceID") ?? UUID().uuidString
                    defaults.set(id, forKey: "streamDeviceID")
                    // Use complete frames: independent strip recovery can mix capture times.
                    let reply: [String: Any] = ["version": 1, "kind": "capabilities",
                                              "deviceID": id, "platform": "ios", "udpVideo": 2,
                                              "tiles": 0, "tileSync": 1]
                    if let json = try? JSONSerialization.data(withJSONObject: reply) {
                        var packet = Data([20]); packet.append(Data("SSX1".utf8))
                        packet.append(UInt8(json.count >> 8)); packet.append(UInt8(json.count & 255)); packet.append(json)
                        send(packet, on: conn)
                    }
                } else if let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                          message["version"] as? Int == 1, message["kind"] as? String == "tileLayout" {
                    configureTiles(message, on: conn)
                } else if let message = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                          message["version"] as? Int == 1, message["kind"] as? String == "transport",
                          message["mode"] as? String == "tcp" {
                    fallbackToTCP(on: conn, notify: false)
                }
            case 14:
                StreamReceiveBufferStorage.discardPrefix(1, from: &buffer)
                // Keep the current orientation's pixel dimensions within the host's accepted range.
                var answer = Data([15])
                appendBE(renderPixels.width, to: &answer)
                appendBE(renderPixels.height, to: &answer)
                send(answer, on: conn)
            default:
                fail("收到未知的串流訊息：\(type)。", on: conn)
                return false
            }
        }
        return true
    }

    private func stopUDP() {
        udp?.stateUpdateHandler = nil; udp?.cancel(); udp = nil
        clearTiles()
        udpActive = false; udpAwaitingSync = true
        udpFrames.removeAll(); decodeBusy = false
        assembly = DatagramVideoBuffer(); expiryScheduled = false
        udpAcknowledgedAt = 0; udpStartedAt = 0
        decodePending = 0; decodeQueueDrops = 0; lastDecoderSubmittedFrameID = 0
        presentationCount = 0; presentationLastMs = 0; presentationDeltas.removeAll()
        stageSamples.removeAll(); lastPingMs = nil
    }

    private func startUDPIfOffered(on conn: NWConnection) {
        guard udp == nil, !udpDisabled, let offer = udpOffer, let peerHost else { return }
        let parameters = NWParameters.udp
        parameters.serviceClass = .interactiveVideo
        keepOnPeerInterface(parameters)
        let datagrams = NWConnection(host: peerHost, port: NWEndpoint.Port(rawValue: offer.port)!, using: parameters)
        udp = datagrams
        udpHello = Data("SSU2".utf8); udpHello.append(offer.token)
        udpStartedAt = DispatchTime.now().uptimeNanoseconds
        assembly.onFrame = { [weak self, weak conn] frame in
            guard let self, let conn, self.connection === conn else { return }
            self.acceptUDPFrame(frame, on: conn)
        }
        assembly.onLoss = { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn else { return }
            self.recoverUDP(on: conn)
        }
        datagrams.stateUpdateHandler = { [weak self, weak conn, weak datagrams] state in
            guard let self, let conn, let datagrams, self.connection === conn, self.udp === datagrams else { return }
            switch state {
            case .ready:
                datagrams.send(content: self.udpHello, completion: .idempotent)
                self.receiveUDP(on: datagrams, control: conn)
            case .failed: self.fallbackToTCP(on: conn)
            default: break
            }
        }
        datagrams.start(queue: queue)
    }

    private func receiveUDP(on datagrams: NWConnection, control: NWConnection) {
        datagrams.receiveMessage { [weak self, weak datagrams, weak control] data, _, _, error in
            guard let self, let datagrams, let control, self.connection === control, self.udp === datagrams else { return }
            if error != nil { self.fallbackToTCP(on: control); return }
            let now = DispatchTime.now().uptimeNanoseconds
            if let data {
                if data == Data("SSA2".utf8) { self.udpAcknowledgedAt = now }
                else if data.count > 10, data[data.startIndex + 8] & 2 != 0 {
                    let tile = Int(data[data.startIndex + 9])
                    if self.tileBuffers.indices.contains(tile) {
                        self.tileBuffers[tile].accept(data, now: now)
                        self.scheduleUDPExpiry(on: datagrams)
                    }
                } else if self.tileBuffers.isEmpty {
                    self.assembly.accept(data, now: now)
                    self.scheduleUDPExpiry(on: datagrams)
                }
            }
            self.receiveUDP(on: datagrams, control: control)
        }
    }

    private func scheduleUDPExpiry(on datagrams: NWConnection) {
        guard !expiryScheduled,
              let deadline = ([assembly.nextExpiryNs] + tileBuffers.map(\.nextExpiryNs)).compactMap({ $0 }).min() else { return }
        expiryScheduled = true
        let now = DispatchTime.now().uptimeNanoseconds
        let delay = deadline > now ? Double(deadline - now) / 1e9 : 0
        queue.asyncAfter(deadline: .now() + delay) { [weak self, weak datagrams] in
            guard let self, let datagrams, self.udp === datagrams else { return }
            self.expiryScheduled = false
            let now = DispatchTime.now().uptimeNanoseconds
            self.assembly.expire(now: now)
            self.tileBuffers.forEach { $0.expire(now: now) }
            self.scheduleUDPExpiry(on: datagrams)
        }
    }

    // MARK: - Tile mode

    private func configureTiles(_ message: [String: Any], on conn: NWConnection) {
        if message["off"] as? Bool == true {
            // Back to full frames: the next one is an IDR the Mac already requested.
            clearTiles(); decoder.discardUntilSync(); return
        }
        guard let width = message["width"] as? Int, let height = message["height"] as? Int,
              let raw = message["strips"] as? [[String: Any]], (1...Self.supportedTiles).contains(raw.count) else { return }
        let strips = raw.compactMap { s -> (y: Int, height: Int)? in
            guard let y = s["y"] as? Int, let h = s["h"] as? Int, y >= 0, h > 0, y + h <= height else { return nil }
            return (y, h)
        }
        guard strips.count == raw.count, width > 0, height > 0 else { return }
        let grouped = message["sync"] as? Int == 1
        clearTiles()
        for index in strips.indices {
            let buffer = DatagramVideoBuffer()
            let decoder = VideoDecoder()
            decoder.setCodec(streamIsHEVC ? .hevc : .h264)
            buffer.onFrame = { [weak self, weak decoder, weak conn] frame in
                guard let self, let decoder, let conn, self.connection === conn else { return }
                // Full frames never arrive in tile mode; the first strip marks UDP live.
                if !self.udpActive { self.udpActive = true }
                self.recordFrame(bytes: frame.data.count)
                if grouped {
                    guard let group = TileGroupTag(prefixOf: frame.data) else { return }
                    decoder.decode(Data(frame.data.dropFirst(TileGroupTag.wireSize)), isSync: frame.isSync, tag: group.rawValue)
                } else {
                    decoder.decode(frame.data, isSync: frame.isSync)
                }
            }
            buffer.onLoss = { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.requestTileRecovery(index, on: conn)
            }
            decoder.onImage = { [weak self] image, received, tag in
                self?.renderer.showTile(index, image, receivedNs: received, group: TileGroupTag(rawValue: tag))
            }
            decoder.onRecoveryNeeded = { [weak self, weak conn] in
                self?.queue.async { [weak self, weak conn] in
                    guard let self, let conn else { return }
                    // Queued behind the IDR that already healed the strip:
                    // asking again would break it and cost another IDR.
                    guard self.tileStillBroken(index) else { return }
                    self.requestTileRecovery(index, on: conn)
                }
            }
            decoder.onDecodeTiming = { [weak self] age, pending in
                self?.queue.async { [weak self] in
                    guard let self, self.extensionReady, self.connection != nil else { return }
                    self.decodeCount += 1; self.decodeAgeSum += age
                    self.decodePending = pending
                }
            }
            tileBuffers.append(buffer); tileDecoders.append(decoder)
        }
        tileRecoveryNs = Array(repeating: 0, count: strips.count)
        renderer.configureTiles(.init(width: width, height: height, strips: strips))
        decoder.discardUntilSync()
    }

    private func clearTiles() {
        guard !tileBuffers.isEmpty else { return }
        tileBuffers.removeAll(); tileDecoders.removeAll(); tileRecoveryNs.removeAll(); tileRecoveryRetry.removeAll()
        renderer.configureTiles(nil)
    }

    /// Session queue. Whether strip `tile` is still waiting for its IDR.
    private func tileStillBroken(_ tile: Int) -> Bool {
        guard tileBuffers.indices.contains(tile), tileDecoders.indices.contains(tile) else { return false }
        return tileBuffers[tile].needsSync || tileDecoders[tile].needsSync
    }

    /// One strip lost its reference chain: ask the Mac for that strip's IDR only.
    private func requestTileRecovery(_ tile: Int, on conn: NWConnection) {
        guard tileRecoveryNs.indices.contains(tile) else { return }
        renderer.stripBroke(tile)
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now > tileRecoveryNs[tile] ? now - tileRecoveryNs[tile] : 0
        guard elapsed > 250_000_000 else {
            // Throttled: retry when the window passes rather than drop the
            // request — on a still screen nothing else would trigger it.
            guard !tileRecoveryRetry.contains(tile) else { return }
            tileRecoveryRetry.insert(tile)
            queue.asyncAfter(deadline: .now() + .nanoseconds(Int(250_000_000 - elapsed) + 1_000_000)) { [weak self, weak conn] in
                guard let self, let conn, self.connection === conn else { return }
                self.tileRecoveryRetry.remove(tile)
                // The IDR may have landed during the wait; a healthy strip must
                // not be broken again (that fed 4-12 IDRs a second and torn frames).
                if self.tileStillBroken(tile) { self.requestTileRecovery(tile, on: conn) }
            }
            return
        }
        tileRecoveryNs[tile] = now
        tileDecoders[tile].discardUntilSync()
        sendExtension(["version": 1, "kind": "tileKeyframe", "tile": tile], on: conn)
    }

    private func recoverUDP(on conn: NWConnection) {
        udpFrames.removeAll(); udpAwaitingSync = true
        decoder.discardUntilSync()
        requestRecovery(on: conn)
    }

    private func requestRecovery(on conn: NWConnection) {
        guard connection === conn, authenticated else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastRecoveryNs >= 250_000_000 {
            lastRecoveryNs = now
            send(Data([7, 1]), on: conn)
        }
        // Packet arrival cannot be the retry clock: a lost IDR may be followed
        // by silence, while UDP heartbeats continue to acknowledge normally.
        guard recoveryRetry == nil else { return }
        if recoveryStartedNs == 0 { recoveryStartedNs = now }
        let retry = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn else { return }
            self.recoveryRetry = nil
            let broken = self.decoder.needsSync ||
                (self.udp != nil && (self.udpAwaitingSync || self.assembly.needsSync))
            guard broken else { self.recoveryStartedNs = 0; return }
            let elapsed = DispatchTime.now().uptimeNanoseconds - self.recoveryStartedNs
            if self.udp != nil && !self.udpDisabled && elapsed >= 1_000_000_000 {
                self.recoveryStartedNs = 0
                self.fallbackToTCP(on: conn)
            } else {
                self.requestRecovery(on: conn)
            }
        }
        recoveryRetry = retry
        queue.asyncAfter(deadline: .now() + .milliseconds(250), execute: retry)
    }

    private func acceptUDPFrame(_ frame: DatagramVideoBuffer.Frame, on conn: NWConnection) {
        if udpAwaitingSync && !frame.isSync { requestRecovery(on: conn); return }
        if !udpActive {
            guard frame.isSync else { requestRecovery(on: conn); return }
            decoder.discardUntilSync(); udpActive = true
        }
        if udpFrames.count >= 2 {
            decodeQueueDrops += udpFrames.count + 1
            recoverUDP(on: conn)
            if !frame.isSync { return }
        }
        udpAwaitingSync = false
        recordFrame(bytes: frame.data.count)
        udpFrames.append(frame)
        drainUDP(on: conn)
    }

    private func drainUDP(on conn: NWConnection) {
        guard !decodeBusy, !udpFrames.isEmpty else { return }
        decodeBusy = true
        let frame = udpFrames.removeFirst()
        lastDecoderSubmittedFrameID = frame.id
        decoder.decode(frame.data, isSync: frame.isSync) { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.queue.async {
                guard self.connection === conn else { return }
                self.decodeBusy = false
                self.drainUDP(on: conn)
            }
        }
    }

    private func fallbackToTCP(on conn: NWConnection, notify: Bool = true) {
        guard !udpDisabled else { return }
        udpDisabled = true; stopUDP(); decoder.discardUntilSync()
        if notify { sendExtension(["version": 1, "kind": "transport", "mode": "tcp"], on: conn) }
        requestRecovery(on: conn)
    }

    private func publishTelemetry(on conn: NWConnection, now: UInt64) {
        guard extensionReady, now > decodeStatsAt else { return }
        let elapsed = Double(now - decodeStatsAt) / 1e9
        var report = udpActive ? assembly.takeTelemetry() : ["transport": "tcp"]
        if udpActive, !tileBuffers.isEmpty {
            // Strip streams fold into the same transport counters.
            var assemblySum = 0.0, assemblyStrips = 0
            for tile in tileBuffers {
                let t = tile.takeTelemetry()
                if let assembly = t["assemblyMs"] as? Double, assembly > 0 { assemblySum += assembly; assemblyStrips += 1 }
                for key in ["packets", "missingFragments", "lossEvents", "lossDeadline", "lossGapSkipped", "lossOther", "lateFragments"] {
                    report[key] = (report[key] as? Int ?? 0) + (t[key] as? Int ?? 0)
                }
                report["assemblyMaxMs"] = max(report["assemblyMaxMs"] as? Double ?? 0, t["assemblyMaxMs"] as? Double ?? 0)
            }
            report["assemblyMs"] = assemblyStrips > 0 ? assemblySum / Double(assemblyStrips) : 0
            report["tiles"] = tileBuffers.count
            report["udpDeadlineMs"] = tileBuffers.map(\.deadlineMs).max() ?? 0
            // Tags the line the Mac logs as LossReasons; iOS has no Wi-Fi lock.
            report["wifiLock"] = "ios"
            var overflow = 0, decodeErrors = 0
            for decoder in tileDecoders {
                let counts = decoder.takeRecoveryCounts()
                overflow += counts.overflow; decodeErrors += counts.decodeError
            }
            report["recoverOverflow"] = overflow
            report["recoverDecodeError"] = decodeErrors
        }
        report["version"] = 1; report["kind"] = "telemetry"
        report["decodedFps"] = Double(decodeCount) / elapsed
        report["decodeAgeMs"] = decodeCount > 0 ? decodeAgeSum / Double(decodeCount) : 0
        report["pending"] = max(decodePending, udpFrames.count + (decodeBusy ? 1 : 0))
        report["decodeQueueDrops"] = decodeQueueDrops
        report["lastDecoderSubmittedFrameID"] = lastDecoderSubmittedFrameID
        report["presentationFps"] = Double(presentationCount) / elapsed
        let mean = presentationDeltas.reduce(0,+) / Double(max(1, presentationDeltas.count))
        report["presentationJitterMs"] = sqrt(presentationDeltas.reduce(0) { $0 + pow($1 - mean, 2) } / Double(max(1, presentationDeltas.count)))
        report["presentationStage"] = "drawablePresented"
        if !stageSamples.isEmpty {
            func average(_ value: (PresentationStages) -> Double) -> Double {
                stageSamples.reduce(0) { $0 + value($1) } / Double(stageSamples.count)
            }
            report["stageCount"] = stageSamples.count
            report["stageTotalMs"] = average(\.total)
            report["stageTotalMaxMs"] = stageSamples.map(\.total).max() ?? 0
            report["stageDecodeMs"] = average(\.decode)
            report["stageGateMs"] = average(\.gate)
            let groups = renderer.takeTileGroupCounts()
            report["tileGroupsComplete"] = groups.complete
            report["tileGroupsPartial"] = groups.partial
            report["stageMainQueueMs"] = average(\.mainQueue)
            report["stageDrawWaitMs"] = average(\.drawWait)
            report["stageDrawableMs"] = average(\.drawable)
            report["stageRenderMs"] = average(\.render)
            report["stagePresentMs"] = average(\.present)
            stageSamples.removeAll()
        }
        if let lastPingMs { report["pingMs"] = lastPingMs }
        sendExtension(report, on: conn)
        presentationCount = 0; presentationDeltas.removeAll()
        decodeStatsAt = now; decodeCount = 0; decodeAgeSum = 0; decodeQueueDrops = 0
    }

    func sendTouch(x: Float, y: Float, action: Int32, second: (Float, Float)? = nil) {
        queue.async { [weak self] in
            guard let self, self.authenticated, let conn = self.connection else { return }
            var packet = Data([2, second == nil ? 1 : 2])
            self.appendLE(x.bitPattern, to: &packet)
            self.appendLE(y.bitPattern, to: &packet)
            if let second {
                self.appendLE(second.0.bitPattern, to: &packet)
                self.appendLE(second.1.bitPattern, to: &packet)
            }
            self.appendLE(UInt32(bitPattern: action), to: &packet)
            self.send(packet, on: conn)
        }
    }

    private static func containsSyncNAL(_ data: Data, hevc: Bool) -> Bool {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return false }
        for i in 0..<(bytes.count - 3) where bytes[i] == 0 && bytes[i+1] == 0 && bytes[i+2] == 1 {
            let header = bytes[i+3]
            if hevc ? (16...21).contains((header >> 1) & 0x3f) : (header & 0x1f == 5) { return true }
        }
        return false
    }

    private func sendExtension(_ object: [String: Any], on conn: NWConnection) {
        guard extensionReady, let body = try? JSONSerialization.data(withJSONObject: object),
              (1...4096).contains(body.count) else { return }
        var packet = Data([20]); packet.append(Data("SSX1".utf8))
        packet.append(UInt8(body.count >> 8)); packet.append(UInt8(body.count & 255)); packet.append(body)
        send(packet, on: conn)
    }

    private func send(_ data: Data, on conn: NWConnection) {
        conn.send(content: data, completion: .contentProcessed { [weak self, weak conn] error in
            if let error, let conn { self?.fail(error.localizedDescription, on: conn) }
        })
    }

    private func fail(_ reason: String, on conn: NWConnection) {
        guard connection === conn else { return }
        connectDeadline?.cancel(); connectDeadline = nil
        pingTimer?.cancel()
        pingTimer = nil
        conn.stateUpdateHandler = nil
        conn.cancel()
        connection = nil
        stopUDP()
        if lanRetry != nil {
            // The AWDL link opened but the session never got through it.
            buffer.removeAll(keepingCapacity: false)
            retryOverLAN()
            return
        }
        closeAWDLLink()
        authenticated = false
        extensionReady = false
        udpDisabled = false; udpOffer = nil
        lastRecoveryNs = 0
        recoveryRetry?.cancel(); recoveryRetry = nil; recoveryStartedNs = 0
        decodeStatsAt = 0; decodeCount = 0; decodeAgeSum = 0
        buffer.removeAll(keepingCapacity: false)
        decoder.reset()
        renderer.clear()
        DispatchQueue.main.async {
            self.displayWidth = 0
            self.displayHeight = 0
            self.receivedFPS = 0
            self.receivedMbps = 0
            self.roundTripMs = nil
        }
        setState(.failed(reason))
    }

    private func startPingTimer(on conn: NWConnection) {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        decodeStatsAt = DispatchTime.now().uptimeNanoseconds
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self, weak conn] in
            guard let self, let conn, self.connection === conn, self.authenticated else { return }
            var packet = Data([4])
            var timestamp = DispatchTime.now().uptimeNanoseconds.littleEndian
            withUnsafeBytes(of: &timestamp) { packet.append(contentsOf: $0) }
            self.send(packet, on: conn)
            let now = DispatchTime.now().uptimeNanoseconds
            self.publishStatsIfDue(now: now)
            self.publishTelemetry(on: conn, now: now)
            if let udp = self.udp {
                let last = max(self.udpStartedAt, self.udpAcknowledgedAt)
                if now - last > 3_000_000_000 { self.fallbackToTCP(on: conn) }
                else { udp.send(content: self.udpHello, completion: .idempotent) }
            }
        }
        pingTimer = timer
        timer.resume()
    }

    private func recordFrame(bytes: Int) {
        statsFrames += 1
        statsBytes += bytes
        publishStatsIfDue(now: DispatchTime.now().uptimeNanoseconds)
    }

    private func publishStatsIfDue(now: UInt64) {
        guard statsStartedNs > 0, now > statsStartedNs,
              now - statsStartedNs >= 1_000_000_000 else { return }
        let seconds = Double(now - statsStartedNs) / 1_000_000_000
        let fps = Double(statsFrames) / seconds
        let mbps = Double(statsBytes) * 8 / seconds / 1_000_000
        statsStartedNs = now
        statsFrames = 0
        statsBytes = 0
        DispatchQueue.main.async {
            self.receivedFPS = fps
            self.receivedMbps = mbps
        }
    }

    private func setState(_ value: State) {
        DispatchQueue.main.async { self.state = value }
    }

    private func readU32(offset: Int) -> UInt32 {
        let i = buffer.index(buffer.startIndex, offsetBy: offset)
        return buffer[i..<buffer.index(i, offsetBy: 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private func readU64LE(offset: Int) -> UInt64 {
        let i = buffer.index(buffer.startIndex, offsetBy: offset)
        return buffer[i..<buffer.index(i, offsetBy: 8)].enumerated().reduce(UInt64(0)) {
            $0 | (UInt64($1.element) << ($1.offset * 8))
        }
    }

    private func appendBE(_ value: UInt32, to data: inout Data) {
        var bytes = value.bigEndian
        withUnsafeBytes(of: &bytes) { data.append(contentsOf: $0) }
    }

    private func appendLE(_ value: UInt32, to data: inout Data) {
        var bytes = value.littleEndian
        withUnsafeBytes(of: &bytes) { data.append(contentsOf: $0) }
    }
}
