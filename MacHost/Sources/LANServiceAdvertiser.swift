import CryptoKit
import Foundation

/// DNS-SD describes the existing authenticated video listener, never a probe port.
struct LANServiceRecord: Equatable {
    static let serviceType = "_sidescreen-lan._tcp."
    let macName: String
    let display: Int // one-based, as shown in Mac settings
    let port: UInt16
    let pairingID: String
    let codePort: UInt16?

    init(macName: String, display: Int, port: UInt16, token: Data, codePort: UInt16? = nil) {
        let cleaned = macName.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces)
        self.macName = Self.prefix(cleaned.isEmpty ? "Mac" : cleaned, bytes: 120)
        self.display = display
        self.port = port
        self.codePort = codePort
        self.pairingID = SHA256.hash(data: token).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    var serviceName: String {
        let suffix = " - Display \(display)"
        return Self.prefix(macName, bytes: 63 - suffix.utf8.count) + suffix
    }

    var txtRecord: [String: Data] {
        var values = ["v": "1", "name": macName, "display": String(display), "pair": pairingID]
        if let codePort { values["cp"] = String(codePort) }
        return values.mapValues { Data($0.utf8) }
    }

    private static func prefix(_ string: String, bytes: Int) -> String {
        var result = ""
        for character in string {
            guard result.utf8.count + String(character).utf8.count <= bytes else { break }
            result.append(character)
        }
        return result
    }
}

protocol LANServicePublishing {
    func publish()
    func stop()
}

extension NetService: LANServicePublishing {}

/// NetService publication belongs to the main run loop. No new socket is opened.
final class LANServiceAdvertiser: NSObject, NetServiceDelegate {
    private struct Published {
        let record: LANServiceRecord
        let service: LANServicePublishing
    }
    private var published: [Int: Published] = [:]
    private let factory: ((LANServiceRecord) -> LANServicePublishing)?

    init(factory: ((LANServiceRecord) -> LANServicePublishing)? = nil) {
        self.factory = factory
    }

    func update(_ records: [LANServiceRecord]) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [self] in update(records) }
            return
        }
        let desired = Dictionary(uniqueKeysWithValues: records.map { ($0.display, $0) })
        for (display, existing) in published where desired[display] != existing.record {
            existing.service.stop()
            published.removeValue(forKey: display)
        }
        for record in records where published[record.display] == nil {
            let service: LANServicePublishing
            if let factory {
                service = factory(record)
            } else {
                let netService = NetService(domain: "local.", type: LANServiceRecord.serviceType,
                                            name: record.serviceName, port: Int32(record.port))
                netService.delegate = self
                netService.setTXTRecord(NetService.data(fromTXTRecord: record.txtRecord))
                service = netService
            }
            published[record.display] = Published(record: record, service: service)
            service.publish()
        }
    }

    func stop() { update([]) }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        debugLog("LAN service publication failed for \(sender.name): \(errorDict)")
    }
}
