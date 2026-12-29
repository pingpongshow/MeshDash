import CoreBluetooth
import Foundation
import Observation

/// Live scan for advertising Meshtastic and MeshCore radios, driving the
/// connect sheet. The two are told apart by the service each advertises.
@MainActor
@Observable
public final class BluetoothScanner: NSObject {
    public private(set) var devices: [DiscoveredDevice] = []
    public private(set) var state: CBManagerState = .unknown
    public private(set) var isScanning = false

    /// True once the user has granted Bluetooth access and a radio is powered on.
    public var isAvailable: Bool { state == .poweredOn }

    public var unavailableReason: String? {
        switch state {
        case .poweredOn: nil
        case .poweredOff: "Bluetooth is turned off."
        case .unauthorized: "MeshDash is not allowed to use Bluetooth. Grant access in System Settings › Privacy & Security › Bluetooth."
        case .unsupported: "This Mac does not support Bluetooth Low Energy."
        case .resetting: "The Bluetooth system is restarting…"
        case .unknown: "Starting Bluetooth…"
        @unknown default: "Bluetooth is unavailable."
        }
    }

    private var central: CBCentralManager?
    private var lastSeen: [UUID: Date] = [:]
    /// Devices seen offering the MeshCore service. An advertisement does not
    /// always list its services, so once known a device stays MeshCore.
    private var meshCoreIDs: Set<UUID> = []
    private var pruneTask: Task<Void, Never>?

    public override init() {
        super.init()
    }

    public func start() {
        if central == nil {
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
        beginScanIfPossible()
        pruneTask?.cancel()
        pruneTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                self?.pruneStale()
            }
        }
    }

    public func stop() {
        pruneTask?.cancel()
        pruneTask = nil
        central?.stopScan()
        isScanning = false
    }

    private func beginScanIfPossible() {
        guard let central, central.state == .poweredOn else { return }
        // Radios already bonded to this Mac may not be advertising; surface them anyway.
        recordConnectedPeripherals(of: central)
        central.scanForPeripherals(withServices: [MeshtasticBLE.serviceUUID, MeshCoreBLE.serviceUUID],
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        isScanning = true
    }

    /// Lists radios the system holds a connection to, of either kind.
    private func recordConnectedPeripherals(of central: CBCentralManager) {
        for peripheral in central.retrieveConnectedPeripherals(withServices: [MeshtasticBLE.serviceUUID]) {
            record(id: peripheral.identifier, name: peripheral.name, rssi: nil, isMeshCore: false)
        }
        for peripheral in central.retrieveConnectedPeripherals(withServices: [MeshCoreBLE.serviceUUID]) {
            record(id: peripheral.identifier, name: peripheral.name, rssi: nil, isMeshCore: true)
        }
    }

    private func record(id: UUID, name: String?, rssi: Int?, isMeshCore: Bool) {
        lastSeen[id] = Date()
        if isMeshCore, meshCoreIDs.insert(id).inserted {
            // It may have been listed as a Meshtastic radio a moment ago.
            devices.removeAll { $0.address == .bluetooth(uuid: id) }
        }
        let isMeshCore = meshCoreIDs.contains(id)
        let device = DiscoveredDevice(address: isMeshCore ? .meshCoreBluetooth(uuid: id) : .bluetooth(uuid: id),
                                      name: name ?? (isMeshCore ? MeshCoreBLE.defaultName : "Meshtastic Radio"),
                                      detail: id.uuidString.prefix(8).lowercased() + "…",
                                      rssi: rssi)
        if let index = devices.firstIndex(where: { $0.address == device.address }) {
            // Keep the last known RSSI when a refresh arrives without one.
            if name != nil { devices[index].name = device.name }
            if let rssi { devices[index].rssi = rssi }
        } else {
            devices.append(device)
            devices.sort { ($0.rssi ?? -999) > ($1.rssi ?? -999) }
        }
    }

    private func pruneStale() {
        // A radio bonded to this Mac may not be advertising, so it is never
        // "seen" again by the scan. Keep it listed for as long as the system
        // says it is connected.
        if let central, central.state == .poweredOn {
            recordConnectedPeripherals(of: central)
        }
        let cutoff = Date().addingTimeInterval(-12)
        let expired = lastSeen.filter { $0.value < cutoff }.map(\.key)
        guard !expired.isEmpty else { return }
        for id in expired { lastSeen[id] = nil; meshCoreIDs.remove(id) }
        devices.removeAll { device in
            switch device.address {
            case .bluetooth(let uuid), .meshCoreBluetooth(let uuid): return expired.contains(uuid)
            default: return false
            }
        }
    }
}

extension BluetoothScanner: CBCentralManagerDelegate {
    nonisolated public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let managerState = central.state
        MainActor.assumeIsolated {
            self.state = managerState
            if managerState == .poweredOn {
                self.beginScanIfPossible()
            } else {
                self.isScanning = false
                self.devices.removeAll()
                self.lastSeen.removeAll()
                self.meshCoreIDs.removeAll()
            }
        }
    }

    nonisolated public func centralManager(_ central: CBCentralManager,
                                           didDiscover peripheral: CBPeripheral,
                                           advertisementData: [String: Any],
                                           rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        let id = peripheral.identifier
        // Prefer the advertised local name: a freshly flashed radio often has no
        // cached GAP name until after the first connection.
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        // The scan asks for two services; the advertisement says which one
        // this device offers. Either list may carry it.
        let advertised = ((advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? [])
            + ((advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID]) ?? [])
        let isMeshCore = advertised.contains(MeshCoreBLE.serviceUUID)
            && !advertised.contains(MeshtasticBLE.serviceUUID)
        MainActor.assumeIsolated {
            self.record(id: id, name: name, rssi: rssi == 127 ? nil : rssi, isMeshCore: isMeshCore)
        }
    }
}
