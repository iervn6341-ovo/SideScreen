import XCTest
@testable import SideScreen

final class DisconnectNotifierTests: XCTestCase {
    func testDropNotifiesAfterGraceUnlessTheTabletReturns() {
        var posted: [(title: String, id: String)] = []
        var pending: [() -> Void] = []
        let notifier = DisconnectNotifier(grace: 2, post: { title, _, id in posted.append((title, id)) },
                                          schedule: { _, work in pending.append(work) })
        notifier.connected(display: 0)
        notifier.disconnected(display: 0, usb: true)
        notifier.connected(display: 0) // quick replug
        pending.forEach { $0() }; pending.removeAll()
        XCTAssertTrue(posted.isEmpty)

        notifier.disconnected(display: 1, usb: false)
        pending.forEach { $0() }
        XCTAssertEqual(posted.map(\.id), ["sidescreen.disconnect.1"])
        XCTAssertEqual(posted.first?.title, "Tablet disconnected")
    }
}
