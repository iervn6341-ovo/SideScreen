import CoreGraphics
import CoreMedia
import Network
import XCTest
@testable import SideScreen

final class TileEncoderTests: XCTestCase {
    func testBacklogHoldsBusyStripsAndCarriesThem() {
        var backlog = TileBacklog(strips: 4, limit: 2)
        XCTAssertEqual(backlog.admit([0, 1]), [0, 1])
        XCTAssertEqual(backlog.admit([0]), [0])
        // Strip 0 is at the limit: the whole frame waits, strip 2 included.
        XCTAssertEqual(backlog.admit([0, 2]), [])
        XCTAssertEqual(backlog.admit([]), [])
        backlog.finished(0)
        // Both are due again without being asked for, and only once.
        XCTAssertEqual(backlog.admit([]), [0, 2])
        XCTAssertEqual(backlog.admit([]), [])
        XCTAssertEqual(backlog.admit([1, 7]), [1])
    }

    func testFrameGroupNamesItsStripsOnTheWire() {
        let group = TileFrameGroup(id: 0x01020304, strips: 0b1010)
        XCTAssertEqual(Array(group.wirePrefix), [1, 2, 3, 4, 0b1010])
        let first = TileFrameGroup.next(strips: [0, 3])
        XCTAssertEqual(first.strips, 0b1001)
        XCTAssertGreaterThan(TileFrameGroup.next(strips: [1]).id, first.id)
    }

    func testStripsOfOneCaptureShareAGroup() throws {
        let tiles = try XCTUnwrap(TileEncoder(width: 640, height: 480, frameRate: 60, quality: 0.9, bitrateMbps: 20, stripCount: 4, label: "group"))
        let lock = NSLock()
        var out: [(tile: Int, group: TileFrameGroup)] = []
        tiles.onTile = { tile, _, _, _, group in lock.lock(); out.append((tile, group)); lock.unlock() }
        func waitFor(_ count: Int) {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline { lock.lock(); let n = out.count; lock.unlock(); if n >= count { return }; usleep(5_000) }
        }
        tiles.submit(try frame(640, 480, seed: 1), dirtyRects: nil, captureNs: 1)
        waitFor(4)
        lock.lock(); let first = out; out.removeAll(); lock.unlock()
        XCTAssertEqual(first.count, 4)
        XCTAssertEqual(Set(first.map(\.group.id)).count, 1)
        XCTAssertEqual(first.first?.group.strips, 0b1111)
        // A later frame that only touches strip 2 is a new group of just that strip.
        let strip = tiles.layout.strips[2]
        tiles.submit(try frame(640, 480, seed: 2), dirtyRects: [CGRect(x: 0, y: strip.y, width: 640, height: strip.height)], captureNs: 2)
        waitFor(1)
        lock.lock(); let second = out; lock.unlock()
        XCTAssertEqual(second.first?.group.strips, 0b0100)
        XCTAssertGreaterThan(second.first?.group.id ?? 0, first.first?.group.id ?? 0)
    }

    /// The encoded count may change; the announced one may not, or a receiver
    /// that requires an exact match falls back to full frames.
    func testDefaultLayoutUsesTwoStripsWithinTheAnnouncedMaximum() throws {
        let tiles = try XCTUnwrap(TileEncoder(width: 2800, height: 1752, frameRate: 60, quality: 0.9, bitrateMbps: 45, label: "default"))
        XCTAssertEqual(tiles.layout.strips, [.init(y: 0, height: 880), .init(y: 880, height: 872)])
        XCTAssertEqual(TileEncoder.maxStripCount, 4)
        XCTAssertLessThanOrEqual(tiles.layout.strips.count, TileEncoder.maxStripCount)
    }

