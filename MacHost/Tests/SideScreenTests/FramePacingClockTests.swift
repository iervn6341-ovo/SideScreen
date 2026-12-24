import CoreMedia
import XCTest
@testable import SideScreen

final class FramePacingClockTests: XCTestCase {
    func testDuplicatesDoNotFillActive120HzGaps() {
        let interval = FramePacingClock.replayIntervalNs(targetFrameRate: 120)
        XCTAssertEqual(interval, 33_333_333)
        let fresh: UInt64 = 1_000_000_000
        XCTAssertFalse(FramePacingClock.shouldSubmit(nowNs: fresh + 8_333_333, lastSubmissionNs: fresh, intervalNs: interval))
        XCTAssertFalse(FramePacingClock.shouldSubmit(nowNs: fresh + 16_666_666, lastSubmissionNs: fresh, intervalNs: interval))
        XCTAssertTrue(FramePacingClock.shouldSubmit(nowNs: fresh + interval, lastSubmissionNs: fresh, intervalNs: interval))
    }

    func testDuplicateCadencePreservesWarmIdleAtAllRates() {
        for fps in [10, 30, 60, 90, 120] {
            XCTAssertEqual(FramePacingClock.replayIntervalNs(targetFrameRate: fps),
                           FramePacingClock.submissionIntervalNs(targetFrameRate: fps, nowNs: 10_000_000_000, lastActivityNs: 1))
        }
    }

    func testInputReservesCapacityForFreshFrameEvenWhenReplayIsDue() {
        let input: UInt64 = 2_000_000_000
        XCTAssertTrue(FramePacingClock.shouldSubmit(nowNs: input, lastSubmissionNs: 1, intervalNs: 66_666_666))
        XCTAssertFalse(FramePacingClock.mayReplay(nowNs: input, pendingWakeRequestNs: input))
        XCTAssertFalse(FramePacingClock.mayReplay(nowNs: input + 99_999_999, pendingWakeRequestNs: input))
        // Arrival of real content clears the request immediately, not at a timer boundary.
        XCTAssertTrue(FramePacingClock.mayReplay(nowNs: input + 1, pendingWakeRequestNs: nil))
    }

    func testNoOpInputCannotSuppressKeepaliveForever() {
        XCTAssertTrue(FramePacingClock.mayReplay(nowNs: 100_000_100, pendingWakeRequestNs: 100))
        XCTAssertFalse(FramePacingClock.mayReplay(nowNs: 99, pendingWakeRequestNs: 100))
    }

    func testWarmIdleCadenceKeepsQuarterRateWithUsefulFloor() {
        XCTAssertEqual(FramePacingClock.warmIdleFrameRate(targetFrameRate: 120), 30)
        XCTAssertEqual(FramePacingClock.warmIdleFrameRate(targetFrameRate: 60), 15)
        XCTAssertEqual(FramePacingClock.warmIdleFrameRate(targetFrameRate: 30), 15)
        XCTAssertEqual(FramePacingClock.warmIdleFrameRate(targetFrameRate: 10), 10)
    }

    func testActivityImmediatelySelectsTargetCadence() {
        XCTAssertEqual(
            FramePacingClock.submissionIntervalNs(
                targetFrameRate: 60,
                nowNs: 1_000,
                lastActivityNs: 999,
                holdNs: 100
            ),
            16_666_666
        )
    }

    func testExpiredActivitySelectsWarmIdleCadence() {
        XCTAssertEqual(
            FramePacingClock.submissionIntervalNs(
                targetFrameRate: 60,
                nowNs: 1_100,
                lastActivityNs: 999,
                holdNs: 100
            ),
            66_666_666
        )
    }

    func testClockSkewCannotKeepPacingActive() {
        XCTAssertFalse(
            FramePacingClock.isActive(
                nowNs: 100,
                lastActivityNs: 101
            )
        )
    }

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

    func testCaptureIntervalLeavesRoomForAnEarlyDisplayUpdate() {
        XCTAssertEqual(ScreenCapture.captureInterval(fps: 60), CMTime(value: 1, timescale: 120))
        XCTAssertEqual(ScreenCapture.captureInterval(fps: 120), CMTime(value: 1, timescale: 240))
        XCTAssertEqual(ScreenCapture.captureInterval(fps: 0), CMTime(value: 1, timescale: 2))
    }
}
