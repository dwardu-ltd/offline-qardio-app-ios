//
//  BluetoothController.swift
//  OfflineQardioArm
//
//  Created by Edward Vella on 25/07/2025.
//

import CoreBluetooth
import os
import Foundation

class BluetoothController: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {

    static let shared: BluetoothController = BluetoothController()

    var simulateConnected: Bool = false

    let logger = Logger(subsystem: "OfflineQardioArm", category: "Bluetooth")

    var debugMode: Bool = true

    @Published var isBluetoothEnabled: Bool = false
    @Published var batteryLevel: UInt8 = 0 // Default value for battery level
    /// False until the battery level has actually been received from the device,
    /// so the UI doesn't warn about flat batteries when the level is simply unknown.
    @Published var batteryLevelKnown: Bool = false
    @Published var connectedPeripheral: CBPeripheral?
    @Published var bloodPressureReading: BloodPressureReading = BloodPressureReading(
        systolic: 0,
        diastolic: 0,
        atrialPressure: 0,
        pulseRate: 0,
        bloodPressureReadingProgress: .notStarted
    )
    /// In-app diagnostic log, shown in Settings > Bluetooth Log, so issues can be
    /// captured on a real device without Xcode attached.
    @Published private(set) var debugLog: [String] = []
    private let maxDebugLogLines = 500
    private let logTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private var onSuccessfulReading: ((BloodPressureReading) -> Void)?

    private var centralManager: CBCentralManager!

    /// Peripheral we have asked to connect to but which has not connected yet.
    /// CoreBluetooth requires a strong reference to be held while connecting.
    private var pendingPeripheral: CBPeripheral?

    private var characteristic: CBCharacteristic?
    private var readingCharacteristic: CBCharacteristic?
    private var batteryCharacteristic: CBCharacteristic?

    /// The QardioArm only allows subscriptions and commands over an encrypted (bonded) link.
    /// On a phone that has never bonded with the cuff, the first attempts fail with
    /// "Authentication/Encryption is insufficient", which makes iOS start pairing. We retry
    /// for a while so the operation succeeds once pairing completes.
    @Published var pairingProblem: Bool = false
    private var securityRetries: [CBUUID: Int] = [:]
    private let maxSecurityRetries = 8
    private let securityRetryDelay: TimeInterval = 2.0
    private var startCommandRetries = 0

