import XCTest
@testable import SideScreen

final class ActiveRateWindowTests: XCTestCase {
    func testFirstActiveSampleReportsWithoutWaitingAFullSecond() {
        var window = ActiveRateWindow(
            reportIntervalNs: 1_000_000_000,
            firstReportIntervalNs: 250_000_000,
            idleResetNs: 500_000_000
        )

        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 1_000_000_000))
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 1_125_000_000))
        let sample = window.record(bytes: 1_000_000, nowNs: 1_250_000_000)

        XCTAssertEqual(sample?.fps ?? 0, 8, accuracy: 0.001)
        XCTAssertEqual(sample?.mbps ?? 0, 64, accuracy: 0.001)
    }

    func testIdleGapStartsFreshActiveWindow() {
        var window = ActiveRateWindow(
            reportIntervalNs: 250_000_000,
            idleResetNs: 500_000_000
        )

        XCTAssertNil(window.record(bytes: 10_000_000, nowNs: 1_000_000_000))
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 3_000_000_000))
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 3_125_000_000))
        let sample = window.record(bytes: 1_000_000, nowNs: 3_250_000_000)

        XCTAssertEqual(sample?.fps ?? 0, 8, accuracy: 0.001)
        XCTAssertEqual(sample?.mbps ?? 0, 64, accuracy: 0.001)
    }

    func testResetDropsPreviousCounters() {
        var window = ActiveRateWindow(
            reportIntervalNs: 250_000_000,
            idleResetNs: 500_000_000
        )

        XCTAssertNil(window.record(bytes: 10_000_000, nowNs: 1_000_000_000))
        window.reset()
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 2_000_000_000))
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 2_125_000_000))
        let sample = window.record(bytes: 1_000_000, nowNs: 2_250_000_000)

        XCTAssertEqual(sample?.mbps ?? 0, 64, accuracy: 0.001)
    }

    func testStripsOfOneFrameCountOnceButAllTheirBytesCount() {
        var window = ActiveRateWindow(reportIntervalNs: 1_000_000_000, idleResetNs: 500_000_000)
        XCTAssertNil(window.record(bytes: 0, nowNs: 1_000_000_000))
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 1_400_000_000))
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 1_400_000_000, countFrame: false))
        XCTAssertNil(window.record(bytes: 1_000_000, nowNs: 1_800_000_000))
        let sample = window.record(bytes: 1_000_000, nowNs: 2_000_000_000, countFrame: false)
        XCTAssertEqual(sample?.fps ?? 0, 2, accuracy: 0.001)
        XCTAssertEqual(sample?.mbps ?? 0, 32, accuracy: 0.001)
    }
}
