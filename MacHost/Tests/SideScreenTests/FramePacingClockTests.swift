import XCTest
@testable import SideScreen

final class FramePacingClockTests: XCTestCase {
    func testFirstCachedFrameCanBeSubmitted() {
        XCTAssertTrue(
            FramePacingClock.shouldSubmit(
                nowNs: 100,
                lastSubmissionNs: 0,
                intervalNs: 16
            )
        )
    }

    func testWaitsForFullFrameInterval() {
        XCTAssertFalse(
            FramePacingClock.shouldSubmit(
                nowNs: 115,
                lastSubmissionNs: 100,
                intervalNs: 16
            )
        )
        XCTAssertTrue(
            FramePacingClock.shouldSubmit(
                nowNs: 116,
                lastSubmissionNs: 100,
                intervalNs: 16
            )
        )
    }

    func testConcurrentNewerTimestampDoesNotUnderflow() {
        XCTAssertFalse(
            FramePacingClock.shouldSubmit(
                nowNs: 100,
                lastSubmissionNs: 101,
                intervalNs: 16
            )
        )
    }
}
