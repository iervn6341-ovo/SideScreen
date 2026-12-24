import XCTest
@testable import SideScreen
final class SharpTextProfileTests: XCTestCase {
    func testProfileUsesHiDPIAt60AndOnlyChangesSelectedDisplay() {
        let name = "SideScreen.tests.text.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = DisplaySettings(defaults: defaults)
        settings.displayCount = 2
        let other = settings.profile(for: 1)
        settings.applySharpTextProfile(for: 0)
        let p = settings.profile(for: 0)
        XCTAssertTrue(p.hiDPI)
        XCTAssertEqual(p.effectiveRefreshRate, 60)
        XCTAssertEqual(p.effectiveQuality, "high")
        XCTAssertEqual(p.effectiveBitrate, 40)
        XCTAssertEqual(settings.profile(for: 1), other)
        let output = StreamResolutionPolicy.resolve(
            logical: .init(width: 1920, height: 1200), physical: .init(width: 3840, height: 2400),
            clientRender: .init(width: 2800, height: 1752), hiDPI: p.hiDPI,
            refreshRate: p.effectiveRefreshRate, bitrateMbps: p.effectiveBitrate,
            quality: p.effectiveQuality, gamingBoost: p.gamingBoost, codec: .hevc)
        XCTAssertEqual(output, .init(width: 2800, height: 1750))
    }
    func testRunningProfileCannotSilentlyRestartDisplays() {
        let name = "SideScreen.tests.text.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = DisplaySettings(defaults: defaults)
        let original = settings.profile(for: 0)
        settings.isRunning = true
        settings.applySharpTextProfile(for: 0)
        XCTAssertEqual(settings.profile(for: 0), original)
    }
}
