import CryptoKit
import Darwin
import Foundation

/// Compact, authenticated endpoint announcement read over BLE GATT.
///
/// BLE is discovery-only: the 32-byte pairing token is never included in the
/// BLE payload. It authenticates the short-lived Wi-Fi endpoint, then the
/// existing wireless handshake authenticates the actual stream connection.
enum BLEDiscoveryProtocol {
    static let serviceUUID = "7A1E0001-6B2C-4D91-A1F0-5D0E531D5001"
    static let endpointCharacteristicUUID = "7A1E0002-6B2C-4D91-A1F0-5D0E531D5001"

    static let payloadSize = 31
    static let timeSlotSeconds: UInt64 = 30

    private static let magic = Data("SSB1".utf8)
    private static let version: UInt8 = 1
    private static let tagSize = 16

    /// Wire format (31 bytes):
    /// [magic 4][version 1][unix slot u32][TCP port u16][IPv4 4][HMAC tag 16]
    /// The tag is HMAC-SHA256(pairingToken, preceding 15 bytes), truncated to
    /// 128 bits. It binds freshness and the complete Wi-Fi endpoint.
    static func makeEndpointPayload(
        token: Data,
        host: String,
        port: UInt16,
        now: Date = Date()
    ) -> Data? {
        guard token.count == 32, let address = ipv4Bytes(host) else { return nil }

        let slot64 = UInt64(max(0, now.timeIntervalSince1970)) / timeSlotSeconds
        guard slot64 <= UInt64(UInt32.max) else { return nil }

        var prefix = Data(capacity: payloadSize - tagSize)
        prefix.append(magic)
        prefix.append(version)
        appendBigEndian(UInt32(slot64), to: &prefix)
        appendBigEndian(port, to: &prefix)
        prefix.append(contentsOf: address)

        let key = SymmetricKey(data: token)
        let authenticationCode = HMAC<SHA256>.authenticationCode(for: prefix, using: key)
        var payload = prefix
        payload.append(contentsOf: authenticationCode.prefix(tagSize))
        return payload
    }

    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        var address = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var encoded = value.bigEndian
        withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
    }
}
