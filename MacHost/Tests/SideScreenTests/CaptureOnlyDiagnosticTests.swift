import XCTest
@testable import SideScreen
final class CaptureOnlyDiagnosticTests: XCTestCase {
    func testOnlyRecentExplicitRequestsAreAccepted() {
        XCTAssertTrue(CaptureOnlyDiagnostic.accepts(1000, now: 1000))
        XCTAssertTrue(CaptureOnlyDiagnostic.accepts(1000, now: 1599))
        XCTAssertFalse(CaptureOnlyDiagnostic.accepts(1000, now: 1600))
        XCTAssertFalse(CaptureOnlyDiagnostic.accepts(1001, now: 1000))
        XCTAssertFalse(CaptureOnlyDiagnostic.accepts(.nan, now: 1000))
    }
}
