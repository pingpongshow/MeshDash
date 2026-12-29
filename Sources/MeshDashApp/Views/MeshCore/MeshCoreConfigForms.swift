import MeshtasticCore
import MeshtasticProtobufs
import SwiftUI

// The Configuration pages a MeshCore radio has: its name, its LoRa settings
// and its position. They save through the same session calls as the
// Meshtastic forms, and offer only what a MeshCore radio stores.

// MARK: - Identity

struct MeshCoreIdentityForm: View {
    @Environment(MeshSession.self) private var session
    @State private var name = ""
    /// The name the field was last filled from. Nil until the radio has sent one.
    @State private var baseline: String?
    @State private var isSaving = false

    private var radioName: String? { session.myNode?.user?.longName }
    private var isDirty: Bool { baseline != nil && name != baseline }

    private var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "The name cannot be empty." }
        if name.utf8.count > MeshCoreProtocol.maxNameBytes {
            return "The name can be at most \(MeshCoreProtocol.maxNameBytes) bytes."
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("Name") {
                    TextField("Name", text: $name)
                        .disabled(baseline == nil)
                    FieldNote(baseline == nil
                        ? "Waiting for the radio to send its name."
                        : "A MeshCore radio has one name, sent in its adverts. Up to \(MeshCoreProtocol.maxNameBytes) bytes — \(max(0, MeshCoreProtocol.maxNameBytes - name.utf8.count)) left. Other nodes see a new name after the next advert.")
                }

                Section("Node") {
                    if let node = session.myNode {
                        DetailRow("Node ID", node.hexID, monospaced: true)
                    }
                    if let device = session.meshCore?.deviceInfo {
                        if !device.model.isEmpty { DetailRow("Model", device.model) }
                        if !device.version.isEmpty { DetailRow("Firmware", device.version, monospaced: true) }
                    }
                    if let key = session.meshCore?.selfInfo?.publicKey {
                        DetailRow("Public Key", MeshCoreFormat.hex(key), monospaced: true)
                    }
                    FieldNote("Contacts, adverts, the Bluetooth pairing PIN, reboot and factory reset are on the MeshCore page.")
                }
            }
            .formStyle(.grouped)

            if isDirty {
                Divider()
                SaveBar(isDirty: isDirty, isBusy: isSaving, problem: problem) {
                    isSaving = true
                    let wanted = name.trimmingCharacters(in: .whitespaces)
                    Task {
                        // MeshCore keeps no short name and none of the other
                        // owner options; the radio takes the long name only.
                        await session.setOwner(longName: wanted, shortName: String(wanted.prefix(4)),
                                               isLicensed: false, isUnmessagable: nil)
                        isSaving = false
                    }
                } revert: { load() }
            }
        }
        .navigationTitle("Identity")
        .onAppear { if baseline == nil { load() } }
        .onChange(of: radioName) { _, new in
            // Take the radio's name when it first arrives, when there is no
            // edit to lose, or when it now matches the edit (a save went through).
            guard let new else { return }
            if !isDirty || new == name.trimmingCharacters(in: .whitespaces) { load() }
        }
    }

    private func load() {
        guard let radioName else { return }
        baseline = radioName
        name = radioName
    }
}

// MARK: - LoRa

struct MeshCoreLoRaForm: View {
    @Environment(MeshSession.self) private var session

    /// Bandwidths the settings field can carry exactly. It holds whole
    /// kilohertz, with 31 and 62 standing for 31.25 and 62.5.
    private static let bandwidthCodes: [(code: UInt32, label: String)] = [
        (31, "31.25 kHz"), (62, "62.5 kHz"), (125, "125 kHz"), (250, "250 kHz"), (500, "500 kHz"),
    ]

    private var maximumPower: Int32 {
        let reported = Int32(session.meshCore?.selfInfo?.maxTxPower ?? 0)
        return reported > 0 ? reported : 22
    }

