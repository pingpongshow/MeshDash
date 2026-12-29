import CoreBluetooth
import Foundation
import Synchronization

/// GATT identifiers of the MeshCore companion service, which follows the
/// Nordic UART layout: the app writes to RX and the radio notifies on TX.
public enum MeshCoreBLE {
    public nonisolated(unsafe) static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    /// The app writes frames here, with response.
    public nonisolated(unsafe) static let writeUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    /// The radio notifies frames here.
    public nonisolated(unsafe) static let notifyUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    /// What an unnamed radio is listed as.
    public static let defaultName = "MeshCore Radio"
    static let pairingHint = "The radio needs pairing with its PIN. macOS shows the prompt: enter the PIN from the radio's screen (or the one set in its firmware), then connect again."
}

/// Bluetooth Low Energy link to a MeshCore companion radio.
///
/// There is no framing here: each write carries exactly one frame and each
/// notification is exactly one frame.
public final class MeshCoreBLELink: NSObject, MeshCoreLink, @unchecked Sendable {
    private let peripheralID: UUID

    private struct State {
        var continuation: AsyncStream<MeshCoreLinkEvent>.Continuation?
        var isClosing = false
        var pendingWrites: [Data] = []
        var isWriting = false
        var didAnnounceReady = false
    }
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "MeshDash.MeshCoreBLE")

    // Everything below is touched only on `queue`.
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var scanDeadline: DispatchWorkItem?
    private var linkDeadline: DispatchWorkItem?

    /// CoreBluetooth never gives up on a connection request by itself, so a
    /// radio that is off or out of range needs a limit of ours.
    private let linkTimeout: TimeInterval = 20

    public init(peripheralID: UUID) {
        self.peripheralID = peripheralID
        super.init()
    }

    public func frames() -> AsyncStream<MeshCoreLinkEvent> {
        AsyncStream { continuation in
            state.withLock { $0.continuation = continuation }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.disconnect() }
            }
        }
    }

    public func connect() async throws {
        state.withLock {
            $0.isClosing = false
            $0.didAnnounceReady = false
            $0.pendingWrites.removeAll()
            $0.isWriting = false
        }
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            queue.async {
                self.connectContinuation = resume
                self.central = CBCentralManager(delegate: self, queue: self.queue,
                                                options: [CBCentralManagerOptionShowPowerAlertKey: true])
            }
        }
    }

    public func send(_ frame: Data) async throws {
        guard !state.withLock({ $0.isClosing }) else {
            throw TransportError.writeFailed("Bluetooth connection is closed.")
        }
        state.withLock { $0.pendingWrites.append(frame) }
        queue.async { self.pumpWrites() }
    }

    public func disconnect() async {
        let stream = closeStream()
        queue.async {
            self.scanDeadline?.cancel()
            self.linkDeadline?.cancel()
            self.central?.stopScan()
            if let peripheral = self.peripheral {
                self.central?.cancelPeripheralConnection(peripheral)
            }
            self.peripheral = nil
            self.central = nil
            // A connect still waiting would otherwise never return, because
            // the manager that would have answered it is gone.
            if let resume = self.connectContinuation {
                self.connectContinuation = nil
                resume.resume(throwing: TransportError.cancelled)
            }
        }
        stream?.yield(.closed(nil))
        stream?.finish()
    }

    // MARK: - Internals

    private func emit(_ event: MeshCoreLinkEvent) {
        state.withLock { $0.continuation }?.yield(event)
    }

    /// Marks the link closed and hands back the stream to finish, once.
    private func closeStream() -> AsyncStream<MeshCoreLinkEvent>.Continuation? {
        state.withLock {
            guard !$0.isClosing else { return nil }
            $0.isClosing = true
            let stream = $0.continuation
            $0.continuation = nil
            return stream
        }
    }

    /// Fails the connect in progress, or ends an established session.
    private func fail(_ error: TransportError) {
        linkDeadline?.cancel()
        linkDeadline = nil
        if let resume = connectContinuation {
            connectContinuation = nil
            resume.resume(throwing: error)
        } else {
            let stream = closeStream()
            stream?.yield(.closed(error))
            stream?.finish()
        }
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    /// True for the errors a radio gives when it wants pairing first.
    private static func isPairingError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == CBATTErrorDomain {
            return [CBATTError.insufficientAuthentication.rawValue,
                    CBATTError.insufficientEncryption.rawValue,
                    CBATTError.insufficientAuthorization.rawValue,
                    CBATTError.insufficientEncryptionKeySize.rawValue].contains(nsError.code)
        }
        if nsError.domain == CBErrorDomain {
            return [CBError.peerRemovedPairingInformation.rawValue,
                    CBError.encryptionTimedOut.rawValue].contains(nsError.code)
        }
        return false
    }

    private func locatePeripheral() {
        guard let central else { return }
        if let known = central.retrievePeripherals(withIdentifiers: [peripheralID]).first {
            attach(known)
            central.connect(known, options: nil)
            return
        }
        if let connected = central.retrieveConnectedPeripherals(withServices: [MeshCoreBLE.serviceUUID])
            .first(where: { $0.identifier == peripheralID }) {
            attach(connected)
            central.connect(connected, options: nil)
            return
        }
        // Not in the system cache, so look for it for a limited time.
        emit(.status("Looking for the radio…"))
        central.scanForPeripherals(withServices: [MeshCoreBLE.serviceUUID], options: nil)
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.peripheral == nil else { return }
            self.central?.stopScan()
            self.fail(.timedOut)
        }
        scanDeadline = deadline
        queue.asyncAfter(deadline: .now() + 15, execute: deadline)
    }

    private func attach(_ peripheral: CBPeripheral) {
        self.peripheral = peripheral
        peripheral.delegate = self
        // Every caller asks for the connection right after this.
        linkDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.connectContinuation != nil else { return }
            self.fail(.openFailed("The radio did not answer over Bluetooth. Check that it is switched on and in range."))
        }
        linkDeadline = deadline
        queue.asyncAfter(deadline: .now() + linkTimeout, execute: deadline)
    }

    /// Sends the next queued frame, one write at a time.
    private func pumpWrites() {
        guard let peripheral, let writeCharacteristic else { return }
        let next: Data? = state.withLock {
            guard !$0.isWriting, !$0.pendingWrites.isEmpty else { return nil }
            $0.isWriting = true
            return $0.pendingWrites.removeFirst()
        }
        guard let next else { return }
        peripheral.writeValue(next, for: writeCharacteristic, type: .withResponse)
    }
}