    func testLayoutAlignsStripsAndCoversFrame() {
        let layout = TileLayout(width: 1920, height: 1200, count: 4)
        XCTAssertEqual(layout.strips.map(\.height), [304, 304, 304, 288])
        XCTAssertEqual(layout.strips.map(\.y), [0, 304, 608, 912])
        XCTAssertTrue(layout.strips.dropLast().allSatisfy { $0.height % 16 == 0 })
        XCTAssertEqual(TileLayout(width: 1600, height: 1200, count: 4).strips.count, 4)
        let wire = layout.extensionObject
        XCTAssertEqual(wire["kind"] as? String, "tileLayout")
        XCTAssertEqual((wire["strips"] as? [[String: Int]])?.count, 4)
    }

    func testDirtyRectsMapToTouchedStripsOnly() {
        let layout = TileLayout(width: 1920, height: 1200, count: 4)
        XCTAssertEqual(layout.strips(touching: [CGRect(x: 10, y: 10, width: 100, height: 20)]), [0])
        XCTAssertEqual(layout.strips(touching: [CGRect(x: 0, y: 300, width: 50, height: 10)]), [0, 1])
        XCTAssertEqual(layout.strips(touching: [CGRect(x: 0, y: 1190, width: 10, height: 50)]), [3])
        XCTAssertEqual(layout.strips(touching: [.zero]), [])
    }

    private func frame(_ w: Int, _ h: Int, seed: UInt8) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, StreamColorPolicy.pixelFormat, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let pb = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(pb, [])
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)
            let n = CVPixelBufferGetBytesPerRowOfPlane(pb, plane) * CVPixelBufferGetHeightOfPlane(pb, plane)
            for i in 0..<n { base[i] = plane == 0 ? UInt8(truncatingIfNeeded: i / 7 &+ Int(seed)) : 128 }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    func testEncodesOnlyDirtyStripsAsAnnexBWithPerStripIDR() throws {
        let tiles = try XCTUnwrap(TileEncoder(width: 640, height: 480, frameRate: 60, quality: 0.9, bitrateMbps: 20, stripCount: 4, label: "test"))
        let lock = NSLock()
        var out: [(tile: Int, data: Data, key: Bool)] = []
        tiles.onTile = { tile, data, _, key, _ in lock.lock(); out.append((tile, data, key)); lock.unlock() }
        func waitFor(_ count: Int) {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline { lock.lock(); let n = out.count; lock.unlock(); if n >= count { return }; usleep(5_000) }
        }
        // First frame: every strip starts with an IDR.
        tiles.submit(try frame(640, 480, seed: 1), dirtyRects: nil, captureNs: 1)
        waitFor(4)
        lock.lock(); let first = out; out.removeAll(); lock.unlock()
        XCTAssertEqual(Set(first.map(\.tile)), [0, 1, 2, 3])
        XCTAssertTrue(first.allSatisfy { $0.key })
        for item in first {
            XCTAssertEqual(Array(item.data.prefix(4)), [0, 0, 0, 1])
            XCTAssertEqual((item.data[4] >> 1) & 0x3f, 32) // VPS leads an IDR
        }
        // Change only strip 2 → only strip 2 is encoded, as a P frame.
        tiles.submit(try frame(640, 480, seed: 9), dirtyRects: [CGRect(x: 0, y: 260, width: 640, height: 10)], captureNs: 2)
        waitFor(1)
        lock.lock(); let second = out; out.removeAll(); lock.unlock()
        XCTAssertEqual(second.map(\.tile), [2])
        XCTAssertEqual(second.first?.key, false)
        // A receiver-side loss on strip 1 → that strip alone gets an IDR from the last frame.
        let later = DispatchTime.now().uptimeNanoseconds + TileEncoder.keyframeSpacingNs
        tiles.requestKeyframe(tile: 1)
        tiles.replayPendingKeyframes(timestampNs: later)
        waitFor(1)
        lock.lock(); let third = out; lock.unlock()
        XCTAssertEqual(third.map(\.tile), [1])
        XCTAssertEqual(third.first?.key, true)
    }

    func testRecoveryKeyframesGoOnePerFrameAndDeferredStripsSendNothing() throws {
        let tiles = try XCTUnwrap(TileEncoder(width: 640, height: 480, frameRate: 60, quality: 0.9, bitrateMbps: 20, stripCount: 4, label: "idr"))
        let lock = NSLock()
        var out: [(tile: Int, key: Bool)] = []
        tiles.onTile = { tile, _, _, key, _ in lock.lock(); out.append((tile, key)); lock.unlock() }
        func drain(_ count: Int) -> [(tile: Int, key: Bool)] {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline { lock.lock(); let n = out.count; lock.unlock(); if n >= count { break }; usleep(5_000) }
            usleep(50_000) // let anything unexpected arrive too
            lock.lock(); defer { out.removeAll(); lock.unlock() }
            return out
        }
        let image = try frame(640, 480, seed: 3)
        tiles.submit(image, dirtyRects: nil, captureNs: 1)
        XCTAssertEqual(drain(4).count, 4)
        let start = DispatchTime.now().uptimeNanoseconds
        // Two strips lost at once: one IDR now; the other strip sends nothing yet.
        tiles.requestKeyframe(tile: 1)
        tiles.requestKeyframe(tile: 2)
        tiles.refreshIdle(nowNs: start + TileEncoder.keyframeSpacingNs)
        let first = drain(1)
        XCTAssertEqual(first.map(\.tile), [1])
        XCTAssertEqual(first.first?.key, true)
        tiles.refreshIdle(nowNs: start + TileEncoder.keyframeSpacingNs + 1)
        let second = drain(1)
        XCTAssertEqual(second.map(\.tile), [2])
        XCTAssertEqual(second.first?.key, true)
        // Strip 1 lost again right away: deferred until its spacing has passed.
        tiles.requestKeyframe(tile: 1)
        tiles.refreshIdle(nowNs: DispatchTime.now().uptimeNanoseconds)
        XCTAssertTrue(drain(1).isEmpty)
        tiles.refreshIdle(nowNs: DispatchTime.now().uptimeNanoseconds + TileEncoder.keyframeSpacingNs)
        XCTAssertEqual(drain(1).map(\.tile), [1])
    }
}