    private static let bloodPressureServiceUUID = CBUUID(string: QardioArmBluetoothDevice.bloodPressureServiceString)
    private static let batteryServiceUUID = CBUUID(string: QardioArmBluetoothDevice.batteryServiceString)
    private static let measurementCharacteristicUUID = CBUUID(string: QardioArmBluetoothDevice.bloodPressureMeasurementCharacteristicString)
    private static let batteryLevelCharacteristicUUID = CBUUID(string: QardioArmBluetoothDevice.batteryServiceLevelCharacteristicString)

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }

    // MARK: - Diagnostics

    func log(_ message: String, level: OSLogType = .default) {
        logger.log(level: level, "\(message, privacy: .public)")
        let line = "\(logTimeFormatter.string(from: Date())) \(message)"
        let append = { [weak self] in
            guard let self else { return }
            self.debugLog.append(line)
            if self.debugLog.count > self.maxDebugLogLines {
                self.debugLog.removeFirst(self.debugLog.count - self.maxDebugLogLines)
            }
        }
        if Thread.isMainThread { append() } else { DispatchQueue.main.async(execute: append) }
    }

    func clearDebugLog() {
        debugLog.removeAll()
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private static func describe(_ properties: CBCharacteristicProperties) -> String {
        var names: [String] = []
        if properties.contains(.read) { names.append("read") }
        if properties.contains(.write) { names.append("write") }
        if properties.contains(.writeWithoutResponse) { names.append("writeNoResp") }
        if properties.contains(.notify) { names.append("notify") }
        if properties.contains(.indicate) { names.append("indicate") }
        if properties.contains(.authenticatedSignedWrites) { names.append("signedWrite") }
        if properties.contains(.notifyEncryptionRequired) { names.append("notifyEncReq") }
        if properties.contains(.indicateEncryptionRequired) { names.append("indicateEncReq") }
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }

    private static func isSecurityError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == CBATTErrorDomain else { return false }
        switch CBATTError.Code(rawValue: nsError.code) {
        case .insufficientAuthentication, .insufficientEncryption, .insufficientEncryptionKeySize, .insufficientAuthorization:
            return true
        default:
            return false
        }
    }

    private static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        return "\(nsError.localizedDescription) [\(nsError.domain) \(nsError.code)]"
    }

    // MARK: - State

    func getDeviceName() -> String {
        if simulateConnected {
            return "QardioArm"
        } else {
            return self.connectedPeripheral?.name ?? ""
        }
    }

    /*
     Check if the device is successfully connected. This also includes querying the characteristics.
     */
    func isDeviceConnected() -> Bool {
        return (self.connectedPeripheral?.state == .connected && self.characteristic != nil) || simulateConnected
    }

    private func resetConnectionState() {
        connectedPeripheral = nil
        pendingPeripheral = nil
        characteristic = nil
        readingCharacteristic = nil
        batteryCharacteristic = nil
        batteryLevelKnown = false
        batteryLevel = 0
        securityRetries = [:]
        startCommandRetries = 0
    }

    // MARK: - Peripheral delegate

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverServices error: (any Error)?
    ) {
        if let error = error {
            log("Error discovering services: \(Self.describe(error))", level: .error)
            return
        }

        guard let services = peripheral.services else {
            log("No services returned", level: .error)
            return
        }

        log("Discovered \(services.count) service(s): \(services.map { $0.uuid.uuidString }.joined(separator: ", "))")
        for service in services {
            switch service.uuid {
            case Self.bloodPressureServiceUUID, Self.batteryServiceUUID:
                peripheral.discoverCharacteristics(nil, for: service) // Discover all characteristics
            default:
                break
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    )
    {
        if let error = error {
            log("Error reading value for \(characteristic.uuid): \(Self.describe(error))", level: .error)
            return
        }

        guard let data = characteristic.value else {
            log("Value update with no data for \(characteristic.uuid)")
            return
        }

        log("<- \(characteristic.uuid): \(Self.hex(data))")

        switch characteristic.uuid {
        case Self.measurementCharacteristicUUID: // Blood Pressure Measurement Characteristic UUID
            if data.count >= 7 {
                // Blood pressure reading format is (bytes): Flags (1), Systolic (2), Diastolic (2), Arterial Pressure(2), Pulse Rate (2), Measurement Status (2)
                let flags = data[0]

                let systolic = Self.uint16LE(data, at: 1)
                let diastolic = Self.uint16LE(data, at: 3)
                let atrialPressure = Self.uint16LE(data, at: 5)

                // Pulse Rate is optional, so we check if it exists
                var pulseRate: UInt16 = 0
                var bloodPressureReadingProgress: BloodPressureReadingProgress = .started
                if (data.count >= 9) {
                    pulseRate = Self.uint16LE(data, at: 7)
                    if flags == 20 {
                        // Flags 0x14: pulse rate + measurement status present = final reading
                        bloodPressureReadingProgress = .completed
                    } else {
                        bloodPressureReadingProgress = .failed
                    }
                    if (systolic > 200) {
                        log("Reading failed because the systolic rate is above 200mmHg (\(systolic))", level: .error)
                        bloodPressureReadingProgress = .failed
                    }

                    if (data.count >= 11) {
                        let measurementStatus = Self.uint16LE(data, at: 9)
                        log("Measurement status: 0x\(String(format: "%04X", measurementStatus))")
                    }
                }

                self.bloodPressureReading.systolic = systolic
                self.bloodPressureReading.diastolic = diastolic
                self.bloodPressureReading.atrialPressure = atrialPressure
                self.bloodPressureReading.pulseRate = pulseRate

                if (self.bloodPressureReading.bloodPressureReadingProgress != .completed && self.bloodPressureReading.bloodPressureReadingProgress != .savedToHealthKit){
                    self.bloodPressureReading.bloodPressureReadingProgress = bloodPressureReadingProgress
                }

                log("Flags: \(flags) Systolic: \(systolic) Diastolic: \(diastolic) MAP: \(atrialPressure) Pulse: \(pulseRate) -> \(bloodPressureReadingProgress)")

                if (self.bloodPressureReading.bloodPressureReadingProgress == .completed) {
                    guard let onSuccessfulReading = self.onSuccessfulReading else {
                        return
                    }
                    onSuccessfulReading(self.bloodPressureReading)
                    self.bloodPressureReading.bloodPressureReadingProgress = .completed
                }
            } else {
                log("Measurement data is shorter than expected (\(data.count) bytes)", level: .error)
            }
        case Self.batteryLevelCharacteristicUUID: // Battery Level Characteristic UUID
            if let batteryLevel = data.first {
                log("Battery level: \(batteryLevel)%")
                self.batteryLevel = batteryLevel
                self.batteryLevelKnown = true
            } else {
                log("Battery level data is empty")
            }
        default:
            log("Data for unhandled characteristic \(characteristic.uuid)")
        }
    }

    private static func uint16LE(_ data: Data, at offset: Int) -> UInt16 {
        let start = data.startIndex + offset
        return UInt16(data[start]) | (UInt16(data[start + 1]) << 8)
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: (any Error)?
    )
    {
        if let error = error {
            log("Write to \(characteristic.uuid) FAILED: \(Self.describe(error))", level: .error)
            if Self.isSecurityError(error),
               bloodPressureReading.bloodPressureReadingProgress == .started,
               startCommandRetries < maxSecurityRetries {
                startCommandRetries += 1
                pairingProblem = true
                log("Cuff needs an encrypted link; retrying start in \(securityRetryDelay)s (attempt \(startCommandRetries)/\(maxSecurityRetries))")
                DispatchQueue.main.asyncAfter(deadline: .now() + securityRetryDelay) { [weak self] in
                    guard let self, self.bloodPressureReading.bloodPressureReadingProgress == .started else { return }
                    self.writeCommand(QardioArmBluetoothDevice.bloodPressureFeatureStartReadingValue, name: "start reading (retry)")
                }
            } else if bloodPressureReading.bloodPressureReadingProgress == .started {
                // Don't leave the user staring at "measuring" forever.
                bloodPressureReading.bloodPressureReadingProgress = .failed
            }
        } else {
            log("Write to \(characteristic.uuid) acknowledged")
            startCommandRetries = 0
            pairingProblem = false
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: (any Error)?
    ) {
        if let error = error {
            log("Error discovering characteristics for \(service.uuid): \(Self.describe(error))", level: .error)
            return
        }

        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            log("Service \(service.uuid) char \(characteristic.uuid) [\(Self.describe(characteristic.properties))]")
            switch characteristic.uuid {
            case QardioArmBluetoothDevice.bloodPressureFeatureCharacteristicId: // Qardio control characteristic, used to start/stop readings
                self.characteristic = characteristic // Store the characteristic for later use
                subscribeIfSupported(peripheral, characteristic)
            case Self.measurementCharacteristicUUID: // Blood Pressure Measurement (indicate)
                self.readingCharacteristic = characteristic
                subscribeIfSupported(peripheral, characteristic)
            case Self.batteryLevelCharacteristicUUID: // Battery Level
                self.batteryCharacteristic = characteristic
                // Don't rely on a notification arriving: many devices only notify when the
                // level changes, so explicitly read the current value as well.
                if characteristic.properties.contains(.read) {
                    log("-> read battery level")
                    peripheral.readValue(for: characteristic)
                }
                subscribeIfSupported(peripheral, characteristic)
            default:
                break
            }
        }
        // Publish the change so views re-evaluate isDeviceConnected()
        objectWillChange.send()
    }

    private func subscribeIfSupported(_ peripheral: CBPeripheral, _ characteristic: CBCharacteristic) {
        if characteristic.properties.contains(.notify) || characteristic.properties.contains(.indicate) {
            log("-> subscribe \(characteristic.uuid)")
            peripheral.setNotifyValue(true, for: characteristic)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: (any Error)?
    ) {
        if let error = error {
            log("Subscribe to \(characteristic.uuid) FAILED: \(Self.describe(error))", level: .error)
            let attempts = securityRetries[characteristic.uuid, default: 0]
            if Self.isSecurityError(error), attempts < maxSecurityRetries {
                securityRetries[characteristic.uuid] = attempts + 1
                pairingProblem = true
                log("Cuff needs an encrypted link; retrying subscribe to \(characteristic.uuid) in \(securityRetryDelay)s (attempt \(attempts + 1)/\(maxSecurityRetries))")
                DispatchQueue.main.asyncAfter(deadline: .now() + securityRetryDelay) { [weak self, weak peripheral] in
                    guard let self, let peripheral, peripheral.state == .connected,
                          peripheral === self.connectedPeripheral else { return }
                    peripheral.setNotifyValue(true, for: characteristic)
                }
            }
        } else {
            log("Subscribed to \(characteristic.uuid): isNotifying=\(characteristic.isNotifying)")
            securityRetries[characteristic.uuid] = nil
            pairingProblem = false
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        log("Peripheral ready for write without response")
    }

    // MARK: - Commands

    func hexToData(_ value: UInt16, bigEndian: Bool = true) -> Data {
        return withUnsafeBytes(of: bigEndian ? value.bigEndian : value.littleEndian) { Data($0) }
    }

    private func writeCommand(_ value: UInt16, name: String) {
        guard let peripheral = connectedPeripheral, let characteristic = self.characteristic else {
            log("Cannot send \(name): device not ready", level: .error)
            return
        }
        let data = hexToData(value, bigEndian: false)
        // Use the write type the characteristic actually supports.
        let type: CBCharacteristicWriteType = characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        log("-> \(name) \(characteristic.uuid): \(Self.hex(data)) (\(type == .withResponse ? "with" : "without") response)")
        peripheral.writeValue(data, for: characteristic, type: type)
    }

    func startReading(onSuccessfulReading: ((BloodPressureReading) -> Void)?) {
        if self.isDeviceConnected() {
            self.onSuccessfulReading = onSuccessfulReading
            startCommandRetries = 0
            bloodPressureReading.bloodPressureReadingProgress = .started
            writeCommand(QardioArmBluetoothDevice.bloodPressureFeatureStartReadingValue, name: "start reading")
        } else {
            log("Start reading requested but no device is connected", level: .error)
        }
    }

    func stopReading() {
        if self.isDeviceConnected() {
            writeCommand(QardioArmBluetoothDevice.bloodPressureFeatureStopReadingValue, name: "stop reading")
            bloodPressureReading.bloodPressureReadingProgress = .notStarted
        }
    }

    // MARK: - Central

    func scanForPeripherals() {
        guard isBluetoothEnabled, !centralManager.isScanning else { return }
        guard pendingPeripheral == nil, connectedPeripheral == nil else { return }
        let services: [CBUUID] = [Self.bloodPressureServiceUUID, Self.batteryServiceUUID]

        // A cuff that is already connected to iOS (e.g. paired from Settings > Bluetooth, or held
        // by another app) stops advertising, so scanning alone never finds it. Ask iOS first.
        let systemConnected = centralManager.retrieveConnectedPeripherals(withServices: services)
        log("Already connected to iOS: \(systemConnected.isEmpty ? "none" : systemConnected.map { $0.name ?? $0.identifier.uuidString }.joined(separator: ", "))")
        if let qardio = systemConnected.first(where: { ($0.name ?? "").localizedCaseInsensitiveContains("Qardio") }) {
            log("Using system-connected \(qardio.name ?? "QardioArm"); connecting")
            pendingPeripheral = qardio
            qardio.delegate = self
            centralManager.connect(qardio, options: nil)
            return
        }

        // The Qardio may advertise either service; devices are filtered further in didDiscover.
        log("Scanning for QardioArm...")
        centralManager.scanForPeripherals(withServices: services, options: nil)
    }

    func disconnectPeripheral() {
        if let peripheral = connectedPeripheral ?? pendingPeripheral {
            log("Disconnecting from \(peripheral.name ?? "Unknown")")
            centralManager.cancelPeripheralConnection(peripheral)
        } else {
            log("No connected peripheral to disconnect from.")
        }
    }

    /// Only accept devices that look like a QardioArm. Scanning for the Battery service alone
    /// also matches headphones, watches etc., and connecting to one of those blocked the cuff.
    private func isQardio(_ peripheral: CBPeripheral, advertisementData: [String: Any]) -> Bool {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advertisedName ?? peripheral.name ?? ""
        if name.localizedCaseInsensitiveContains("Qardio") {
            return true
        }
        let advertisedServices = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        return advertisedServices.contains(Self.bloodPressureServiceUUID)
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let services = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString }.joined(separator: ",") ?? "-"
        guard isQardio(peripheral, advertisementData: advertisementData) else {
            log("Ignoring \(advertisedName ?? peripheral.name ?? "unnamed") (services \(services))")
            return
        }
        guard pendingPeripheral == nil, connectedPeripheral == nil else { return }

        log("Found \(advertisedName ?? peripheral.name ?? "unnamed") RSSI \(RSSI) services \(services); connecting")
        central.stopScan()
        pendingPeripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral, options: nil)
    }

    func centralManager(_ central: CBCentralManager,
                        didConnect peripheral: CBPeripheral) {
        log("Connected to \(peripheral.name ?? "Unknown") (\(peripheral.identifier.uuidString))")
        pendingPeripheral = nil
        connectedPeripheral = peripheral
        peripheral.delegate = self
        peripheral.discoverServices([Self.bloodPressureServiceUUID, Self.batteryServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: (any Error)?) {
        log("Failed to connect to \(peripheral.name ?? "Unknown"): \(error.map(Self.describe) ?? "no error")", level: .error)
        resetConnectionState()
        scanForPeripherals()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: (any Error)?) {
        log("Disconnected from \(peripheral.name ?? "Unknown"): \(error.map(Self.describe) ?? "normal")")
        if bloodPressureReading.bloodPressureReadingProgress == .started {
            bloodPressureReading.bloodPressureReadingProgress = .failed
        }
        resetConnectionState()
        // Start looking again so the cuff reconnects the next time it is switched on.
        scanForPeripherals()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        log("Bluetooth state: \(central.state.rawValue), authorization: \(CBCentralManager.authorization.rawValue)")
        switch central.state {
        case .poweredOn:
            isBluetoothEnabled = true
            scanForPeripherals()
        case .poweredOff, .resetting, .unauthorized, .unsupported:
            isBluetoothEnabled = false
            resetConnectionState()
        default:
            break
        }
    }
}

extension BluetoothController {

    static func controllerWithSampleData(reading: BloodPressureReading, batteryLevel: UInt8) -> BluetoothController {
        let bluetoothController = BluetoothController()
        bluetoothController.simulateConnected = true
        bluetoothController.batteryLevel = batteryLevel
        bluetoothController.batteryLevelKnown = true
        bluetoothController.bloodPressureReading = reading

        return bluetoothController
    }
    static func controllerWithNoSampleData(batteryLevel: UInt8) -> BluetoothController {
        let bluetoothController = BluetoothController()
        bluetoothController.simulateConnected = true
        bluetoothController.batteryLevel = batteryLevel
        bluetoothController.batteryLevelKnown = true

        return bluetoothController
    }
}
