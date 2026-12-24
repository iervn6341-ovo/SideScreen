import XCTest
@testable import SideScreen
final class TransportFrameGateTests: XCTestCase {
    func testBackpressureReleasesImmediatelyOnCompletion() {
        let gate = TransportFrameGate()
        XCTAssertTrue(gate.isOpen)
        XCTAssertFalse(gate.update(tcpFrames: 4, pending: false, udp: false))
        XCTAssertFalse(gate.isOpen)
        XCTAssertTrue(gate.update(tcpFrames: 3, pending: false, udp: false))
        XCTAssertTrue(gate.isOpen) // no timer or idle grace period
        XCTAssertFalse(gate.update(tcpFrames: 2, pending: false, udp: false))
    }
    func testPendingFrameKeepsRawSubmissionPaused() {
        let gate = TransportFrameGate()
        gate.update(tcpFrames: 2, pending: true, udp: false)
        XCTAssertFalse(gate.isOpen)
        XCTAssertTrue(gate.update(tcpFrames: 0, pending: false, udp: false))
    }
    func testUDPAndNewSessionDoNotInheritTCPPressure() {
        let gate = TransportFrameGate()
        gate.update(tcpFrames: 4, pending: true, udp: false)
        XCTAssertTrue(gate.update(tcpFrames: 4, pending: true, udp: true))
        XCTAssertTrue(gate.isOpen)
        gate.update(tcpFrames: 4, pending: true, udp: false)
        XCTAssertTrue(gate.update(tcpFrames: 0, pending: false, udp: false))
    }
}
