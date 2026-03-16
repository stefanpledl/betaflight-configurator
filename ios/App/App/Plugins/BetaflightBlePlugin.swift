import Foundation
import Capacitor
import CoreBluetooth

// MARK: - Known BLE device profiles (mirrors devices.js)

private struct BleProfile {
    let name: String
    let serviceUUID: CBUUID
    let writeUUID: CBUUID
    let notifyUUID: CBUUID
}

private let knownProfiles: [BleProfile] = [
    BleProfile(name: "CC2541",
               serviceUUID: CBUUID(string: "0000FFE0-0000-1000-8000-00805F9B34FB"),
               writeUUID:   CBUUID(string: "0000FFE1-0000-1000-8000-00805F9B34FB"),
               notifyUUID:  CBUUID(string: "0000FFE2-0000-1000-8000-00805F9B34FB")),
    BleProfile(name: "HC-05",
               serviceUUID: CBUUID(string: "00001101-0000-1000-8000-00805F9B34FB"),
               writeUUID:   CBUUID(string: "00001101-0000-1000-8000-00805F9B34FB"),
               notifyUUID:  CBUUID(string: "00001101-0000-1000-8000-00805F9B34FB")),
    BleProfile(name: "HM-10",
               serviceUUID: CBUUID(string: "0000FFE1-0000-1000-8000-00805F9B34FB"),
               writeUUID:   CBUUID(string: "0000FFE1-0000-1000-8000-00805F9B34FB"),
               notifyUUID:  CBUUID(string: "0000FFE1-0000-1000-8000-00805F9B34FB")),
    BleProfile(name: "HM-11",
               serviceUUID: CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"),
               writeUUID:   CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"),
               notifyUUID:  CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")),
    BleProfile(name: "Nordic NRF",
               serviceUUID: CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"),
               writeUUID:   CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"),
               notifyUUID:  CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")),
    BleProfile(name: "SpeedyBee V1",
               serviceUUID: CBUUID(string: "00001000-0000-1000-8000-00805F9B34FB"),
               writeUUID:   CBUUID(string: "00001001-0000-1000-8000-00805F9B34FB"),
               notifyUUID:  CBUUID(string: "00001002-0000-1000-8000-00805F9B34FB")),
    BleProfile(name: "SpeedyBee V2",
               serviceUUID: CBUUID(string: "0000ABF0-0000-1000-8000-00805F9B34FB"),
               writeUUID:   CBUUID(string: "0000ABF1-0000-1000-8000-00805F9B34FB"),
               notifyUUID:  CBUUID(string: "0000ABF2-0000-1000-8000-00805F9B34FB")),
    BleProfile(name: "DroneBridge",
               serviceUUID: CBUUID(string: "0000DB32-0000-1000-8000-00805F9B34FB"),
               writeUUID:   CBUUID(string: "0000DB33-0000-1000-8000-00805F9B34FB"),
               notifyUUID:  CBUUID(string: "0000DB34-0000-1000-8000-00805F9B34FB")),
]

// Service UUID lookup table for quick matching
private let knownServiceMap: [CBUUID: BleProfile] = {
    var map: [CBUUID: BleProfile] = [:]
    for profile in knownProfiles {
        map[profile.serviceUUID] = profile
    }
    return map
}()

// MARK: - Discovered peripheral cache

private struct DiscoveredPeripheral {
    let peripheral: CBPeripheral
    let profile: BleProfile
    var rssi: Int
    var name: String
}

// MARK: - Plugin

@objc(BetaflightBlePlugin)
public class BetaflightBlePlugin: CAPPlugin, CAPBridgedPlugin, CBCentralManagerDelegate, CBPeripheralDelegate {

    public let identifier = "BetaflightBlePlugin"
    public let jsName = "BetaflightBle"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "getDevices", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "connect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "disconnect", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "send", returnType: CAPPluginReturnPromise),
    ]

    private static let restoreIdentifier = "betaflight.ble.central"
    private static let scanDuration: TimeInterval = 2.0
    private static let fallbackScanDuration: TimeInterval = 3.0

    private var centralManager: CBCentralManager!
    private var discovered: [UUID: DiscoveredPeripheral] = [:]
    private var scanCall: CAPPluginCall?
    private var scanTimer: DispatchWorkItem?

    private var connectedPeripheral: CBPeripheral?
    private var activeProfile: BleProfile?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var connectCall: CAPPluginCall?
    private var disconnectCall: CAPPluginCall?
    private var pendingSendCall: CAPPluginCall?

    // MARK: - Lifecycle

    public override func load() {
        centralManager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier]
        )
    }

    // MARK: - Plugin Methods

    @objc func getDevices(_ call: CAPPluginCall) {
        guard centralManager.state == .poweredOn else {
            call.reject("Bluetooth is not powered on")
            return
        }

        // Cancel any in-progress scan before starting a new one
        if let pendingScan = scanCall {
            centralManager.stopScan()
            scanTimer?.cancel()
            pendingScan.reject("Scan cancelled by new scan request")
        }

        discovered.removeAll()
        scanCall = call

        let serviceUUIDs = knownProfiles.map { $0.serviceUUID }

        centralManager.scanForPeripherals(
            withServices: serviceUUIDs,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )

        scheduleScanEnd(fallback: false)
    }

    @objc func connect(_ call: CAPPluginCall) {
        guard let addressStr = call.getString("address"),
              let uuid = UUID(uuidString: addressStr) else {
            call.reject("address is required and must be a valid UUID string")
            return
        }

        guard let serviceUuid = call.getString("serviceUuid") else {
            call.reject("serviceUuid is required")
            return
        }

        // Use JS-provided UUIDs as authoritative (matching Android plugin pattern)
        let profileCBUUID = CBUUID(string: serviceUuid)
        let writeUuid = call.getString("writeCharacteristic")
        let notifyUuid = call.getString("notifyCharacteristic")

        let resolvedProfile: BleProfile
        if let known = knownServiceMap[profileCBUUID] {
            resolvedProfile = known
        } else if let wUuid = writeUuid, let nUuid = notifyUuid {
            // Fallback: construct profile from JS-provided UUIDs (like Android's Unknown fallback)
            resolvedProfile = BleProfile(
                name: "Unknown",
                serviceUUID: profileCBUUID,
                writeUUID: CBUUID(string: wUuid),
                notifyUUID: CBUUID(string: nUuid)
            )
        } else {
            call.reject("Unknown service UUID: \(serviceUuid)")
            return
        }

        // Find peripheral from discovered list or system cache
        let peripheral: CBPeripheral
        if let entry = discovered[uuid] {
            peripheral = entry.peripheral
        } else if let cached = centralManager.retrievePeripherals(withIdentifiers: [uuid]).first {
            peripheral = cached
        } else {
            call.reject("Peripheral not found: \(addressStr)")
            return
        }

        connectCall = call
        activeProfile = resolvedProfile
        connectedPeripheral = peripheral
        peripheral.delegate = self
        centralManager.connect(peripheral, options: nil)
    }

    @objc func disconnect(_ call: CAPPluginCall) {
        guard let peripheral = connectedPeripheral else {
            call.resolve(["success": true])
            return
        }
        disconnectCall = call
        centralManager.cancelPeripheralConnection(peripheral)
    }

    @objc func send(_ call: CAPPluginCall) {
        guard let b64 = call.getString("data"),
              let data = Data(base64Encoded: b64) else {
            call.reject("data is required (base64)")
            return
        }

        guard let peripheral = connectedPeripheral,
              let characteristic = writeCharacteristic else {
            call.reject("Not connected")
            return
        }

        let writeType: CBCharacteristicWriteType =
            characteristic.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse

        // Chunk data if needed to respect MTU
        let maxLen = peripheral.maximumWriteValueLength(for: writeType)
        if data.count <= maxLen {
            peripheral.writeValue(data, for: characteristic, type: writeType)
        } else {
            var offset = 0
            while offset < data.count {
                let end = min(offset + maxLen, data.count)
                let chunk = data[offset..<end]
                peripheral.writeValue(chunk, for: characteristic, type: writeType)
                offset = end
            }
        }

        if writeType == .withResponse {
            // Wait for didWriteValueFor delegate callback
            pendingSendCall = call
        } else {
            call.resolve(["bytesSent": data.count])
        }
    }

    // MARK: - Scan Management

    private func scheduleScanEnd(fallback: Bool) {
        scanTimer?.cancel()
        let duration = fallback ? Self.fallbackScanDuration : Self.scanDuration
        let work = DispatchWorkItem { [weak self] in
            self?.finishScan(fallback: fallback)
        }
        scanTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    private func finishScan(fallback: Bool) {
        centralManager.stopScan()

        if discovered.isEmpty && !fallback {
            // Fallback: unfiltered scan
            centralManager.scanForPeripherals(withServices: nil, options: nil)
            scheduleScanEnd(fallback: true)
            return
        }

        var devices: [[String: Any]] = []
        for entry in discovered.values {
            devices.append([
                "address": entry.peripheral.identifier.uuidString,
                "name": entry.name,
                "rssi": entry.rssi,
                "serviceUuid": entry.profile.serviceUUID.uuidString.lowercased(),
                "writeCharacteristic": entry.profile.writeUUID.uuidString.lowercased(),
                "notifyCharacteristic": entry.profile.notifyUUID.uuidString.lowercased(),
            ])
        }

        scanCall?.resolve(["devices": devices])
        scanCall = nil
    }

    // MARK: - Profile Matching

    private func profileForPeripheral(
        _ peripheral: CBPeripheral,
        advertisementData: [String: Any] = [:]
    ) -> BleProfile? {
        // Match by advertised service UUIDs
        if let uuids = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] {
            for uuid in uuids {
                if let match = knownServiceMap[uuid] {
                    return match
                }
            }
        }

        // Fallback: name substring match
        if let pName = peripheral.name?.lowercased() {
            for profile in knownProfiles {
                if pName.contains(profile.name.lowercased()) {
                    return profile
                }
            }
        }

        return nil
    }

    private func cleanupConnection() {
        writeCharacteristic = nil
        notifyCharacteristic = nil
        connectedPeripheral = nil
        activeProfile = nil
        pendingSendCall = nil
    }

    // MARK: - CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn {
            scanCall?.reject("Bluetooth state: \(central.state.rawValue)")
            scanCall = nil
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        willRestoreState dict: [String: Any]
    ) {
        // Background state restoration
        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            for peripheral in peripherals {
                if peripheral.state == .connected {
                    if connectedPeripheral != nil {
                        // JS session was active — restore the peripheral reference
                        connectedPeripheral = peripheral
                        peripheral.delegate = self
                        // Re-discover services to repopulate characteristics
                        peripheral.discoverServices(nil)
                    } else {
                        // No active JS session — release the stale link
                        central.cancelPeripheralConnection(peripheral)
                    }
                }
            }
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let uuid = peripheral.identifier

        if discovered[uuid] != nil {
            discovered[uuid]?.rssi = RSSI.intValue
            return
        }

        guard let profile = profileForPeripheral(peripheral, advertisementData: advertisementData) else {
            return
        }

        let displayName = peripheral.name ?? profile.name
        discovered[uuid] = DiscoveredPeripheral(
            peripheral: peripheral,
            profile: profile,
            rssi: RSSI.intValue,
            name: displayName
        )
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let profile = activeProfile else {
            connectCall?.reject("No active profile")
            connectCall = nil
            return
        }
        peripheral.discoverServices([profile.serviceUUID])
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        cleanupConnection()
        connectCall?.reject("Connection failed: \(error?.localizedDescription ?? "unknown")")
        connectCall = nil
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        cleanupConnection()

        if let dc = disconnectCall {
            dc.resolve(["success": true])
            disconnectCall = nil
        } else {
            // Unexpected disconnect
            notifyListeners("disconnected", data: [:])
        }
    }

    // MARK: - CBPeripheralDelegate

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard error == nil, let services = peripheral.services else {
            connectCall?.reject("Service discovery failed: \(error?.localizedDescription ?? "unknown")")
            connectCall = nil
            return
        }

        guard let profile = activeProfile else {
            connectCall?.reject("No active profile during service discovery")
            connectCall = nil
            return
        }

        // Find matching service, with fallback to any known service
        var targetService: CBService?
        for service in services {
            if service.uuid == profile.serviceUUID {
                targetService = service
                break
            }
        }

        // SpeedyBee fallback: try other known services
        if targetService == nil {
            for service in services {
                if let fallback = knownServiceMap[service.uuid] {
                    activeProfile = fallback
                    targetService = service
                    break
                }
            }
        }

        guard let service = targetService, let resolvedProfile = activeProfile else {
            connectCall?.reject("Required BLE service not found")
            connectCall = nil
            return
        }

        peripheral.discoverCharacteristics(
            [resolvedProfile.writeUUID, resolvedProfile.notifyUUID],
            for: service
        )
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        guard error == nil, let chars = service.characteristics else {
            connectCall?.reject("Characteristic discovery failed")
            connectCall = nil
            return
        }

        guard let profile = activeProfile else {
            connectCall?.reject("No active profile during characteristic discovery")
            connectCall = nil
            return
        }

        for ch in chars {
            if ch.uuid == profile.writeUUID { writeCharacteristic = ch }
            if ch.uuid == profile.notifyUUID { notifyCharacteristic = ch }
        }

        guard writeCharacteristic != nil, let nc = notifyCharacteristic else {
            connectCall?.reject("Required BLE characteristics not found")
            connectCall = nil
            return
        }

        // Enable notifications — connect resolves after notification state is confirmed
        peripheral.setNotifyValue(true, for: nc)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error = error {
            connectCall?.reject("Failed to enable notifications: \(error.localizedDescription)")
            connectCall = nil
            return
        }

        // Notifications enabled — connection is fully ready
        connectCall?.resolve(["success": true])
        connectCall = nil
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let data = characteristic.value else { return }
        notifyListeners("dataReceived", data: ["data": data.base64EncodedString()])
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let call = pendingSendCall else { return }
        pendingSendCall = nil

        if let error = error {
            call.reject("Write failed: \(error.localizedDescription)")
        } else {
            call.resolve(["bytesSent": characteristic.value?.count ?? 0])
        }
    }
}
