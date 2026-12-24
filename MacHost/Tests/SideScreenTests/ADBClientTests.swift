import XCTest
import Darwin
@testable import SideScreen

final class ADBClientTests: XCTestCase {
    // A loopback fake, not the user's ADB daemon. Fragment every response to
    // exercise stream framing rather than assuming a recv returns one message.
    private func server(_ replies: [(String, String)], run: (ADBClient) throws -> Void) throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        XCTAssertEqual(withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }, 0)
        XCTAssertEqual(listen(listener, 1), 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        let done = expectation(description: "protocol completed")
        DispatchQueue.global().async {
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { done.fulfill(); return }
            defer { close(fd); done.fulfill() }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            var noSignal: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, 4)
            func read(_ count: Int) -> String {
                var bytes = [UInt8]()
                for _ in 0..<count {
                    var byte: UInt8 = 0
                    guard recv(fd, &byte, 1, 0) == 1 else { return "" }
                    bytes.append(byte)
                }
                return String(decoding: bytes, as: UTF8.self)
            }
            for (request, response) in replies {
                guard let count = Int(read(4), radix: 16) else { XCTFail("Missing frame header"); return }
                XCTAssertEqual(read(count), request)
                for var byte in response.utf8 { _ = send(fd, &byte, 1, 0) }
            }
        }
        try run(ADBClient(port: UInt16(bigEndian: address.sin_port)))
        wait(for: [done], timeout: 3)
    }

    func testDeviceListExcludesWirelessUnauthorizedAndOffline() throws {
        let body = "usb123 device usb:123 model:Tablet\nwifi:5555 device product:test\nlocked unauthorized usb:456\noff offline usb:789\n"
        try server([("host:devices-l", "OKAY" + String(format: "%04x", body.utf8.count) + body)]) {
            XCTAssertEqual(try $0.devices(), ["usb123"])
        }
    }

    func testReverseListAndSetupUseSelectedTransport() throws {
        let body = "UsbFfs tcp:54321 tcp:54321\n"
        try server([("host:transport:usb123", "OKAY"),
                    ("reverse:list-forward", "OKAY" + String(format: "%04x", body.utf8.count) + body)]) {
            XCTAssertEqual(try $0.reverseList(serial: "usb123"), body)
        }
        try server([("host:transport:usb123", "OKAY"),
                    ("reverse:forward:tcp:54321;tcp:54321", "OKAYOKAY")]) {
            XCTAssertNoThrow(try $0.reverse(serial: "usb123", port: 54321))
        }
        try server([("host:transport:usb123", "OKAY"),
                    ("reverse:killforward:tcp:54321", "OKAYOKAY")]) {
            XCTAssertNoThrow(try $0.removeReverse(serial: "usb123", port: 54321))
        }
    }

    func testRejectionAndTruncatedFramesFailCleanly() throws {
        try server([("host:devices-l", "FAIL0004nope")]) { XCTAssertThrowsError(try $0.devices()) }
        try server([("host:devices-l", "OKAY00")]) { XCTAssertThrowsError(try $0.devices()) }
    }
}