    var body: some View {
        ConfigFormShell(title: "LoRa",
                        subtitle: "Frequency, bandwidth, and transmit power",
                        current: session.loraConfig,
                        validate: { Self.problem(in: $0) },
                        save: { await session.saveLoRaConfig($0) }) { config in
            Section("Radio") {
                LabeledContent("Frequency (MHz)") {
                    TextField("", value: config.overrideFrequency,
                              format: .number.precision(.fractionLength(0...3)).grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                        .multilineTextAlignment(.trailing)
                }
                Picker("Bandwidth", selection: config.bandwidth) {
                    ForEach(Self.bandwidthCodes, id: \.code) { Text($0.label).tag($0.code) }
                    // Keep a bandwidth set elsewhere visible rather than snapping it.
                    if !Self.bandwidthCodes.contains(where: { $0.code == config.wrappedValue.bandwidth }) {
                        Text(unlistedBandwidthLabel(config.wrappedValue.bandwidth)).tag(config.wrappedValue.bandwidth)
                    }
                }
                Stepper("Spreading factor: SF\(config.wrappedValue.spreadFactor)",
                        value: config.spreadFactor, in: 5...12)
                Stepper("Coding rate: 4/\(config.wrappedValue.codingRate)",
                        value: config.codingRate, in: 5...8)
                FieldNote("Every node you want to reach must use the same frequency, bandwidth, spreading factor and coding rate. Use only frequencies and powers that are legal where you are; a MeshCore radio has no region setting to check them for you.")
                FieldNote("The narrow bandwidths (7.8, 10.4, 15.6, 20.8 and 41.7 kHz) cannot be chosen here. A radio already set to one keeps it until you pick another.")
            }

            Section("Transmit power") {
                Stepper("Transmit power: \(config.wrappedValue.txPower) dBm",
                        value: config.txPower, in: -9...max(maximumPower, config.wrappedValue.txPower))
                FieldNote("This radio's maximum is \(maximumPower) dBm.")
            }

            Section {
                FieldNote("The radio may need a restart before it uses new settings. Reboot it from the MeshCore page.")
            }
        }
    }

    /// The radio's exact bandwidth when the value is the one it reported,
    /// which the settings field can only hold rounded.
    private func unlistedBandwidthLabel(_ code: UInt32) -> String {
        if let exact = session.meshCore?.selfInfo?.bandwidthHz,
           UInt32((Double(exact) / 1000).rounded()) == code {
            return MeshCoreFormat.bandwidth(hz: exact)
        }
        return "\(code) kHz"
    }

    private static func problem(in config: Config.LoRaConfig) -> String? {
        if !config.overrideFrequency.isFinite || config.overrideFrequency <= 0 {
            return "Enter the frequency in MHz, for example 869.525."
        }
        if config.bandwidth == 0 { return "Choose a bandwidth." }
        return nil
    }
}

// MARK: - Position

struct MeshCorePositionForm: View {
    @Environment(MeshSession.self) private var session
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var isSaving = false
    /// The radio's own record, which is where its position is read from.
    @State private var selfInfo: MeshCoreSelfInfo?

    private var current: (latitude: Double, longitude: Double)? {
        guard let selfInfo, selfInfo.hasPosition else { return nil }
        return (selfInfo.latitude, selfInfo.longitude)
    }

    var body: some View {
        Form {
            Section("Fixed position") {
                if let current {
                    DetailRow("Current position", Format.coordinate(current.latitude, current.longitude), monospaced: true)
                } else {
                    DetailRow("Current position", "Not set")
                }
                LabeledContent("Latitude") {
                    TextField("", text: $latitude).textFieldStyle(.roundedBorder).frame(width: 140)
                }
                LabeledContent("Longitude") {
                    TextField("", text: $longitude).textFieldStyle(.roundedBorder).frame(width: 140)
                }
                let coordinate = Format.parseCoordinate(latitude: latitude, longitude: longitude)
                HStack {
                    Button("Set Position on Radio") {
                        guard let coordinate else { return }
                        isSaving = true
                        Task {
                            await session.setFixedPosition(latitude: coordinate.latitude,
                                                           longitude: coordinate.longitude, altitude: nil)
                            isSaving = false
                        }
                    }
                    .disabled(coordinate == nil || isSaving)
                    Button("Clear") {
                        isSaving = true
                        Task {
                            await session.clearFixedPosition()
                            latitude = ""
                            longitude = ""
                            isSaving = false
                        }
                    }
                    .disabled(current == nil || isSaving)
                }
                if coordinate == nil, !(latitude.isEmpty && longitude.isEmpty) {
                    FieldNote(Format.coordinateRule, isWarning: true)
                }
                FieldNote("A MeshCore radio is given its position by hand, in decimal degrees. The position is shared in its adverts, so everyone who hears them can see where the radio is. Clear it to stop sharing.")
            }
        }
        .formStyle(.grouped)
        .disabled(!session.isConnected)
        .navigationTitle("Position")
        .navigationSubtitle("Shared in adverts")
        .task(id: session.meshCore.map(ObjectIdentifier.init)) {
            guard let radio = session.meshCore else {
                selfInfo = nil
                return
            }
            // Listen first, so a change made while reading is not missed.
            let changes = radio.snapshotChanges()
            selfInfo = radio.selfInfo
            if let current, latitude.isEmpty, longitude.isEmpty {
                latitude = String(current.latitude)
                longitude = String(current.longitude)
            }
            for await _ in changes { selfInfo = radio.selfInfo }
        }
    }
}
