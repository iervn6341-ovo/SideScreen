import CoreBluetooth
import Foundation

/// Publishes the current Wi-Fi endpoint as an authenticated GATT read.
/// No IP address, device name, port, or stable host identifier is placed in
/// the advertisement itself; passive observers see only the service UUID.
final class BLEDiscoveryAdvertiser: NSObject, CBPeripheralManagerDelegate {
    private let queue = DispatchQueue(label: "com.sidescreen.ble-discovery", qos: .utility)
    private let serviceUUID = CBUUID(string: BLEDiscoveryProtocol.serviceUUID)
    private let characteristicUUID = CBUUID(string: BLEDiscoveryProtocol.endpointCharacteristicUUID)

    private var manager: CBPeripheralManager!
    private var shouldAdvertise = false
    private var serviceRegistered = false
    private var token: Data?
    private var port: UInt16?

    override init() {
        super.init()
        manager = CBPeripheralManager(
            delegate: self,
            queue: queue,
            options: [CBPeripheralManagerOptionShowPowerAlertKey: false]
        )
    }

    func start(token: Data, port: UInt16) {
        queue.async { [weak self] in
            guard let self else { return }
            self.token = token
            self.port = port
            self.shouldAdvertise = true
            self.registerServiceIfPossible()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.shouldAdvertise = false
            self.token = nil
            self.port = nil
            self.manager.stopAdvertising()
            self.manager.removeAllServices()
            self.serviceRegistered = false
            debugLog("BLE discovery stopped")
        }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        if peripheral.state == .poweredOn {
            registerServiceIfPossible()
        } else {
            serviceRegistered = false
            debugLog("BLE discovery unavailable: CoreBluetooth state=\(peripheral.state.rawValue)")
        }
    }

    func peripheralManager(
        _ peripheral: CBPeripheralManager,
        didAdd service: CBService,
        error: Error?
    ) {
        guard service.uuid == serviceUUID else { return }
        if let error {
            serviceRegistered = false
            debugLog("BLE discovery service registration failed: \(error.localizedDescription)")
            return
        }
        guard shouldAdvertise else { return }
        peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceUUID]])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            debugLog("BLE discovery advertising failed: \(error.localizedDescription)")
        } else {
            debugLog("BLE discovery advertising service \(BLEDiscoveryProtocol.serviceUUID)")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        guard request.characteristic.uuid == characteristicUUID else {
            peripheral.respond(to: request, withResult: .requestNotSupported)
            return
        }
        guard shouldAdvertise,
              let token,
              let port,
              let host = LANAddressResolver.primaryIPv4(),
              let payload = BLEDiscoveryProtocol.makeEndpointPayload(token: token, host: host, port: port)
        else {
            peripheral.respond(to: request, withResult: .unlikelyError)
            return
        }
        guard request.offset <= payload.count else {
            peripheral.respond(to: request, withResult: .invalidOffset)
            return
        }

        request.value = Data(payload.dropFirst(request.offset))
        peripheral.respond(to: request, withResult: .success)
    }

    private func registerServiceIfPossible() {
        guard shouldAdvertise, manager.state == .poweredOn, !serviceRegistered else { return }

        let characteristic = CBMutableCharacteristic(
            type: characteristicUUID,
            properties: [.read],
            value: nil,
            permissions: [.readable]
        )
        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [characteristic]
        serviceRegistered = true
        manager.add(service)
    }
}