extension TileEncoderTests {
    func testShadowLiftChangeReencodesEveryStripOnAStillScreen() throws {
        let tiles = try XCTUnwrap(TileEncoder(width: 640, height: 480, frameRate: 60, quality: 0.9, bitrateMbps: 20, stripCount: 4, label: "shadow"))
        tiles.shadowLiftAmount = 0
        let lock = NSLock()
        var out: [Int] = []
        tiles.onTile = { tile, _, _, _, _ in lock.lock(); out.append(tile); lock.unlock() }
        func drain(_ count: Int) -> [Int] {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline { lock.lock(); let n = out.count; lock.unlock(); if n >= count { break }; usleep(5_000) }
            lock.lock(); defer { out.removeAll(); lock.unlock() }
            return out
        }
        tiles.submit(try frame(640, 480, seed: 5), dirtyRects: nil, captureNs: 1)
        XCTAssertEqual(drain(4).count, 4)
        let now = DispatchTime.now().uptimeNanoseconds
        tiles.refreshIdle(nowNs: now) // unchanged amount, nothing stale: nothing sent
        usleep(100_000)
        lock.lock(); XCTAssertTrue(out.isEmpty); lock.unlock()
        tiles.shadowLiftAmount = 0.3
        tiles.refreshIdle(nowNs: now + 1)
        XCTAssertEqual(Set(drain(4)), [0, 1, 2, 3])
    }

