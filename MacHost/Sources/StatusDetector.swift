import Foundation
import SystemConfiguration

enum StatusDetector {
    static func wifiReachable() -> Bool {
        guard let reach = SCNetworkReachabilityCreateWithName(nil, "1.1.1.1") else { return false }
        var flags = SCNetworkReachabilityFlags()
        guard SCNetworkReachabilityGetFlags(reach, &flags) else { return false }
        return flags.contains(.reachable) && !flags.contains(.connectionRequired)
    }

    struct USBStatus {
        let serverAvailable: Bool
        let devices: [String]
        let reverseConfigured: Bool
        let reverseConfiguredPorts: Set<UInt16>
    }

    static func usbStatus(ports: [UInt16]) -> USBStatus {
        let client = ADBClient()
        do {
            let devices = try client.devices()
            let reverseLists = devices.compactMap { try? client.reverseList(serial: $0) }
            func includes(_ port: UInt16, in list: String) -> Bool {
                list.contains("tcp:\(port) tcp:\(port)") &&
                list.contains("tcp:\(port + 1) tcp:\(port + 1)")
            }
            let configured = Set(ports.filter { port in reverseLists.contains { includes(port, in: $0) } })
            let ready = !ports.isEmpty && reverseLists.contains { list in
                ports.allSatisfy { includes($0, in: list) }
            }
            return USBStatus(serverAvailable: true, devices: devices,
                             reverseConfigured: ready,
                             reverseConfiguredPorts: configured)
        } catch {
            return USBStatus(serverAvailable: false, devices: [], reverseConfigured: false,
                             reverseConfiguredPorts: [])
        }
    }
}
