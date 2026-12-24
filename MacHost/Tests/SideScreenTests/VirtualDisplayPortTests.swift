import XCTest
@testable import SideScreen

final class VirtualDisplayPortTests: XCTestCase {
    func testEachDisplayReservesDistinctVideoControlUdpAndDiagnosticPorts() {
        let slots = (0..<DisplaySettings.maxDisplayCount).compactMap {
            DisplaySettings.port(base: 54321, displayIndex: $0)
        }
        XCTAssertEqual(slots, [54321, 54325, 54329, 54333])
        let allPorts = slots.flatMap { base in (0...3).map { Int(base) + $0 } }
        XCTAssertEqual(Set(allPorts).count, 4 * DisplaySettings.maxDisplayCount)
    }

    func testRejectsPortOverflow() {
        XCTAssertNil(DisplaySettings.port(base: 65530, displayIndex: 1))
        XCTAssertNil(DisplaySettings.port(base: 0, displayIndex: 0))
        XCTAssertNil(DisplaySettings.port(base: 54321, displayIndex: 4))
    }

    func testDisplayModesPersistAndOnlyUsbDisplaysReceiveReversePorts() {
        let suite = "SideScreenModeTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Could not create isolated user defaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = DisplaySettings(defaults: defaults)
        settings.displayCount = 3
        XCTAssertTrue(settings.wirelessPorts().isEmpty)
        settings.setMode(.wireless, for: 0)
        settings.setMode(.wireless, for: 2)
        XCTAssertEqual(settings.usbPorts(), [54325])
        XCTAssertEqual(settings.wirelessPorts().map { $0.index }, [0, 2])
        XCTAssertEqual(settings.wirelessPorts().map { $0.port }, [54321, 54329])
        XCTAssertEqual(settings.firstWirelessPort(), 54321)
        XCTAssertTrue(settings.hasUSBDisplay)
        XCTAssertTrue(settings.hasWirelessDisplay)

        let restored = DisplaySettings(defaults: defaults)
        XCTAssertEqual(restored.displayCount, 3)
        XCTAssertEqual(restored.mode(for: 0), .wireless)
        XCTAssertEqual(restored.mode(for: 1), .usb)
        XCTAssertEqual(restored.mode(for: 2), .wireless)
    }

    func testDisplayProfilesStayIndependentAndPersist() {
        let suite = "SideScreenProfileTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Could not create isolated user defaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = DisplaySettings(defaults: defaults)
        settings.displayCount = 3
        settings.setProfileValue(\.resolution, "2560x1440", for: 1)
        settings.setProfileValue(\.touchEnabled, false, for: 1)
        settings.setProfileValue(\.shadowLift, 24.0, for: 2)
        settings.setProfileValue(\.refreshRate, 90, for: 2)

        XCTAssertEqual(settings.profile(for: 0).resolution, "1920x1200")
        XCTAssertTrue(settings.profile(for: 0).touchEnabled)
        XCTAssertEqual(settings.profile(for: 1).resolution, "2560x1440")
        XCTAssertFalse(settings.profile(for: 1).touchEnabled)
        XCTAssertTrue(settings.profile(for: 2).touchEnabled)
        XCTAssertEqual(settings.profile(for: 2).shadowLift, 24)

        let restored = DisplaySettings(defaults: defaults)
        XCTAssertEqual(restored.profile(for: 1).resolution, "2560x1440")
        XCTAssertFalse(restored.profile(for: 1).touchEnabled)
        XCTAssertEqual(restored.profile(for: 2).refreshRate, 90)
        XCTAssertEqual(restored.profile(for: 2).shadowLift, 24)
    }
}
