import XCTest
@testable import SideScreen

final class BLEDiscoveryProtocolTests: XCTestCase {
    func testGoldenPayloadMatchesAndroidDecoder() throws {
        let token = Data((0..<32).map(UInt8.init))
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let payload = try XCTUnwrap(
            BLEDiscoveryProtocol.makeEndpointPayload(
                token: token,
                host: "192.168.4.2",
                port: 54_321,
                now: now
            )
        )

        XCTAssertEqual(payload.count, 31)
        XCTAssertEqual(
            payload.map { String(format: "%02x", $0) }.joined(),
            "53534231010360aa2ad431c0a80402ae6471bf396ef678056bf83b81836ccb"
        )
    }

    func testRejectsInvalidTokenAndNonIPv4Endpoint() {
        XCTAssertNil(
            BLEDiscoveryProtocol.makeEndpointPayload(
                token: Data(repeating: 0, count: 31),
                host: "192.168.1.2",
                port: 54_321
            )
        )
        XCTAssertNil(
            BLEDiscoveryProtocol.makeEndpointPayload(
                token: Data(repeating: 0, count: 32),
                host: "studio-mac.local",
                port: 54_321
            )
        )
    }
}
