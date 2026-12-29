import CoreBluetooth
import MeshtasticCore
import SwiftUI

/// Which protocol the radio at the other end of a cable or network address
/// speaks. Nothing on those links says, so the user does.
enum RadioFamily: String, CaseIterable, Identifiable {
    case meshtastic, meshCore

    var id: String { rawValue }

    var title: String {
        switch self {
        case .meshtastic: "Meshtastic"
        case .meshCore: "MeshCore"
        }
    }
}

/// Device picker covering all three transports, with Bluetooth and the local
/// network scanning live and USB serial rescanned on demand.
struct ConnectSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(MeshSession.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var kind: TransportKind = .bluetooth
    @State private var manualHost = ""
    @State private var manualPort = String(TCPTransport.defaultPort)
    /// The port for a MeshCore address. Empty means the usual one.
    @State private var meshCorePort = ""
    /// Remembered, since most people only ever connect one kind of radio.
    @AppStorage("connectRadioFamily") private var radioFamily: RadioFamily = .meshtastic
    @State private var serialPorts: [DiscoveredDevice] = []
    @State private var knownDevices: [DiscoveredDevice] = []

    var body: some View {
        VStack(spacing: 0) {
            header

            Picker("Connection", selection: $kind) {
                ForEach(TransportKind.allCases, id: \.self) { kind in
                    Label(kind.displayName, systemImage: kind.symbolName).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    transportSection
                    if !knownDevices.isEmpty { recentSection }
                }
                .padding(20)
            }

            Divider()
            HStack {
                statusText
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .task {
            knownDevices = await session.knownDevices()
            serialPorts = SerialPortScanner.discoveredDevices()
        }
        .onChange(of: kind) { _, newValue in
            if newValue == .serial { serialPorts = SerialPortScanner.discoveredDevices() }
        }
    }

    private var header: some View {
        VStack(spacing: 4) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 28))
                .foregroundStyle(.tint)
            Text("Connect to a Radio").font(.title2.weight(.semibold))
            Text("MeshDash talks to Meshtastic and MeshCore radios over Bluetooth, your local network, or USB.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 22)
        .padding(.horizontal, 30)
        .padding(.bottom, 16)
    }

    @ViewBuilder
    private var transportSection: some View {
        switch kind {
        case .bluetooth: bluetoothSection
        case .tcp: networkSection
        case .serial: serialSection
        case .meshpoint:
            MeshpointConnectSection(knownDevices: knownDevices,
                                    reloadKnownDevices: { knownDevices = await session.knownDevices() }) { device in
                Task { await model.connect(to: device) }
                dismiss()
            }
        }
    }

    // MARK: - Bluetooth

    @ViewBuilder
    private var bluetoothSection: some View {
        if let reason = model.bluetoothScanner.unavailableReason {
            EmptyStateView(title: "Bluetooth Unavailable", message: reason, symbol: "wave.3.right.circle")
                .frame(maxWidth: .infinity, minHeight: 180)
        } else if model.bluetoothScanner.devices.isEmpty {
            scanningPlaceholder("Looking for radios",
                                "Make sure the radio is powered on and within range. A radio already paired to another app may not advertise.")
        } else {
            let devices = model.bluetoothScanner.devices
            deviceList(devices)
            // Each note is shown only when a radio it is about is listed.
            if devices.contains(where: { !$0.address.isMeshCore }) {
                Text("The first connection asks the radio for a pairing code shown on its screen. Devices with no screen use the fixed code 123456.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if devices.contains(where: \.address.isMeshCore) {
                Text("MeshCore: macOS will ask for the radio's pairing PIN the first time.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Network

    @ViewBuilder
    private var networkSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            radioFamilyPicker

            // Only Meshtastic radios announce themselves on the network.
            if radioFamily == .meshtastic {
                if model.networkScanner.devices.isEmpty {
                    scanningPlaceholder("Searching your network",
                                        "Radios with WiFi or Ethernet enabled announce themselves over Bonjour. If yours does not appear, enter its address below.")
                } else {
                    deviceList(model.networkScanner.devices)
                }
            }

            GroupBox("Connect by address") {
                HStack {
                    TextField("Hostname or IP", text: $manualHost)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(connectManually)
                    if radioFamily == .meshCore {
                        TextField("Port", text: $meshCorePort,
                                  prompt: Text(String(DeviceAddress.meshCoreDefaultTCPPort)))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                    } else {
                        TextField("Port", text: $manualPort)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                    }
                    Button("Connect", action: connectManually)
                        .disabled(manualHost.trimmingCharacters(in: .whitespaces).isEmpty || typedPort == nil)
                }
                .padding(6)
                if typedPort == nil {
                    Label(radioFamily == .meshCore
                            ? "The port must be a number from 1 to 65535. Leave it empty for \(String(DeviceAddress.meshCoreDefaultTCPPort)), which MeshCore Wi-Fi companion firmware usually uses."
                            : "The port must be a number from 1 to 65535. Meshtastic radios use \(String(TCPTransport.defaultPort)).",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 4)
                }
            }

            if radioFamily == .meshtastic, let error = model.networkScanner.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// The port to connect to, or nil when what is typed is not a port. A
    /// MeshCore port left empty is the usual one.
    private var typedPort: UInt16? {
        switch radioFamily {
        case .meshtastic:
            return Format.parsePort(manualPort)
        case .meshCore:
            if meshCorePort.trimmingCharacters(in: .whitespaces).isEmpty { return DeviceAddress.meshCoreDefaultTCPPort }
            return Format.parsePort(meshCorePort)
        }
    }

    private func connectManually() {
        let host = manualHost.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty, let port = typedPort else { return }
        let device: DiscoveredDevice
        switch radioFamily {
        case .meshtastic:
            device = model.networkScanner.addManualHost(host, port: port)
        case .meshCore:
            device = DiscoveredDevice(address: .meshCoreTCP(host: host, port: port),
                                      name: host,
                                      detail: "Manually added · port \(port)")
        }
        Task { await model.connect(to: device) }
        dismiss()
    }

    // MARK: - Serial

    @ViewBuilder
    private var serialSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            radioFamilyPicker

            if serialPorts.isEmpty {
                VStack(spacing: 12) {
                    EmptyStateView(title: "No Serial Devices",
                                   message: "Plug the radio in with a data-capable USB cable. Charge-only cables will not work.",
                                   symbol: "cable.connector.slash")
                    Button("Scan Again") { serialPorts = SerialPortScanner.discoveredDevices() }
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                deviceList(serialPortChoices)
                Button("Scan Again") { serialPorts = SerialPortScanner.discoveredDevices() }
                    .controlSize(.small)
            }
        }
    }

    /// The scanned ports, addressed for the chosen kind of radio. A port
    /// looks the same whichever firmware is behind it.
    private var serialPortChoices: [DiscoveredDevice] {
        guard radioFamily == .meshCore else { return serialPorts }
        return serialPorts.map { port in
            guard case .serial(let path) = port.address else { return port }
            return DiscoveredDevice(address: .meshCoreSerial(path: path), name: port.name, detail: port.detail)
        }
    }

    // MARK: - Radio type

    private var radioFamilyPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Radio type", selection: $radioFamily) {
                ForEach(RadioFamily.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            if radioFamily == .meshCore {
                Text("A MeshCore radio must be running companion firmware (USB, Bluetooth or Wi-Fi companion). Repeaters and room servers are reached through a companion, not directly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Shared pieces

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recently Connected").font(.headline)
            ForEach(knownDevices.filter { $0.address.kind != .meshpoint }) { device in
                DeviceRow(device: device) {
                    Task { await model.connect(to: device) }
                    dismiss()
                } forget: {
                    Task {
                        await session.forgetDevice(device.address)
                        knownDevices = await session.knownDevices()
                    }
                }
            }
        }
    }

    private func deviceList(_ devices: [DiscoveredDevice]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Available").font(.headline)
            ForEach(devices) { device in
                DeviceRow(device: device) {
                    Task { await model.connect(to: device) }
                    dismiss()
                }
            }
        }
    }

    private func scanningPlaceholder(_ title: String, _ message: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
            Text(title).font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, minHeight: 180)
    }

    @ViewBuilder
    private var statusText: some View {
        switch session.connectionState {
        case .connecting(let detail):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        case .failed(let reason):
            Label(reason, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .lineLimit(2)
        default:
            EmptyView()
        }
    }
}

private struct DeviceRow: View {
    let device: DiscoveredDevice
    let connect: () -> Void
    var forget: (() -> Void)?

    var body: some View {
        Button(action: connect) {
            HStack(spacing: 12) {
                Image(systemName: device.address.kind.symbolName)
                    .font(.title3)
                    .frame(width: 26)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name).font(.body.weight(.medium))
                    Text(device.detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let type = device.address.radioTypeName {
                    Text(type)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                        .foregroundStyle(.secondary)
                }
                if let rssi = device.rssi {
                    HStack(spacing: 5) {
                        SignalBars(quality: device.address.kind == .bluetooth
                                       ? SignalQuality(bluetoothRSSI: rssi)
                                       : SignalQuality(snr: 0, rssi: rssi),
                                   compact: true)
                        Text("\(rssi)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            if let forget {
                Button("Forget This Device", systemImage: "trash", role: .destructive, action: forget)
            }
        }
    }
}
