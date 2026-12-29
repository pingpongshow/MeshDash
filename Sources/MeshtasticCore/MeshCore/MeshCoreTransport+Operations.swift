import Foundation
import MeshtasticProtobufs

// What a MeshCore radio can do that has no Meshtastic counterpart. The app
// reaches these through `MeshSession.meshCore`. Each one returns its result or
// throws a `MeshCoreError`, whose description is written for the user.
//
// Snapshots (`deviceInfo`, `selfInfo`, `contacts`, `discovered`) can be read
// from any thread at any time. `revision` goes up whenever one of them
// changes; `snapshotChanges()` is a stream of those new revision numbers, for
// a view to `for await` over and re-read the snapshots on each element. Any
// number of streams can be open at once, and each ends when the link closes.

extension MeshCoreTransport {

    // MARK: - Snapshots

    /// What the radio said about its build. Nil until the handshake, and on
    /// firmware too old to answer.
    public var deviceInfo: MeshCoreDeviceInfo? { state.withLock { $0.deviceInfo } }

    /// The radio's own identity and settings, kept current as they are changed.
    public var selfInfo: MeshCoreSelfInfo? { state.withLock { $0.selfInfo } }

    /// The radio's contacts, sorted by name. Each has its MeshCore type,
    /// flags, route and key; `nodeNum` is the node it appears as.
    public var contacts: [MeshCoreContact] {
        state.withLock { Array($0.contacts.values) }.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    /// Nodes heard advertising that the radio has not added to its contacts.
    public var discovered: [MeshCoreContact] {
        state.withLock { Array($0.discovered.values) }.sorted { $0.lastAdvert > $1.lastAdvert }
    }

    /// Goes up each time a snapshot changes.
    public var revision: UInt64 { state.withLock { $0.revision } }

    /// The contact shown as this node, if the node is a contact.
    public func contact(for nodeNum: UInt32) -> MeshCoreContact? { contactRecord(for: nodeNum) }

    /// The node number this radio appears as.
    public var nodeNum: UInt32 { myNodeNum }

    /// New revision numbers as the snapshots change. Only the latest is kept
    /// for a reader that falls behind.
    public func snapshotChanges() -> AsyncStream<UInt64> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            let isOpen = state.withLock { state -> Bool in
                guard !state.isClosing else { return false }
                state.observers[id] = continuation
                return true
            }
            guard isOpen else {
                continuation.finish()
                return
            }
            continuation.onTermination = { [weak self] _ in
                self?.state.withLock { $0.observers[id] = nil }
            }
        }
    }

    // MARK: - Adverts and contacts

    /// Announces this radio: to everyone in reach of the mesh with `flood`,
    /// otherwise only to direct neighbours.
    public func sendAdvert(flood: Bool) async throws {
        try await command(MeshCoreCommands.sendSelfAdvert(flood: flood), expecting: [.ok], doing: "send the advert")
    }

    /// Forgets the stored route to a contact, so the next message floods and
    /// a new route is learned.
    public func resetPath(for nodeNum: UInt32) async throws {
        let contact = try requireContact(nodeNum)
        try await command(MeshCoreCommands.resetPath(key: contact.publicKey), expecting: [.ok],
                          doing: "reset the route")
        enqueue(.refreshContact(key: contact.publicKey))
    }

    /// Sends one of this radio's contacts out as an advert, for others to add.
    public func shareContact(_ nodeNum: UInt32) async throws {
        let contact = try requireContact(nodeNum)
        try await command(MeshCoreCommands.shareContact(key: contact.publicKey), expecting: [.ok],
                          doing: "share the contact")
    }

    /// A `meshcore://` link for a contact, or for this radio itself with nil.
    public func exportContact(_ nodeNum: UInt32?) async throws -> String {
        let key: Data? = try nodeNum.flatMap { $0 == myNodeNum ? nil : try requireContact($0).publicKey }
        let reply = try await command(MeshCoreCommands.exportContact(key: key), expecting: [.exportContact],
                                      doing: "export the contact")
        guard let blob = MeshCoreProtocol.exportedContact(reply) else {
            throw MeshCoreError.unexpectedReply("export the contact")
        }
        return MeshCoreProtocol.contactURI(for: blob)
    }

    /// Adds the contact in a `meshcore://` link to the radio.
    public func importContact(_ uri: String) async throws {
        guard let blob = MeshCoreProtocol.contactBlob(fromURI: uri) else {
            throw MeshCoreError.invalid("That is not a MeshCore contact link. It should start with meshcore:// and continue in hexadecimal.")
        }
        let frame = MeshCoreCommands.importContact(blob: blob)
        guard frame.count > MeshCoreProtocol.minimumImportFrame else {
            throw MeshCoreError.invalid("That contact link is too short to hold a contact.")
        }
        try await command(frame, expecting: [.ok], doing: "import the contact")
        // The link does not say whose key it holds in a form this app reads,
        // so the new contact is found by reading the list again.
        enqueue(.reloadContacts)
    }

    /// Adds a node from `discovered` to the radio's contacts.
    public func addDiscovered(_ contact: MeshCoreContact) async throws {
        try await command(MeshCoreCommands.addUpdateContact(contact), expecting: [.ok], doing: "add the contact")
        file(contact, alwaysEmit: true, reportMove: false)
    }

    /// Removes a contact from the radio.
    public func removeContact(_ nodeNum: UInt32) async throws {
        let contact = try requireContact(nodeNum)
        try await command(MeshCoreCommands.removeContact(key: contact.publicKey), expecting: [.ok],
                          doing: "remove the contact")
        forget(key: contact.publicKey)
    }

    /// Marks a contact as a favourite, or not. The radio takes a contact only
    /// whole, so the stored record is sent back with the one flag changed.
    public func setFavourite(_ nodeNum: UInt32, isFavourite: Bool) async throws {
        var contact = try requireContact(nodeNum)
        if isFavourite {
            contact.flags |= MeshCoreContact.favouriteFlag
        } else {
            contact.flags &= ~MeshCoreContact.favouriteFlag
        }
        try await command(MeshCoreCommands.addUpdateContact(contact), expecting: [.ok], doing: "update the contact")
        file(contact, alwaysEmit: true, reportMove: false)
    }

    /// Asks the mesh for the routes to and from a contact.
    public func discoverPath(to nodeNum: UInt32) async throws -> MeshCorePathDiscovery {
        let contact = try requireContact(nodeNum)
        let doing = "find a route to \(contact.name)"
        let frame = try await requestThenPush(MeshCoreCommands.sendPathDiscoveryRequest(key: contact.publicKey),
                                              awaiting: .pathDiscovery(prefix: contact.prefix), doing: doing)
        guard let discovery = MeshCorePathDiscovery(frame: frame) else { throw MeshCoreError.unexpectedReply(doing) }
        return discovery
    }

    // MARK: - Repeaters and room servers

    /// Logs in to a repeater or room server. Returns once it has answered;
    /// throws `loginRefused` when it says no.
    public func login(to nodeNum: UInt32, password: String) async throws -> MeshCoreLoginResult {
        let contact = try requireContact(nodeNum)
        guard password.utf8.count <= MeshCoreProtocol.maxPasswordBytes else {
            throw MeshCoreError.invalid("The password can be at most \(MeshCoreProtocol.maxPasswordBytes) characters.")
        }
        let doing = "log in to \(contact.name)"
        let frame = try await requestThenPush(MeshCoreCommands.sendLogin(key: contact.publicKey, password: password),
                                              awaiting: .login(prefix: contact.prefix), doing: doing)
        guard let result = MeshCoreLoginResult(frame: frame) else { throw MeshCoreError.unexpectedReply(doing) }
        guard result.succeeded else { throw MeshCoreError.loginRefused }
        return result
    }

    public func logout(from nodeNum: UInt32) async throws {
        let contact = try requireContact(nodeNum)
        try await command(MeshCoreCommands.logout(key: contact.publicKey), expecting: [.ok],
                          doing: "log out of \(contact.name)")
    }

    /// Asks a repeater or room server for its counters.
    public func requestStatus(of nodeNum: UInt32) async throws -> MeshCoreStatus {
        let contact = try requireContact(nodeNum)
        let doing = "read the status of \(contact.name)"
        let frame = try await requestThenPush(MeshCoreCommands.sendStatusRequest(key: contact.publicKey),
                                              awaiting: .status(prefix: contact.prefix), doing: doing)
        guard let status = MeshCoreStatus(frame: frame) else { throw MeshCoreError.unexpectedReply(doing) }
        return status
    }

    /// Asks a node — or this radio, with its own node number — for its sensor
    /// readings. The same readings also reach the session as telemetry.
    public func requestTelemetry(of nodeNum: UInt32) async throws -> [MeshCoreLPPReading] {
        if nodeNum == myNodeNum, let prefix = selfInfo?.prefix {
            // The radio answers for itself at once, with the same frame a
            // remote answer arrives in, and without a SENT first.
            let doing = "read the radio's sensors"
            try await post(MeshCoreCommands.sendTelemetryRequest(), doing: doing)
            guard let frame = await waitForPush([.telemetry(prefix: prefix)], timeout: timings.requestTimeout) else {
                throw isClosing ? MeshCoreError.notConnected : MeshCoreError.timedOut(doing)
            }
            return MeshCoreTelemetryResponse(frame: frame)?.readings ?? []
        }
        let contact = try requireContact(nodeNum)
        let doing = "read the sensors of \(contact.name)"
        let frame = try await requestThenPush(MeshCoreCommands.sendTelemetryRequest(key: contact.publicKey),
                                              awaiting: .telemetry(prefix: contact.prefix), doing: doing)
        guard let response = MeshCoreTelemetryResponse(frame: frame) else { throw MeshCoreError.unexpectedReply(doing) }
        return response.readings
    }

    /// Sends a command line to a repeater or room server that this radio is
    /// logged in to. The answer arrives as an ordinary message from that node.
    public func sendCommand(_ text: String, to nodeNum: UInt32) async throws {
        let contact = try requireContact(nodeNum)
        guard !text.isEmpty, text.utf8.count <= MeshCoreProtocol.maxTextBytes else {
            throw MeshCoreError.invalid("A command can be at most \(MeshCoreProtocol.maxTextBytes) bytes long.")
        }
        try await command(MeshCoreCommands.sendText(type: .cliCommand, attempt: 0, timestamp: Self.now(),
                                                    recipientPrefix: contact.prefix, text: text),
                          expecting: [.sent], doing: "send the command to \(contact.name)")
    }

    /// Sends a request the radio acknowledges with SENT, then waits for the
    /// push that carries the real answer, for as long as the radio suggests.
    private func requestThenPush(_ frame: Data, awaiting key: WaitKey, doing: String) async throws -> Data {
        let reply = try await command(frame, expecting: [.sent], doing: doing)
        guard let sent = MeshCoreSent(frame: reply) else { throw MeshCoreError.unexpectedReply(doing) }
        guard let push = await waitForPush([key], timeout: wait(after: sent)) else {
            throw isClosing ? MeshCoreError.notConnected : MeshCoreError.timedOut(doing)
        }
        return push
    }

    // MARK: - This radio

    public func batteryAndStorage() async throws -> MeshCoreBattery {
        let doing = "read the battery"
        let reply = try await command(MeshCoreCommands.getBatteryAndStorage(), expecting: [.batteryAndStorage],
                                      doing: doing)
        guard let battery = MeshCoreBattery(frame: reply) else { throw MeshCoreError.unexpectedReply(doing) }
        return battery
    }

    /// The radio's counters: core, radio and packets. A part the firmware
    /// does not offer is left nil; it throws only when none could be read.
    public func stats() async throws -> MeshCoreStats {
        let doing = "read the statistics"
        var stats = MeshCoreStats()
        var firstError: Error?
        for type in [MeshCoreStatsType.core, .radio, .packets] {
            do {
                let reply = try await command(MeshCoreCommands.getStats(type), expecting: [.stats], doing: doing)
                guard let part = MeshCoreStats(frame: reply) else { continue }
                if let core = part.core { stats.core = core }
                if let radio = part.radio { stats.radio = radio }
                if let packets = part.packets { stats.packets = packets }
            } catch {
                if isClosing { throw MeshCoreError.notConnected }
                firstError = firstError ?? error
            }
        }
        if stats == MeshCoreStats(), let firstError { throw firstError }
        return stats
    }

    /// Sets the Bluetooth pairing PIN: six digits, or 0 for a random one.
    public func setDevicePIN(_ pin: UInt32) async throws {
        guard pin == 0 || (100_000...999_999).contains(pin) else {
            throw MeshCoreError.invalid("The PIN must be six digits and cannot start with 0, or be 0 to let the radio choose.")
        }
        try await command(MeshCoreCommands.setDevicePIN(pin), expecting: [.ok], doing: "set the PIN")
        state.withLock { $0.deviceInfo?.blePIN = pin }
        noteChange()
    }

    /// Chooses whether nodes heard advertising are added as contacts only by
    /// hand. The radio's other related settings are sent back unchanged.
    public func setManualAddContacts(_ manual: Bool) async throws {
        guard let current = selfInfo else { throw MeshCoreError.notConnected }
        try await setOtherParams(manualAddContacts: manual, telemetryBits: current.telemetryBits,
                                 advertLocationPolicy: current.advertLocationPolicy, multiAcks: current.multiAcks)
    }

    /// Sets the four "other" settings together, which is the only way the
    /// radio takes them. `telemetryBits`: base in bits 0-1, location in 2-3,
    /// environment in 4-5.
    public func setOtherParams(manualAddContacts: Bool, telemetryBits: UInt8,
                               advertLocationPolicy: UInt8, multiAcks: UInt8) async throws {
        try await command(MeshCoreCommands.setOtherParams(manualAddContacts: manualAddContacts,
                                                          telemetryBits: telemetryBits,
                                                          advertLocationPolicy: advertLocationPolicy,
                                                          multiAcks: multiAcks),
                          expecting: [.ok], doing: "save the settings")
        state.withLock { state in
            state.selfInfo?.manualAddContacts = manualAddContacts
            state.selfInfo?.telemetryBits = telemetryBits
            state.selfInfo?.advertLocationPolicy = advertLocationPolicy
            state.selfInfo?.multiAcks = multiAcks
        }
        noteChange()
    }

    public func autoAddConfig() async throws -> MeshCoreAutoAddConfig {
        let doing = "read the auto-add settings"
        let reply = try await command(MeshCoreCommands.getAutoAddConfig(), expecting: [.autoAddConfig], doing: doing)
        guard let config = MeshCoreAutoAddConfig(frame: reply) else { throw MeshCoreError.unexpectedReply(doing) }
        return config
    }

    public func setAutoAddConfig(_ config: MeshCoreAutoAddConfig) async throws {
        try await command(MeshCoreCommands.setAutoAddConfig(config), expecting: [.ok],
                          doing: "save the auto-add settings")
    }

    public func tuning() async throws -> MeshCoreTuning {
        let doing = "read the tuning settings"
        let reply = try await command(MeshCoreCommands.getTuningParams(), expecting: [.tuningParams], doing: doing)
        guard let tuning = MeshCoreTuning(frame: reply) else { throw MeshCoreError.unexpectedReply(doing) }
        return tuning
    }

    public func setTuning(_ tuning: MeshCoreTuning) async throws {
        try await command(MeshCoreCommands.setTuningParams(tuning), expecting: [.ok],
                          doing: "save the tuning settings")
    }

    /// Restarts the radio. It does not answer; the link drops and the
    /// session reconnects.
    public func reboot() async throws {
        try await post(MeshCoreCommands.reboot(), doing: "reboot the radio")
    }

    /// Erases the radio's settings, identity and contacts. This cannot be undone.
    public func factoryReset() async throws {
        try await command(MeshCoreCommands.factoryReset(), expecting: [.ok], doing: "reset the radio")
    }
}
