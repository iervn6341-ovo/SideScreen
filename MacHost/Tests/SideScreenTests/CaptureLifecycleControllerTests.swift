import XCTest
@testable import SideScreen

final class CaptureLifecycleControllerTests: XCTestCase {
    func testSleepSuppressesFallbackUntilWakeRecoveryFinishes() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming()

        XCTAssertTrue(lifecycle.prepareForSleep())
        XCTAssertTrue(lifecycle.shouldIgnoreStreamStop)
        XCTAssertFalse(lifecycle.beginFallback())

        let token = lifecycle.beginWakeRecovery()
        XCTAssertNotNil(token)
        XCTAssertTrue(lifecycle.shouldIgnoreStreamStop)
        XCTAssertTrue(lifecycle.completeRecovery(token!))
        XCTAssertFalse(lifecycle.shouldIgnoreStreamStop)
    }

    func testFailedWakeRecoveryAllowsRealFallback() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming()
        XCTAssertTrue(lifecycle.prepareForSleep())

        let token = lifecycle.beginWakeRecovery()!
        XCTAssertTrue(lifecycle.failRecovery(token))
        XCTAssertTrue(lifecycle.beginFallback())
        XCTAssertTrue(lifecycle.shouldIgnoreStreamStop)
    }

    func testIntentionalRuntimeRestartDoesNotTriggerFallback() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming()

        let token = lifecycle.beginRuntimeRecovery()!
        XCTAssertTrue(lifecycle.shouldIgnoreStreamStop)
        XCTAssertFalse(lifecycle.beginFallback())
        XCTAssertTrue(lifecycle.completeRecovery(token))
        XCTAssertFalse(lifecycle.shouldIgnoreStreamStop)
    }

    func testStoppingInvalidatesPendingRecovery() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming()
        XCTAssertTrue(lifecycle.prepareForSleep())
        let token = lifecycle.beginWakeRecovery()!

        lifecycle.stopStreaming()

        XCTAssertFalse(lifecycle.completeRecovery(token))
        XCTAssertTrue(lifecycle.shouldIgnoreStreamStop)
        XCTAssertFalse(lifecycle.beginFallback())
    }

    func testRepeatedSleepNotificationIsIdempotent() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming()

        XCTAssertTrue(lifecycle.prepareForSleep())
        XCTAssertFalse(lifecycle.prepareForSleep())
    }

    func testNewSleepInvalidatesWakeRecoveryAlreadyInProgress() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming()
        XCTAssertTrue(lifecycle.prepareForSleep())
        let staleToken = lifecycle.beginWakeRecovery()!

        XCTAssertTrue(lifecycle.prepareForSleep())
        XCTAssertFalse(lifecycle.completeRecovery(staleToken))
        XCTAssertNotNil(lifecycle.beginWakeRecovery())
    }
}
