import XCTest
@testable import SideScreen

final class StreamResolutionPolicyTests: XCTestCase {
    private let logical = StreamResolutionPolicy.Size(width: 1920, height: 1200)
    private let physical = StreamResolutionPolicy.Size(width: 3840, height: 2400)

    func testMaximumQualityRespectsNegotiatedReceiverBudget() {
        let result = resolve(quality: "lossless", client: .init(width: 2560, height: 1600))
        XCTAssertEqual(result, .init(width: 2560, height: 1600))
    }

    func testHighTargetsClientNativeRenderer() {
        let result = resolve(quality: "high", client: .init(width: 2560, height: 1600))
        XCTAssertEqual(result, .init(width: 2560, height: 1600))
    }

    func testClientOrientationIsNormalizedToSource() {
        let result = resolve(quality: "high", client: .init(width: 1600, height: 2560))
        XCTAssertEqual(result, .init(width: 2560, height: 1600))
    }

    func testGamingUsesLogicalResolution() {
        let result = resolve(quality: "medium", client: physical, gamingBoost: true)
        XCTAssertEqual(result, logical)
    }

    func testH264ClampIsAppliedAfterProfileSelection() {
        let result = resolve(quality: "lossless", client: physical, codec: .h264)
        XCTAssertEqual(result, .init(width: 1728, height: 1088))
    }

    private func resolve(
        quality: String,
        client: StreamResolutionPolicy.Size?,
        gamingBoost: Bool = false,
        codec: StreamCodec = .hevc
    ) -> StreamResolutionPolicy.Size {
        StreamResolutionPolicy.resolve(
            logical: logical,
            physical: physical,
            clientRender: client,
            hiDPI: true,
            refreshRate: 120,
            bitrateMbps: 60,
            quality: quality,
            gamingBoost: gamingBoost,
            codec: codec
        )
    }
}
