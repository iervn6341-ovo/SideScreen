import XCTest
@testable import SideScreen
final class ReceiverFeedbackTests: XCTestCase {
    func testLegacyReportAndMalformedNetworkMetrics() {
        let old: [String: Any] = ["decodedFps": 30, "decodeAgeMs": 5, "pending": 0]
        XCTAssertEqual(ReceiverFeedback(old)?.assemblyMaxMs, 0)
        for invalid: Any in [Double.nan, -1.0, "slow", true] {
            var report = old; report["assemblyMaxMs"] = invalid
            XCTAssertNil(ReceiverFeedback(report))
        }
    }
    func testStageTimingsAreOptionalAndValidated() {
        let report: [String: Any] = ["stageCount": 30, "stageTotalMs": 20.5, "stageTotalMaxMs": 41, "stageDecodeMs": 3,
                                     "stageMainQueueMs": 1, "stageDrawWaitMs": 4, "stageDrawableMs": 2,
                                     "stageRenderMs": 2.5, "stagePresentMs": 8, "pingMs": 12]
        let stages = ReceiverStageTimings(report)
        XCTAssertEqual(stages?.count, 30)
        XCTAssertEqual(stages?.presentMs, 8)
        XCTAssertEqual(stages?.pingMs, 12)
        XCTAssertEqual(stages?.gateMs, 0)
        XCTAssertEqual(stages?.groupsPartial, 0)
        var withGate = report; withGate["stageGateMs"] = 3.5; withGate["tileGroupsComplete"] = 58; withGate["tileGroupsPartial"] = 2
        XCTAssertEqual(ReceiverStageTimings(withGate)?.gateMs, 3.5)
        XCTAssertEqual(ReceiverStageTimings(withGate)?.groupsComplete, 58)
        XCTAssertEqual(ReceiverStageTimings(withGate)?.groupsPartial, 2)
        XCTAssertNil(ReceiverStageTimings(["decodedFps": 30]))
        var noPing = report; noPing["pingMs"] = nil
        XCTAssertNotNil(ReceiverStageTimings(noPing))
        XCTAssertNil(ReceiverStageTimings(noPing)?.pingMs)
        var invalid = report; invalid["stageRenderMs"] = -1
        XCTAssertNil(ReceiverStageTimings(invalid))
    }
    func testNetworkLossReducesRateEvenWhenDecoderIsFast() {
        var policy = ReceiverRatePolicy()
        _ = policy.update(ceiling:40, ageMs:5, pending:0, fps:60, lossEvents:1)
        XCTAssertEqual(policy.update(ceiling:40, ageMs:5, pending:0, fps:60, lossEvents:1), 32)
    }
    func testStaticLowFrameRateDoesNotReduceBitrate() {
        var policy = ReceiverRatePolicy()
        for _ in 0..<10 { _ = policy.update(ceiling:40, ageMs:0, pending:0, fps:60) }
        XCTAssertEqual(policy.current, 40)
    }
    func testNoCompletedFramesDoesNotRaiseBitrateAfterCongestion() {
        var policy = ReceiverRatePolicy()
        for _ in 0..<2 { _ = policy.update(ceiling:40, ageMs:5, pending:0, fps:60, lossEvents:1) }
        for _ in 0..<10 { _ = policy.update(ceiling:40, ageMs:0, pending:0, fps:60, hasDecodedFrames:false) }
        XCTAssertEqual(policy.current,32)
    }
    func testUDPSubmissionReopensWithoutTimer() {
        let gate = TransportFrameGate()
        gate.update(tcpFrames:0, pending:false, udp:true, udpFrames:2)
        XCTAssertFalse(gate.isOpen)
        XCTAssertTrue(gate.update(tcpFrames:0, pending:false, udp:true, udpFrames:1))
    }
}