    func testStillScreenRefreshesStalestStripAsPFrameOnly() throws {
        let tiles = try XCTUnwrap(TileEncoder(width: 640, height: 480, frameRate: 60, quality: 0.9, bitrateMbps: 20, stripCount: 4, label: "refresh"))
        let lock = NSLock()
        var out: [(tile: Int, key: Bool)] = []
        tiles.onTile = { tile, _, _, key, _ in lock.lock(); out.append((tile, key)); lock.unlock() }
        func waitFor(_ count: Int) {
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline { lock.lock(); let n = out.count; lock.unlock(); if n >= count { return }; usleep(5_000) }
        }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 640, 480, StreamColorPolicy.pixelFormat, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        tiles.submit(try XCTUnwrap(buffer), dirtyRects: nil, captureNs: 1)
        waitFor(4)
        lock.lock(); out.removeAll(); lock.unlock()
        let now = DispatchTime.now().uptimeNanoseconds
        tiles.refreshIdle(nowNs: now + 100_000_000) // too soon: nothing is sent
        usleep(100_000)
        lock.lock(); XCTAssertTrue(out.isEmpty); lock.unlock()
        tiles.refreshIdle(nowNs: now + TileEncoder.refreshIntervalNs + 1)
        waitFor(1)
        lock.lock(); let refreshed = out; lock.unlock()
        XCTAssertEqual(refreshed.count, 1)
        XCTAssertEqual(refreshed.first?.key, false)
    }
}

