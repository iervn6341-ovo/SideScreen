import XCTest
@testable import SideScreen

final class StreamExtensionTests: XCTestCase {
    func testPortraitSurfaceDoesNotTurnLandscapeBudgetIntoSquare() {
        let size = StreamExtension.intersect(rendererWidth: 1752, rendererHeight: 2800,
                                            decoderWidth: 2560, decoderHeight: 1600)
        XCTAssertEqual(size.0, 1600); XCTAssertEqual(size.1, 2560)
        let absent = StreamExtension.intersect(rendererWidth: 1752, rendererHeight: 2800,
                                              decoderWidth: nil, decoderHeight: nil)
        XCTAssertEqual(absent.0, 1752); XCTAssertEqual(absent.1, 2800)
    }
    func testEnvelopeLengthAndNamespace() throws {
        let encoded = try XCTUnwrap(StreamExtension.encode(["version": 1, "kind": "capabilities", "deviceID": UUID().uuidString]))
        XCTAssertEqual(encoded.first, 20)
        XCTAssertEqual(Data(encoded.dropFirst().prefix(4)), Data("SSX1".utf8))
        XCTAssertEqual(Int(encoded[5]) * 256 + Int(encoded[6]), encoded.count - 7)
        XCTAssertEqual(StreamExtension.decodeBody(Data(encoded.dropFirst(7)))?["kind"] as? String, "capabilities")
    }
    func testRejectsOversizeMalformedAndUnsupportedVersions() {
        XCTAssertNil(StreamExtension.encode(["payload": String(repeating: "x", count: 4096)]))
        XCTAssertNil(StreamExtension.decodeBody(Data("broken".utf8)))
        XCTAssertNil(StreamExtension.decodeBody(Data("{\"version\":2}".utf8)))
        XCTAssertNotNil(StreamExtension.decodeBody(Data("{\"version\":1,\"kind\":\"future\"}".utf8)))
    }
    func testAutoRateBoundsHysteresisAndRecovery() {
        var policy = ReceiverRatePolicy()
        XCTAssertNil(policy.update(ceiling: 100, ageMs: 100, pending: 3, fps: 60))
        XCTAssertEqual(policy.update(ceiling: 100, ageMs: 100, pending: 3, fps: 60), 80)
        for _ in 0..<100 { _ = policy.update(ceiling: 100, ageMs: 100, pending: 3, fps: 60) }
        XCTAssertEqual(policy.current, 20)
        for _ in 0..<100 { _ = policy.update(ceiling: 100, ageMs: 5, pending: 0, fps: 60) }
        XCTAssertEqual(policy.current, 100)
        XCTAssertNil(policy.update(ceiling: 35, ageMs: 5, pending: 0, fps: 60))
        XCTAssertEqual(policy.current, 35)
        XCTAssertNil(policy.update(ceiling: 35, ageMs: .nan, pending: 0, fps: 60))
    }
}
