import MeshtasticCore
import SwiftUI

/// MeshCore-only screen: what a MeshCore radio has that a Meshtastic radio
/// does not — contacts and their routes, adverts, logging in to repeaters and
/// room servers — and the radio's own status and upkeep.
struct MeshCoreView: View {
    @Environment(AppModel.self) private var model
    @Environment(MeshSession.self) private var session

    @State private var viewModel = MeshCoreViewModel()
    @State private var contactSearch = ""
    @State private var linkText = ""
    @State private var pinText = ""
    @State private var isConfirmingFactoryReset = false

    /// Changes whenever there is a different transport to follow, or the
    /// same one becomes ready.
    private struct FollowKey: Hashable {
        var transport: ObjectIdentifier?
        var generation: Int
        var isConnected: Bool
    }

    private var followKey: FollowKey {
        FollowKey(transport: session.meshCore.map(ObjectIdentifier.init),
                  generation: session.radioGeneration,
                  isConnected: session.isConnected)
    }

    var body: some View {
        Group {
            if session.isMeshCoreBackend, session.isConnected {
                content
            } else {
                EmptyStateView(title: "No MeshCore Radio",
                               message: "This page shows a MeshCore radio once it is connected.",
                               symbol: SidebarSection.meshCore.symbolName)
            }
        }
        .navigationTitle("MeshCore")
        .navigationSubtitle(viewModel.selfInfo?.name ?? session.connectedDevice?.name ?? "")
        .task(id: followKey) {
            // The counters are read once the radio is ready; after that the
            // Refresh button reads them again.
            await viewModel.follow(session.meshCore, session: session,
                                   readStats: session.isMeshCoreBackend && session.isConnected)
        }
        .sheet(item: $viewModel.sheet) { sheet in
            switch sheet {
            case .login(let contact):
                MeshCoreLoginSheet(contact: contact, viewModel: viewModel)
            case .command(let contact):
                MeshCoreCommandSheet(contact: contact, viewModel: viewModel)
            case .status(let name, let status):
                MeshCoreStatusSheet(name: name, status: status)
            case .telemetry(let name, let readings):
                MeshCoreTelemetrySheet(name: name, readings: readings)
            }
        }
        .alert("Erase everything on \(viewModel.selfInfo?.name ?? "the radio")?",
               isPresented: $isConfirmingFactoryReset) {
            Button("Cancel", role: .cancel) {}
            Button("Erase Radio", role: .destructive) {
                Task { await viewModel.factoryReset() }
            }
        } message: {
            Text("A factory reset erases the radio's contacts, its channels and its identity key. It comes back as a new node that nobody on the mesh knows. This cannot be undone.")
        }
    }

