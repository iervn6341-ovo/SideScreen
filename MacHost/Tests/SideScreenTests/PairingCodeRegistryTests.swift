import Darwin
import Foundation
import SideScreenPairing
import XCTest
@testable import SideScreen

final class PairingCodeRegistryTests: XCTestCase {
    private func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0); guard fd >= 0 else { throw CodePairingError.network }
        defer { close(fd) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET); address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw CodePairingError.network }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        return UInt16(bigEndian: address.sin_port)
    }
    @MainActor
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Pairing server state did not update"); throw CodePairingError.network
    }
    @MainActor
    func testRealTCPExchangeIsOneTimeAndDoesNotNeedAStreamConnection() async throws {
        let cp = try freePort(); let port = cp - 3
        let token = Data(0..<32); let pair = CodePairing.pairingID(token)
        let registry = PairingCodeRegistry(); defer { registry.stop() }
        registry.configure([PairingCodeTarget(port: port, token: token, name: "Test Mac")])
        try await wait { registry.displays[port]?.available == true }
        registry.generate(port: port); try await wait { registry.displays[port]?.code != nil }
        let code = registry.displays[port]!.code!
        let grant = try await CodePairingClient.pair(host: "127.0.0.1", pairingPort: cp, streamPort: port, pair: pair, code: code)
        XCTAssertEqual(grant.token, token); XCTAssertEqual(grant.port, port)
        XCTAssertEqual(grant.host, "127.0.0.1")
        try await wait { registry.displays[port]?.code == nil }
        do {
            _ = try await CodePairingClient.pair(host: "127.0.0.1", pairingPort: cp, streamPort: port, pair: pair, code: code)
            XCTFail("A used code must fail")
        } catch { XCTAssertEqual(error as? CodePairingError, .unavailable) }
    }
    @MainActor
    func testFiveWrongTCPProofsLockTheCodeAndNewCodeRecovers() async throws {
        let cp = try freePort(); let port = cp - 3
        let token = Data(repeating: 7, count: 32); let pair = CodePairing.pairingID(token)
        let registry = PairingCodeRegistry(); defer { registry.stop() }
        registry.configure([PairingCodeTarget(port: port, token: token, name: "Test Mac")])
        try await wait { registry.displays[port]?.available == true }
        registry.generate(port: port); try await wait { registry.displays[port]?.code != nil }
        let code = registry.displays[port]!.code!
        let wrong = code == "000000" ? "000001" : "000000"
        for _ in 0..<5 {
            do {
                _ = try await CodePairingClient.pair(host: "127.0.0.1", pairingPort: cp, streamPort: port, pair: pair, code: wrong)
                XCTFail("Wrong PIN must fail")
            } catch { XCTAssertEqual(error as? CodePairingError, .rejected) }
        }
        do {
            _ = try await CodePairingClient.pair(host: "127.0.0.1", pairingPort: cp, streamPort: port, pair: pair, code: code)
            XCTFail("Locked PIN must fail")
        } catch { XCTAssertEqual(error as? CodePairingError, .locked) }
        registry.generate(port: port)
        try await wait { registry.displays[port]?.remaining == 5 }
        let newCode = registry.displays[port]!.code!
        _ = try await CodePairingClient.pair(host: "127.0.0.1", pairingPort: cp, streamPort: port, pair: pair, code: newCode)
    }
}
