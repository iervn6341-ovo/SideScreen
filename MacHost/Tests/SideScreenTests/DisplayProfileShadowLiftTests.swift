import XCTest
@testable import SideScreen

final class DisplayProfileShadowLiftTests: XCTestCase {
    private func legacyJSON(shadowLift: Double) -> Data {
        Data("""
        {"resolution":"1920x1200","refreshRate":60,"hiDPI":false,"rotation":0,"touchEnabled":true,
         "bitrate":40,"quality":"medium","gamingBoost":false,"shadowLift":\(shadowLift),
         "showAllResolutions":false,"customWidth":1920,"customHeight":1200}
        """.utf8)
    }

    func testProfilesSavedBeforeTheSwitchKeepTheirLook() throws {
        let lifted = try JSONDecoder().decode(DisplayProfile.self, from: legacyJSON(shadowLift: 25))
        XCTAssertTrue(lifted.shadowLiftEnabled)
        XCTAssertEqual(lifted.effectiveShadowLift, 25)
        let plain = try JSONDecoder().decode(DisplayProfile.self, from: legacyJSON(shadowLift: 0))
        XCTAssertFalse(plain.shadowLiftEnabled)
        XCTAssertEqual(plain.effectiveShadowLift, 0)
    }

    func testSwitchedOffKeepsAmountButHandsEncodersZero() throws {
        var profile = try JSONDecoder().decode(DisplayProfile.self, from: legacyJSON(shadowLift: 30))
        profile.shadowLiftEnabled = false
        let roundTrip = try JSONDecoder().decode(DisplayProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(roundTrip, profile)
        XCTAssertEqual(roundTrip.shadowLift, 30)
        XCTAssertEqual(roundTrip.effectiveShadowLift, 0)
    }
}