final class TileModeIntegrationTests: XCTestCase {
    func testTileNegotiationLayoutDatagramsAndStripKeyframeRequest() async throws {
        let server = StreamingServer(port: 0)
        server.expectedAuthToken = WirelessAuth.generateToken()
        server.onStreamPreparationRequested = { _, _, _, _, done in done(640, 480, 8) }
        let tileOn = expectation(description: "tile mode on")
        let layoutSeen = expectation(description: "tileLayout over TCP")
        let tileDatagram = expectation(description: "strip datagram over UDP")
        let stripKeyframe = expectation(description: "tileKeyframe reaches the host")
        let idsContinue = expectation(description: "strip frame ids continue across a re-layout")
        server.onTileModeChanged = { active in
            guard active else { return }
            tileOn.fulfill()
            server.sendTileLayout(TileLayout(width: 640, height: 480, count: 4))
            server.sendTileFrame(tile: 3, data: Data([0, 0, 0, 1]) + Data(repeating: 7, count: 1500),
                                 timestamp: DispatchTime.now().uptimeNanoseconds, isKeyframe: true, group: TileFrameGroup(id: 1, strips: 8))
            // Re-layout (pipeline rebuild): ids must not restart, or datagrams
            // still queued from before would make the new ones look old.
            server.sendTileLayout(TileLayout(width: 640, height: 480, count: 4))
            server.sendTileFrame(tile: 3, data: Data([0, 0, 0, 1, 9]),
                                 timestamp: DispatchTime.now().uptimeNanoseconds, isKeyframe: true, group: TileFrameGroup(id: 2, strips: 8))
        }
        server.onTileKeyframeRequested = { tile in if tile == 2 { stripKeyframe.fulfill() } }
        try await server.start(); defer { server.stop() }
        let queue = DispatchQueue(label: "tile.integration")
        let tcp = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.boundPort))!, using: .tcp)
        defer { tcp.cancel() }
        var input = Data(); var datagrams: NWConnection?; var sawLayout = false; var sawTile = false
        var strip3Ids = Set<UInt32>()
        defer { datagrams?.cancel() }
        func parse() {
            while let type = input.first {
                if type == 20 {
                    guard input.count >= 7 else { return }
                    let n = Int(input[input.startIndex + 5]) * 256 + Int(input[input.startIndex + 6])
                    guard input.count >= n + 7 else { return }
                    let message = try! XCTUnwrap(StreamExtension.decodeBody(Data(input.dropFirst(7).prefix(n))))
                    input.removeFirst(n + 7)
                    if message["kind"] as? String == "hello" {
                        XCTAssertEqual(message["tiles"] as? Int, 4)
                        let token = Data(base64Encoded: message["udpToken"] as! String)!
                        let port = NWEndpoint.Port(rawValue: UInt16(message["udpPort"] as! Int))!
                        var answer = StreamExtension.encode(["version": 1, "kind": "capabilities", "udpVideo": 2, "tiles": 4])!
                        answer.append(contentsOf: [15, 0, 0, 2, 128, 0, 0, 1, 224])
                        tcp.send(content: answer, completion: .idempotent)
                        let udp = NWConnection(host: "127.0.0.1", port: port, using: .udp); datagrams = udp
                        func receiveUDP() {
                            udp.receiveMessage { data, _, _, error in
                                guard error == nil else { return }
                                if let data, data.count > 10, data[data.startIndex + 8] & 2 != 0, data[data.startIndex + 9] == 3 {
                                    let id = data.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                                    if strip3Ids.insert(id).inserted, strip3Ids.count == 2 {
                                        XCTAssertEqual(strip3Ids, [1, 2])
                                        idsContinue.fulfill()
                                    }
                                }
                                if let data, data.count > 10, data[data.startIndex + 8] & 2 != 0, !sawTile {
                                    sawTile = true
                                    XCTAssertEqual(data[data.startIndex + 9], 3) // strip index
                                    XCTAssertEqual(data[data.startIndex + 8] & 1, 1) // keyframe flag
                                    tileDatagram.fulfill()
                                    tcp.send(content: StreamExtension.encode(["version": 1, "kind": "tileKeyframe", "tile": 2])!, completion: .idempotent)
                                }
                                receiveUDP()
                            }
                        }
                        udp.stateUpdateHandler = { state in
                            if case .ready = state {
                                receiveUDP()
                                queue.asyncAfter(deadline: .now() + 0.2) { udp.send(content: Data("SSU2".utf8) + token, completion: .idempotent) }
                            }
                        }; udp.start(queue: queue)
                    } else if message["kind"] as? String == "tileLayout", !sawLayout {
                        sawLayout = true
                        XCTAssertEqual((message["strips"] as? [[String: Any]])?.count, 4)
                        layoutSeen.fulfill()
                    }
                } else if type == 14 { input.removeFirst()
                } else if type == 1 { guard input.count >= 13 else { return }; input.removeFirst(13)
                } else if type == 11 || type == 17 || type == 10 { guard input.count >= 2 else { return }; input.removeFirst(2)
                } else if type == 6 || type == 0 {
                    let header = type == 6 ? 14 : 5
                    guard input.count >= header else { return }
                    let n = input.dropFirst().prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                    guard input.count >= header + n else { return }; input.removeFirst(header + n)
                } else { XCTFail("unexpected message \(type)"); return }
            }
        }
        func receiveTCP() {
            tcp.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, done, error in
                guard !done, error == nil else { return }
                if let data { input.append(data); parse() }; receiveTCP()
            }
        }
        tcp.stateUpdateHandler = { state in
            if case .ready = state { tcp.send(content: Data([19, 13, 8]), completion: .idempotent); receiveTCP() }
        }
        tcp.start(queue: queue)
        await fulfillment(of: [tileOn, layoutSeen, tileDatagram, stripKeyframe, idsContinue], timeout: 5)
    }

    func testUSBClientGetsStripsOverTCPWithGroupPrefix() async throws {
        let server = StreamingServer(port: 0)
        server.onStreamPreparationRequested = { _, _, _, _, done in done(640, 480, 8) }
        let layoutSeen = expectation(description: "tileLayout with sync")
        let stripSeen = expectation(description: "strip message over TCP")
        let payload = Data([0, 0, 0, 1]) + Data(repeating: 7, count: 3000)
        server.onTileModeChanged = { active in
            guard active else { return }
            server.sendTileLayout(TileLayout(width: 640, height: 480, count: 4))
            server.sendTileFrame(tile: 2, data: payload, timestamp: DispatchTime.now().uptimeNanoseconds,
                                 isKeyframe: true, group: TileFrameGroup(id: 0x01020304, strips: 0b0100))
        }
        try await server.start(); defer { server.stop() }
        let queue = DispatchQueue(label: "tile.tcp")
        let tcp = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.boundPort))!, using: .tcp)
        defer { tcp.cancel() }
        var input = Data()
        func parse() {
            while let type = input.first {
                if type == 20 {
                    guard input.count >= 7 else { return }
                    let n = Int(input[input.startIndex + 5]) * 256 + Int(input[input.startIndex + 6])
                    guard input.count >= n + 7 else { return }
                    let message = try! XCTUnwrap(StreamExtension.decodeBody(Data(input.dropFirst(7).prefix(n))))
                    input.removeFirst(n + 7)
                    if message["kind"] as? String == "hello" {
                        var answer = StreamExtension.encode(["version": 1, "kind": "capabilities", "tiles": 4, "tileSync": 1, "tileTcp": 1])!
                        answer.append(contentsOf: [15, 0, 0, 2, 128, 0, 0, 1, 224])
                        tcp.send(content: answer, completion: .idempotent)
                    } else if message["kind"] as? String == "tileLayout" {
                        XCTAssertEqual(message["sync"] as? Int, 1)
                        layoutSeen.fulfill()
                    }
                } else if type == 21 {
                    guard input.count >= 7 else { return }
                    let n = input.dropFirst(3).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                    guard input.count >= 7 + n else { return }
                    XCTAssertEqual(input[input.startIndex + 1], 2)
                    XCTAssertEqual(input[input.startIndex + 2], 1)
                    XCTAssertEqual(Data(input.dropFirst(7).prefix(n)), Data([1, 2, 3, 4, 0b0100]) + payload)
                    input.removeFirst(7 + n)
                    stripSeen.fulfill()
                } else if type == 14 { input.removeFirst()
                } else if type == 1 { guard input.count >= 13 else { return }; input.removeFirst(13)
                } else if type == 11 || type == 17 || type == 10 { guard input.count >= 2 else { return }; input.removeFirst(2)
                } else if type == 6 || type == 0 {
                    let header = type == 6 ? 14 : 5
                    guard input.count >= header else { return }
                    let n = input.dropFirst().prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                    guard input.count >= header + n else { return }; input.removeFirst(header + n)
                } else { XCTFail("unexpected message \(type)"); return }
            }
        }
        func receiveTCP() {
            tcp.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, done, error in
                guard !done, error == nil else { return }
                if let data { input.append(data); parse() }; receiveTCP()
            }
        }
        tcp.stateUpdateHandler = { state in
            if case .ready = state { tcp.send(content: Data([19, 13, 8]), completion: .idempotent); receiveTCP() }
        }
        tcp.start(queue: queue)
        await fulfillment(of: [layoutSeen, stripSeen], timeout: 5, enforceOrder: true)
    }
}

