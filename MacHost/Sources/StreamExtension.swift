import Foundation

/// Fork extension v1. Type 19 is payload-free opt-in. Type 20 is only
/// exchanged after opt-in: SSX1 + UInt16BE length + UTF-8 JSON (max 4096).
/// Legacy 11–18 meanings are untouched. Unknown version/kind is skipped as
/// one framed message; malformed namespace/length closes the connection.
enum StreamExtension {
    static let magic = Data("SSX1".utf8)
    static func encode(_ object: [String: Any]) -> Data? {
        guard JSONSerialization.isValidJSONObject(object),
              let body = try? JSONSerialization.data(withJSONObject: object),
              (1...4096).contains(body.count) else { return nil }
        var packet = Data([20]); packet.append(magic)
        packet.append(UInt8(body.count >> 8)); packet.append(UInt8(body.count & 255))
        packet.append(body)
        return packet
    }
    static func intersect(rendererWidth: Int?, rendererHeight: Int?, decoderWidth: Int?, decoderHeight: Int?) -> (Int?, Int?) {
        guard let rw = rendererWidth, let rh = rendererHeight else { return (decoderWidth, decoderHeight) }
        guard var dw = decoderWidth, var dh = decoderHeight else { return (rw, rh) }
        // The surface may still be portrait before the host's orientation is
        // applied. Normalize axes before intersecting, otherwise a landscape
        // decoder budget and portrait surface become a small square.
        if (rw > rh) != (dw > dh) { swap(&dw, &dh) }
        return (min(rw, dw), min(rh, dh))
    }

    static func decodeBody(_ body: Data) -> [String: Any]? {
        guard (1...4096).contains(body.count),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              object["version"] as? Int == 1 else { return nil }
        return object
    }
}
