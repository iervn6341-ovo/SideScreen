import XCTest
@testable import SideScreen

final class CaptureLifecycleControllerTests: XCTestCase {
    func testNoReceiverDoesNotCaptureOrEnterFallback() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming(receiverConnected: false)
        XCTAssertFalse(lifecycle.canSubmitFrames)
        XCTAssertTrue(lifecycle.shouldIgnoreStreamStop)
        XCTAssertNil(lifecycle.beginRuntimeRecovery())
        XCTAssertFalse(lifecycle.beginFallback())
        let token = lifecycle.resumeForReceiver()!
        XCTAssertTrue(lifecycle.completeRecovery(token))
        XCTAssertTrue(lifecycle.canSubmitFrames)
        XCTAssertNil(lifecycle.resumeForReceiver()) // duplicate connected event
    }

    func testDisconnectInvalidatesRecoveryAndReconnectUsesNewGeneration() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming(receiverConnected: false)
        let old = lifecycle.resumeForReceiver()!
        XCTAssertTrue(lifecycle.suspendForReceiver())
        XCTAssertFalse(lifecycle.suspendForReceiver())
        XCTAssertFalse(lifecycle.canSubmitFrames)
        XCTAssertFalse(lifecycle.completeRecovery(old))
        XCTAssertFalse(lifecycle.failRecovery(old))
        let current = lifecycle.resumeForReceiver()!
        XCTAssertNotEqual(current, old)
        XCTAssertTrue(lifecycle.completeRecovery(current))
    }

    func testWakeWithoutReceiverDoesNotStartCapture() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming(receiverConnected: false)
        XCTAssertTrue(lifecycle.prepareForSleep())
        XCTAssertNil(lifecycle.beginWakeRecovery())
        XCTAssertFalse(lifecycle.canSubmitFrames)
        XCTAssertFalse(lifecycle.beginFallback())
        let token = lifecycle.resumeForReceiver()!
        XCTAssertTrue(lifecycle.completeRecovery(token))
    }

    func testReceiverReconnectDuringSleepWaitsForSystemWake() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming()
        XCTAssertTrue(lifecycle.prepareForSleep())
        XCTAssertTrue(lifecycle.suspendForReceiver())
        XCTAssertNil(lifecycle.resumeForReceiver())
        XCTAssertFalse(lifecycle.canSubmitFrames)
        let token = lifecycle.beginWakeRecovery()!
        XCTAssertTrue(lifecycle.completeRecovery(token))
        XCTAssertTrue(lifecycle.canSubmitFrames)
    }

    func testStopRejectsLateReceiverReconnect() {
        var lifecycle = CaptureLifecycleController()
        lifecycle.startStreaming(receiverConnected: false)
        lifecycle.stopStreaming()
        XCTAssertNil(lifecycle.resumeForReceiver())
        XCTAssertFalse(lifecycle.canSubmitFrames)
    }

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