final class TileSpeedPolicyTests: XCTestCase {
    func testModeratelySlowStripsGetSpeedButKeepQuality() {
        var policy = TileSpeedPolicy(quality: 0.9)
        XCTAssertFalse(policy.update(p50: 14))
        XCTAssertTrue(policy.update(p50: 18))
        XCTAssertTrue(policy.prioritizingSpeed)
        for _ in 0..<20 { XCTAssertFalse(policy.update(p50: 19)) }
        XCTAssertEqual(policy.quality, 0.9)
    }

    func testOverloadLowersQualityToTheFloorAndRecoveryRestoresIt() {
        var policy = TileSpeedPolicy(quality: 0.9)
        for _ in 0..<12 { _ = policy.update(p50: 40) }
        XCTAssertEqual(policy.quality, TileSpeedPolicy.minQuality, accuracy: 0.001)
        // Between the two limits nothing changes, so it cannot oscillate there.
        for _ in 0..<20 { XCTAssertFalse(policy.update(p50: 22)) }
        for _ in 0..<(4 * TileSpeedPolicy.calmSecondsToRestore) { _ = policy.update(p50: 15) }
        XCTAssertEqual(policy.quality, 0.9, accuracy: 0.001)
        XCTAssertTrue(policy.prioritizingSpeed)
        for _ in 0..<TileSpeedPolicy.calmSecondsToRestore { _ = policy.update(p50: 5) }
        XCTAssertFalse(policy.prioritizingSpeed)
    }
}
