import Foundation
import Darwin

/// ADB smart-socket client. Connects only to the existing loopback server;
/// never launches tools, scans PATH, opens keys or reads removable volumes.
/// Protocol: AOSP adb OVERVIEW.TXT / SERVICES.TXT.
struct ADBClient {
    var port: UInt16 = 5037
    enum Failure: Error { case unavailable, protocolError, rejected }

    private func session<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 0, tv_usec: 500_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw Failure.unavailable }
        return try body(fd)
    }

    private func read(_ fd: Int32, count: Int) throws -> String {
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < count {
                let n = recv(fd, buffer.baseAddress!.advanced(by: offset), count - offset, 0)
                guard n > 0 else { throw Failure.protocolError }
                offset += n
            }
        }
        guard let string = String(bytes: bytes, encoding: .utf8) else { throw Failure.protocolError }
        return string
    }

    private func payload(_ fd: Int32) throws -> String {
        guard let length = Int(try read(fd, count: 4), radix: 16), length <= 65535 else {
            throw Failure.protocolError
        }
        return try read(fd, count: length)
    }

    private func request(_ fd: Int32, _ command: String) throws {
        let body = Array(command.utf8)
        guard body.count <= 65535 else { throw Failure.protocolError }
        let data = Array(String(format: "%04x", body.count).utf8) + body
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < data.count {
                let n = send(fd, buffer.baseAddress!.advanced(by: offset), data.count - offset, 0)
                guard n > 0 else { throw Failure.unavailable }
                offset += n
            }
        }
        guard try read(fd, count: 4) == "OKAY" else { throw Failure.rejected }
    }

    func devices() throws -> [String] {
        try session { fd in
            try request(fd, "host:devices-l")
            return try payload(fd).split(separator: "\n").compactMap { line in
                let fields = line.split(whereSeparator: { $0.isWhitespace })
                guard fields.count >= 3, fields[1] == "device",
                      fields.contains(where: { $0.hasPrefix("usb:") }) else { return nil }
                return String(fields[0])
            }
        }
    }

    func reverseList(serial: String) throws -> String {
        try session { fd in
            try request(fd, "host:transport:\(serial)")
            try request(fd, "reverse:list-forward")
            return try payload(fd)
        }
    }

    func reverse(serial: String, port: UInt16) throws {
        try session { fd in
            try request(fd, "host:transport:\(serial)")
            try request(fd, "reverse:forward:tcp:\(port);tcp:\(port)")
            // The first OKAY opens the service; the second reports the result.
            guard try read(fd, count: 4) == "OKAY" else { throw Failure.rejected }
        }
    }

    /// Remove only SideScreen's mapping for this device port. Leave other
    /// apps' reverse mappings and the ADB server untouched.
    func removeReverse(serial: String, port: UInt16) throws {
        try session { fd in
            try request(fd, "host:transport:\(serial)")
            try request(fd, "reverse:killforward:tcp:\(port)")
            guard try read(fd, count: 4) == "OKAY" else { throw Failure.rejected }
        }
    }
}