// MARK: - CBCentralManagerDelegate

extension MeshCoreBLELink: CBCentralManagerDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            locatePeripheral()
        case .poweredOff:
            fail(.bluetoothUnavailable("Bluetooth is turned off."))
        case .unauthorized:
            fail(.bluetoothUnavailable("MeshDash is not allowed to use Bluetooth. Grant access in System Settings › Privacy & Security › Bluetooth."))
        case .unsupported:
            fail(.bluetoothUnavailable("This Mac does not support Bluetooth Low Energy."))
        case .resetting, .unknown:
            break
        @unknown default:
            break
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                               advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard peripheral.identifier == peripheralID, self.peripheral == nil else { return }
        scanDeadline?.cancel()
        central.stopScan()
        attach(peripheral)
        central.connect(peripheral, options: nil)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // The link is up. What follows may wait on the person typing the
        // pairing PIN, so it is not timed.
        linkDeadline?.cancel()
        linkDeadline = nil
        emit(.status("Discovering services…"))
        peripheral.discoverServices([MeshCoreBLE.serviceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if let error, Self.isPairingError(error) {
            fail(.openFailed(MeshCoreBLE.pairingHint))
        } else {
            fail(.openFailed(error?.localizedDescription ?? "Could not connect to the radio."))
        }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if connectContinuation != nil {
            if let error, Self.isPairingError(error) {
                fail(.openFailed(MeshCoreBLE.pairingHint))
            } else {
                fail(error.map { .openFailed($0.localizedDescription) }
                     ?? .openFailed("The radio disconnected during setup. If it asked for a PIN, pair it and connect again."))
            }
            return
        }
        let stream = closeStream()
        stream?.yield(.closed(error.map { .readFailed($0.localizedDescription) }))
        stream?.finish()
    }
}

// MARK: - CBPeripheralDelegate

extension MeshCoreBLELink: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            fail(.openFailed(error.localizedDescription))
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == MeshCoreBLE.serviceUUID }) else {
            fail(.meshCoreServiceNotFound)
            return
        }
        peripheral.discoverCharacteristics([MeshCoreBLE.writeUUID, MeshCoreBLE.notifyUUID], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            fail(.openFailed(error.localizedDescription))
            return
        }
        for characteristic in service.characteristics ?? [] {
            switch characteristic.uuid {
            case MeshCoreBLE.writeUUID: writeCharacteristic = characteristic
            case MeshCoreBLE.notifyUUID: notifyCharacteristic = characteristic
            default: break
            }
        }
        guard writeCharacteristic != nil, let notifyCharacteristic else {
            fail(.meshCoreServiceNotFound)
            return
        }
        emit(.status("Subscribing to radio updates…"))
        // The link is reported ready from didUpdateNotificationStateFor, once
        // the subscription is live. Reporting it here would let the first
        // request go out before the radio could notify us of the reply.
        peripheral.setNotifyValue(true, for: notifyCharacteristic)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
                           error: Error?) {
        guard characteristic.uuid == MeshCoreBLE.notifyUUID else { return }
        if let error {
            fail(Self.isPairingError(error)
                 ? .openFailed(MeshCoreBLE.pairingHint)
                 : .openFailed("Could not subscribe to the radio: \(error.localizedDescription)"))
            return
        }
        let shouldAnnounce = state.withLock { state -> Bool in
            guard !state.didAnnounceReady else { return false }
            state.didAnnounceReady = true
            return true
        }
        guard shouldAnnounce else { return }
        if let resume = connectContinuation {
            connectContinuation = nil
            resume.resume()
        }
        // Frames queued while the link was coming up can go now.
        pumpWrites()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == MeshCoreBLE.notifyUUID else { return }
        if let error {
            if Self.isPairingError(error) { fail(.readFailed(MeshCoreBLE.pairingHint)) }
            return
        }
        // One notification is one frame.
        if let frame = characteristic.value, !frame.isEmpty {
            emit(.frame(frame))
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == MeshCoreBLE.writeUUID else { return }
        state.withLock { $0.isWriting = false }
        if let error {
            if Self.isPairingError(error) {
                fail(.writeFailed(MeshCoreBLE.pairingHint))
                return
            }
            emit(.status("Write failed: \(error.localizedDescription)"))
        }
        pumpWrites()
    }
}
