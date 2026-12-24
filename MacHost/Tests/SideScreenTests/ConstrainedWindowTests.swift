import AppKit
import XCTest
@testable import SideScreen

final class ConstrainedWindowTests: XCTestCase {
    private let screen = NSRect(x: 0, y: 0, width: 1800, height: 1100)
    private let size = NSSize(width: 480, height: 780)

    func testFrameWithAGrabbablePartStaysPut() {
        for origin in [NSPoint(x: 300, y: 200), NSPoint(x: 1700, y: 200), NSPoint(x: -380, y: 200), NSPoint(x: 300, y: 1050)] {
            let frame = NSRect(origin: origin, size: size)
            XCTAssertEqual(ConstrainedWindow.reachableFrame(frame, in: screen), frame)
        }
    }

    func testFrameOffEachSideIsBroughtBackOnlyAsFarAsNeeded() {
        func reachable(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            ConstrainedWindow.reachableFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), in: screen).origin
        }
        XCTAssertEqual(reachable(2500, 200), NSPoint(x: 1700, y: 200))
        XCTAssertEqual(reachable(-2000, 200), NSPoint(x: -380, y: 200))
        XCTAssertEqual(reachable(300, 3000), NSPoint(x: 300, y: 1050))
        XCTAssertEqual(reachable(300, -2000), NSPoint(x: 300, y: -730))
    }
}