    private var content: some View {
        VStack(spacing: 0) {
            if let action = viewModel.runningAction {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(action).font(.callout).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.bar)
                Divider()
            }

            Form {
                radioSection
                statusSection
                advertSection
                contactsSection
                discoveredSection
                linkSection
                contactHandlingSection
                deviceSection
            }
            .formStyle(.grouped)
        }
    }

    // MARK: - This radio

    private var radioSection: some View {
        Section("This radio") {
            if let me = viewModel.selfInfo {
                DetailRow("Name", me.name)
            }
            if let device = viewModel.deviceInfo {
                if !device.model.isEmpty { DetailRow("Model", device.model) }
                DetailRow("Firmware", device.version.isEmpty ? "Version code \(device.firmwareCode)" : device.version,
                          monospaced: true)
                if !device.buildDate.isEmpty { DetailRow("Built", device.buildDate) }
            }
            if let me = viewModel.selfInfo {
                LabeledContent("Public key") {
                    HStack(spacing: 8) {
                        Text(MeshCoreFormat.shortKey(me.publicKey))
                            .font(.system(.body, design: .monospaced))
                            .help(MeshCoreFormat.hex(me.publicKey))
                        Button("Copy") { MeshCoreFormat.copy(MeshCoreFormat.hex(me.publicKey)) }
                            .controlSize(.small)
                    }
                }
                DetailRow("Frequency", MeshCoreFormat.frequency(kHz: me.frequencyKHz))
                DetailRow("Bandwidth", MeshCoreFormat.bandwidth(hz: me.bandwidthHz))
                DetailRow("Spreading factor", "SF\(me.spreadingFactor)")
                DetailRow("Coding rate", "4/\(me.codingRate)")
                DetailRow("Transmit power", "\(me.txPower) dBm (this radio's maximum is \(me.maxTxPower) dBm)")
                FieldNote("The name, the radio settings and the position are changed in Configuration.")
            } else {
                FieldNote("Waiting for the radio to describe itself.")
            }
        }
    }

    private var statusSection: some View {
        Section("Battery and statistics") {
            if let battery = viewModel.battery {
                DetailRow("Battery", MeshCoreFormat.voltage(millivolts: battery.millivolts))
                if let used = battery.usedKB, let total = battery.totalKB {
                    DetailRow("Storage used",
                              "\(Format.bytes(Double(used) * 1024)) of \(Format.bytes(Double(total) * 1024))")
                }
            }
            if let core = viewModel.stats?.core {
                DetailRow("Uptime", Format.duration(Double(core.uptimeSeconds)))
                DetailRow("Packets waiting to be sent", "\(core.queueLength)")
            }
            if let radio = viewModel.stats?.radio {
                DetailRow("Noise floor", "\(radio.noiseFloor) dBm")
                DetailRow("Last signal strength", Format.rssi(Int(radio.lastRSSI)))
                DetailRow("Last signal-to-noise ratio", Format.snr(radio.lastSNR))
                DetailRow("Air time transmitting", Format.duration(Double(radio.txAirSeconds)))
                DetailRow("Air time receiving", Format.duration(Double(radio.rxAirSeconds)))
            }
            if let packets = viewModel.stats?.packets {
                DetailRow("Packets sent",
                          "\(packets.sent) (\(packets.sentFlood) flood, \(packets.sentDirect) direct)")
                DetailRow("Packets received",
                          "\(packets.received) (\(packets.receivedFlood) flood, \(packets.receivedDirect) direct)")
                if let errors = packets.receiveErrors {
                    DetailRow("Receive errors", "\(errors)")
                }
            }
            if let problem = viewModel.statsError {
                FieldNote(problem, isWarning: true)
            } else if viewModel.battery == nil, viewModel.stats == nil, !viewModel.isLoadingStats {
                FieldNote("Nothing read yet.")
            }
            HStack(spacing: 8) {
                Button("Refresh") { Task { await viewModel.refreshStats() } }
                    .disabled(viewModel.isLoadingStats)
                if viewModel.isLoadingStats {
                    ProgressView().controlSize(.small)
                    Text("Reading…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Adverts

    private var advertSection: some View {
        Section("Advertise") {
            HStack {
                Button("Send Advert (Nearby)") { Task { await viewModel.sendAdvert(flood: false) } }
                Button("Send Advert (Whole Mesh)") { Task { await viewModel.sendAdvert(flood: true) } }
            }
            .disabled(viewModel.isBusy)
            FieldNote("An advert announces this radio's name, key and position. It is how other MeshCore nodes learn about this one and can add it as a contact.")
        }
    }

    // MARK: - Contacts

    private var shownContacts: [MeshCoreContact] {
        let search = contactSearch.trimmingCharacters(in: .whitespaces)
        guard !search.isEmpty else { return viewModel.contacts }
        return viewModel.contacts.filter {
            $0.name.localizedCaseInsensitiveContains(search) || $0.typeName.localizedCaseInsensitiveContains(search)
        }
    }

    private var contactsSection: some View {
        Section("Contacts (\(viewModel.contacts.count))") {
            if viewModel.contacts.isEmpty {
                FieldNote("The radio has no contacts yet. They are added when a node advertises, from Discovered nodes below, or from a contact link.")
            } else {
                TextField("Search contacts", text: $contactSearch, prompt: Text("Search contacts"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                MeshCoreContactColumns()
                ForEach(shownContacts) { contact in
                    MeshCoreContactRow(contact: contact, viewModel: viewModel)
                }
                if shownContacts.isEmpty {
                    FieldNote("No contact matches “\(contactSearch)”.")
                }
            }
        }
    }

    private var discoveredSection: some View {
        Section("Discovered nodes") {
            if viewModel.discovered.isEmpty {
                FieldNote("Nodes heard advertising that are not in the contacts appear here.")
            } else {
                ForEach(viewModel.discovered) { contact in
                    HStack(spacing: 10) {
                        Image(systemName: contact.typeSymbol)
                            .frame(width: 22)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(contact.name.isEmpty ? MeshCoreFormat.shortKey(contact.publicKey) : contact.name)
                                .fontWeight(.medium)
                                .lineLimit(1)
                            Text("\(contact.typeName) · heard \(Format.relative(contact.lastAdvertDate))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Button("Add") { Task { await viewModel.addDiscovered(contact) } }
                            .disabled(viewModel.isBusy)
                    }
                }
            }
        }
    }

    private var linkIsUsable: Bool {
        linkText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(MeshCoreProtocol.contactURIScheme)
    }

    private var linkSection: some View {
        Section("Add contact from link") {
            HStack {
                TextField("Contact link", text: $linkText, prompt: Text("meshcore://…"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .font(.system(.body, design: .monospaced))
                Button("Paste") { linkText = NSPasteboard.general.string(forType: .string) ?? "" }
                Button("Add Contact") {
                    Task {
                        if await viewModel.importLink(linkText) { linkText = "" }
                    }
                }
                .disabled(viewModel.isBusy || !linkIsUsable)
            }
            FieldNote("A contact link starts with meshcore:// and holds a node's name and key. Someone who wants to add this radio needs its link:")
            Button("Copy My Contact Link") { Task { await viewModel.copyLink(for: nil) } }
                .disabled(viewModel.isBusy)
        }
    }

    private var contactHandlingSection: some View {
        Section("Contact handling") {
            Toggle("Add new contacts automatically", isOn: Binding(
                get: { !(viewModel.selfInfo?.manualAddContacts ?? false) },
                set: { automatic in Task { await viewModel.setAddsContactsAutomatically(automatic) } }
            ))
            .disabled(viewModel.isBusy || viewModel.selfInfo == nil)
            FieldNote("When this is on, every node the radio hears advertising becomes a contact. When it is off, they wait under Discovered nodes until you add them.")
        }
    }

    // MARK: - Device

    /// The PIN as typed, when it is one the radio accepts.
    private var typedPIN: UInt32? {
        guard let pin = UInt32(pinText.trimmingCharacters(in: .whitespaces)),
              pin == 0 || (100_000...999_999).contains(pin) else { return nil }
        return pin
    }

    private var deviceSection: some View {
        Section("Device") {
            if let pin = viewModel.deviceInfo?.blePIN {
                DetailRow("Current pairing PIN", pin == 0 ? "No fixed PIN" : String(pin), monospaced: pin != 0)
            }
            LabeledContent("New Bluetooth pairing PIN") {
                HStack {
                    TextField("", text: $pinText, prompt: Text("123456"))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .multilineTextAlignment(.trailing)
                    Button("Set PIN") {
                        guard let pin = typedPIN else { return }
                        Task {
                            if await viewModel.setPIN(pin) { pinText = "" }
                        }
                    }
                    .disabled(viewModel.isBusy || typedPIN == nil)
                }
            }
            FieldNote("Six digits from 100000 to 999999, or 0 for no fixed PIN, in which case the radio chooses one itself. The PIN is asked for when a computer or phone pairs with the radio over Bluetooth.",
                      isWarning: !pinText.isEmpty && typedPIN == nil)

            HStack {
                Button("Reboot…") { model.pendingConfirmation = .rebootRadio }
                Button("Factory Reset…", role: .destructive) { isConfirmingFactoryReset = true }
            }
            .disabled(viewModel.isBusy)
            FieldNote("A reboot keeps everything. A factory reset erases the contacts, the channels and the identity key.")
        }
    }
}

// MARK: - Contact rows

/// Widths shared by the column titles and the rows, so they line up.
private enum ContactColumn {
    static let icon: CGFloat = 22
    static let route: CGFloat = 150
    static let lastAdvert: CGFloat = 76
    static let buttons: CGFloat = 56
}

private struct MeshCoreContactColumns: View {
    var body: some View {
        HStack(spacing: 10) {
            Color.clear.frame(width: ContactColumn.icon, height: 1)
            Text("Name and type")
            Spacer(minLength: 8)
            Text("Route").frame(width: ContactColumn.route, alignment: .leading)
            Text("Last advert").frame(width: ContactColumn.lastAdvert, alignment: .trailing)
            Color.clear.frame(width: ContactColumn.buttons, height: 1)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

private struct MeshCoreContactRow: View {
    @Environment(AppModel.self) private var model
    let contact: MeshCoreContact
    let viewModel: MeshCoreViewModel

    private var loginNote: String? {
        guard let isAdmin = viewModel.logins[contact.nodeNum] else { return nil }
        return isAdmin ? "Logged in as admin" : "Logged in as guest"
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: contact.typeSymbol)
                .frame(width: ContactColumn.icon)
                .foregroundStyle(.tint)
                .help(contact.typeName)
            VStack(alignment: .leading, spacing: 1) {
                Text(contact.name.isEmpty ? MeshCoreFormat.shortKey(contact.publicKey) : contact.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text([contact.typeName, loginNote].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text(contact.routeDescription)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: ContactColumn.route, alignment: .leading)
            Text(Format.relative(contact.lastAdvertDate))
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: ContactColumn.lastAdvert, alignment: .trailing)
            HStack(spacing: 6) {
                Button {
                    Task { await viewModel.setFavourite(contact, isFavourite: !contact.isFavourite) }
                } label: {
                    Image(systemName: contact.isFavourite ? "star.fill" : "star")
                        .foregroundStyle(contact.isFavourite ? Color.yellow : Color.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(viewModel.isBusy)
                .help(contact.isFavourite ? "Remove from favorites" : "Add to favorites")

                Menu {
                    actions
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Actions for this contact")
            }
            .frame(width: ContactColumn.buttons, alignment: .trailing)
        }
        .contextMenu { actions }
    }

    @ViewBuilder
    private var actions: some View {
        Button("Message", systemImage: "bubble.left") {
            model.selectedConversation = .direct(contact.nodeNum)
            model.sidebarSelection = .messages
        }

        Divider()

        Group {
            Button("Find Route", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                Task { await viewModel.findRoute(contact) }
            }
            Button("Reset Route", systemImage: "arrow.counterclockwise") {
                Task { await viewModel.resetRoute(contact) }
            }
            Button("Share", systemImage: "square.and.arrow.up") {
                Task { await viewModel.share(contact) }
            }
            Button("Copy Contact Link", systemImage: "link") {
                Task { await viewModel.copyLink(for: contact) }
            }

            if contact.isManaged {
                Divider()
                Button("Log In…", systemImage: "key") { viewModel.sheet = .login(contact) }
                Button("Log Out", systemImage: "rectangle.portrait.and.arrow.right") {
                    Task { await viewModel.logout(from: contact) }
                }
                Button("Request Status", systemImage: "waveform.path.ecg") {
                    Task { await viewModel.requestStatus(of: contact) }
                }
                Button("Send Command…", systemImage: "terminal") { viewModel.sheet = .command(contact) }
            }

            Button("Request Telemetry", systemImage: "thermometer.medium") {
                Task { await viewModel.requestTelemetry(of: contact) }
            }

            Divider()

            Button("Remove…", systemImage: "trash", role: .destructive) {
                model.pendingConfirmation = .removeNode(contact.nodeNum)
            }
        }
        .disabled(viewModel.isBusy)
    }
}
