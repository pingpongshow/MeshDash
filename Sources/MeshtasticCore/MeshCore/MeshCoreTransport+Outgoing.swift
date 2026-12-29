import Foundation
import MeshtasticProtobufs

// What the session sends, turned into MeshCore commands. Nothing is dropped
// silently: a request with no MeshCore counterpart produces a status line.

extension MeshCoreTransport {

    public func send(_ toRadio: Data) async throws {
        guard let message = try? ToRadio(serializedBytes: toRadio),
              let variant = message.payloadVariant else { return }

        switch variant {
        case .wantConfigID(let nonce):
            // Run as a job, so the caller is not held up while the contacts
            // load and everything a push starts waits until it is over.
            enqueue(.handshake(nonce: nonce))
        case .packet(let packet):
            await handleOutgoing(packet)
        case .heartbeat, .disconnect:
            // The radio layer's keep-alive and goodbye. A MeshCore radio
            // needs neither.
            break
        default:
            emit(.status("That request is not available on a MeshCore radio."))
        }
    }

    private func handleOutgoing(_ packet: MeshPacket) async {
        guard case .decoded(let data) = packet.payloadVariant else {
            emit(.status("Encrypted packets cannot be passed to a MeshCore radio."))
            return
        }
        guard state.withLock({ $0.selfInfo != nil }) else {
            emit(.status("The MeshCore radio is not ready yet."))
            return
        }
        let me = myNodeNum
        switch data.portnum {
        case .textMessageApp:
            let text = String(decoding: data.payload, as: UTF8.self)
            if packet.to == broadcastNodeNum {
                await sendChannelText(text, packet: packet)
            } else {
                await sendDirectText(text, packet: packet)
            }
        case .adminApp:
            if packet.to == me || packet.to == 0 {
                await handleAdmin(data: data, packet: packet)
            } else {
                emit(.status("Changing another node's settings this way is not available on a MeshCore radio. Log in to a repeater or room server instead."))
            }
        case .tracerouteApp:
            await startTrace(packet: packet)
        case .telemetryApp where data.wantResponse:
            await requestTelemetryQuietly(from: packet.to)
        case .positionApp where data.wantResponse, .nodeinfoApp where data.wantResponse:
            // MeshCore nodes announce themselves with adverts; there is
            // nothing to ask for, and nothing is lost by not asking.
            break
        default:
            emit(.status("\(data.portnum.displayName) packets are not available on a MeshCore radio."))
        }
    }

    // MARK: - Text

    private func sendChannelText(_ text: String, packet: MeshPacket) async {
        let myName = state.withLock { $0.selfInfo?.name ?? "" }
        guard text.utf8.count <= MeshCoreProtocol.maxChannelTextBytes(senderName: myName) else {
            emitRouting(requestID: packet.id, error: .tooLarge)
            return
        }
        guard let channel = UInt8(exactly: packet.channel) else {
            emitRouting(requestID: packet.id, error: .noChannel)
            return
        }
        do {
            // The radio answers OK and nothing more: a channel message is
            // never acknowledged, so no delivery is ever reported for one.
            try await command(MeshCoreCommands.sendChannelText(channel: channel, timestamp: Self.now(), text: text),
                              expecting: [.ok], doing: "send the message")
        } catch {
            emitRouting(requestID: packet.id, error: Self.routingError(for: error, fallback: .noChannel))
            emit(.status(error.localizedDescription))
        }
    }

    private func sendDirectText(_ text: String, packet: MeshPacket) async {
        guard text.utf8.count <= MeshCoreProtocol.maxTextBytes else {
            emitRouting(requestID: packet.id, error: .tooLarge)
            return
        }
        guard let contact = contactRecord(for: packet.to) else {
            // A MeshCore message is encrypted to the recipient's key, and
            // only a contact has one.
            emitRouting(requestID: packet.id, error: .pkiUnknownPubkey)
            emit(.status("\(MeshCoreMapping.nodeID(packet.to)) is not in this radio's contacts, so it cannot be written to."))
            return
        }

        let timestamp = Self.now()
        let first: MeshCoreSent
        do {
            first = try await sendTextAttempt(0, to: contact, text: text, timestamp: timestamp)
        } catch {
            emitRouting(requestID: packet.id, error: Self.routingError(for: error, fallback: .noResponse))
            emit(.status(error.localizedDescription))
            return
        }
        // A packet that did not ask for an acknowledgement is not followed up.
        guard packet.wantAck else { return }
        Task { [weak self] in
            await self?.followDelivery(of: packet.id, to: contact, text: text, timestamp: timestamp, first: first)
        }
    }

    private func sendTextAttempt(_ attempt: Int, to contact: MeshCoreContact, text: String,
                                 timestamp: UInt32) async throws -> MeshCoreSent {
        let reply = try await command(
            MeshCoreCommands.sendText(attempt: UInt8(clamping: attempt), timestamp: timestamp,
                                      recipientPrefix: contact.prefix, text: text),
            expecting: [.sent], doing: "send the message")
        guard let sent = MeshCoreSent(frame: reply) else { throw MeshCoreError.unexpectedReply("send the message") }
        return sent
    }

    /// Waits for the recipient's confirmation and sends again when none comes.
    ///
    /// The radio never reports a failure, so this side keeps time. Every
    /// attempt carries the same timestamp, which is how the recipient knows a
    /// repeat from a new message. Before the last attempt the stored route is
    /// reset, so that one floods. A confirmation of any attempt counts.
    private func followDelivery(of packetID: UInt32, to contact: MeshCoreContact, text: String,
                                timestamp: UInt32, first: MeshCoreSent) async {
        let attempts = max(1, timings.sendAttempts)
        var sent = first
        var keys: [WaitKey] = []
        for attempt in 0..<attempts {
            if attempt > 0 {
                if attempt == attempts - 1 {
                    _ = try? await command(MeshCoreCommands.resetPath(key: contact.publicKey), expecting: [.ok],
                                           doing: "reset the route")
                }
                do {
                    sent = try await sendTextAttempt(attempt, to: contact, text: text, timestamp: timestamp)
                } catch {
                    if !isClosing { emitRouting(requestID: packetID, error: .maxRetransmit) }
                    return
                }
            }
            keys.append(.acknowledgement(sent.expectedAck))
            if await waitForPush(keys, timeout: wait(after: sent)) != nil {
                // From the recipient, which is what makes the session show
                // the message as delivered.
                emitRouting(requestID: packetID, error: .none, from: contact.nodeNum)
                return
            }
            if isClosing { return }
        }
        emitRouting(requestID: packetID, error: .maxRetransmit)
    }

    /// The routing error that best says why the radio would not take a message.
    private static func routingError(for error: Error, fallback: Routing.Error) -> Routing.Error {
        switch error {
        case MeshCoreError.refused(.notFound, _): .pkiUnknownPubkey
        case MeshCoreError.refused(.illegalArgument, _): .badRequest
        case MeshCoreError.timedOut: .timeout
        case MeshCoreError.notConnected: .noInterface
        default: fallback
        }
    }

    // MARK: - Traceroute

    /// Traces the stored route to a contact and answers the session's
    /// traceroute with what comes back.
    private func startTrace(packet: MeshPacket) async {
        guard let contact = contactRecord(for: packet.to), let route = contact.route else {
            // No stored route: messages to this contact flood, and there is
            // no path to trace.
            emitRouting(requestID: packet.id, error: .noRoute)
            return
        }
        // The trace request gives the hash size as a power of two.
        guard let exponent = [1: UInt8(0), 2: 1, 4: 2][route.hashSize] else {
            emitRouting(requestID: packet.id, error: .noRoute)
            emit(.status("The route to “\(contact.name)” uses \(route.hashSize)-byte hops, which a trace cannot follow."))
            return
        }
        let tag = UInt32.random(in: 1...UInt32.max)
        let sent: MeshCoreSent
        do {
            let reply = try await command(
                MeshCoreCommands.sendTracePath(tag: tag, auth: Self.traceAuthCode, flags: exponent,
                                               path: contact.outPath),
                expecting: [.sent], doing: "start the trace")
            guard let parsed = MeshCoreSent(frame: reply) else { throw MeshCoreError.unexpectedReply("start the trace") }
            sent = parsed
        } catch {
            emitRouting(requestID: packet.id, error: Self.routingError(for: error, fallback: .noResponse))
            emit(.status(error.localizedDescription))
            return
        }

        let requestID = packet.id
        let target = contact.nodeNum
        let timeout = wait(after: sent)
        Task { [weak self] in
            guard let self else { return }
            guard let frame = await self.waitForPush([.trace(tag: tag)], timeout: timeout),
                  let trace = MeshCoreTrace(frame: frame) else {
                if !self.isClosing { self.emitRouting(requestID: requestID, error: .timeout) }
                return
            }
            let me = self.myNodeNum
            let reply = MeshCoreMapping.traceroutePacket(trace, requestID: requestID, target: target,
                                                         myNodeNum: me) { self.nodeNum(forHash: $0) }
            self.emit(from: { $0.packet = reply })
        }
    }

    /// The contact a repeater hash stands for: the one contact whose key
    /// starts with it, repeaters first. With none, or several, the hash
    /// itself is shown as the node number.
    func nodeNum(forHash hash: Data) -> UInt32 {
        let matches: [MeshCoreContact] = state.withLock { state in
            state.keyByNode.values.compactMap { state.contacts[$0] }.filter { $0.publicKey.starts(with: hash) }
        }
        let repeaters = matches.filter { $0.type == .repeater }
        if repeaters.count == 1 { return repeaters[0].nodeNum }
        if matches.count == 1 { return matches[0].nodeNum }
        return MeshCoreMapping.nodeNum(forUnmatchedHash: hash)
    }

    // MARK: - Telemetry

    /// Asks a contact for its sensor readings. The answer arrives as a push
    /// and is passed on as telemetry packets from there.
    private func requestTelemetryQuietly(from nodeNum: UInt32) async {
        guard let contact = contactRecord(for: nodeNum) else { return }
        do {
            try await command(MeshCoreCommands.sendTelemetryRequest(key: contact.publicKey), expecting: [.sent],
                              doing: "ask for telemetry")
        } catch {
            emit(.status(error.localizedDescription))
        }
    }

    // MARK: - Admin

    /// Maps the admin messages a MeshCore radio can honour onto its commands,
    /// answers reads from what is already known, and says so plainly for the rest.
    private func handleAdmin(data: DataMessage, packet: MeshPacket) async {
        guard let admin = try? AdminMessage(serializedBytes: data.payload),
              let variant = admin.payloadVariant else { return }
        let (me, selfInfo, deviceInfo) = state.withLock { ($0.myNodeNum, $0.selfInfo, $0.deviceInfo) }
        guard let selfInfo else { return }

        func respond(_ build: (inout AdminMessage) -> Void) {
            var answer = AdminMessage()
            build(&answer)
            emit(from: { $0.packet = MeshCoreMapping.adminPacket(answer, requestID: packet.id, node: me) })
        }

        switch variant {
        case .beginEditSettings, .commitEditSettings:
            // Meshtastic's way of batching writes. Each MeshCore command
            // takes effect by itself.
            break

        // Writes.
        case .setOwner(let user):
            await setName(user.longName)
        case .setConfig(let config):
            if case .lora(let lora) = config.payloadVariant {
                await saveLoRa(lora)
            } else {
                emit(.status("Only the name, the LoRa settings and the position can be changed on a MeshCore radio."))
            }
        case .setFixedPosition(let position):
            // Meshtastic carries degrees × 1e7, MeshCore × 1e6.
            await setPosition(latitudeE6: Int32((Double(position.latitudeI) / 10).rounded()),
                              longitudeE6: Int32((Double(position.longitudeI) / 10).rounded()))
        case .removeFixedPosition:
            await setPosition(latitudeE6: 0, longitudeE6: 0)
        case .setChannel(let channel):
            await saveChannel(channel)
        case .removeByNodenum(let nodeNum):
            await removeContactQuietly(nodeNum)
        case .setFavoriteNode(let nodeNum):
            await setFavouriteQuietly(nodeNum, isFavourite: true)
        case .removeFavoriteNode(let nodeNum):
            await setFavouriteQuietly(nodeNum, isFavourite: false)
        case .rebootSeconds:
            await report("reboot the radio") { try await self.reboot() }
        case .setTimeOnly(let epoch):
            await report("set the radio's clock") {
                try await self.command(MeshCoreCommands.setDeviceTime(epoch), expecting: [.ok],
                                       doing: "set the radio's clock")
            }

        // Reads, answered from what the handshake and later changes left.
        case .getOwnerRequest:
            respond { $0.getOwnerResponse = MeshCoreMapping.selfNodeInfo(selfInfo, num: me, now: Self.now()).user }
        case .getConfigRequest(let type):
            if let config = MeshCoreMapping.config(type, selfInfo: selfInfo, device: deviceInfo) {
                respond { $0.getConfigResponse = config }
            } else {
                emit(.status("A MeshCore radio does not have those settings."))
            }
        case .getChannelRequest(let oneBased):
            // The request counts channels from one.
            let index = oneBased == 0 ? 0 : oneBased - 1
            let known = UInt8(exactly: index).flatMap { slot in state.withLock { $0.channels[slot] } }
            var channel = known.map(MeshCoreMapping.channel(from:)) ?? Channel()
            if known == nil {
                channel.index = Int32(clamping: index)
                channel.role = .disabled
            }
            respond { $0.getChannelResponse = channel }
        case .getDeviceMetadataRequest:
            respond { $0.getDeviceMetadataResponse = MeshCoreMapping.metadata(device: deviceInfo) }
        case .getDeviceConnectionStatusRequest:
            var status = DeviceConnectionStatus()
            switch address.kind {
            case .bluetooth: status.bluetooth.isConnected = true
            case .serial:
                status.serial.isConnected = true
                status.serial.baud = 115_200
            case .tcp, .meshpoint: status.wifi.status.isConnected = true
            }
            respond { $0.getDeviceConnectionStatusResponse = status }

        default:
            emit(.status("\(Self.plainName(of: variant)) is not available on a MeshCore radio."))
        }
    }

    /// "shutdownSeconds(5)" → "Shutdown seconds", for a status line.
    private static func plainName(of variant: AdminMessage.OneOf_PayloadVariant) -> String {
        let raw = String(describing: variant)
        let caseName = raw.prefix { $0 != "(" }
        var words = ""
        for character in caseName {
            if character.isUppercase, !words.isEmpty { words.append(" ") }
            words.append(words.isEmpty ? Character(character.uppercased()) : Character(character.lowercased()))
        }
        return words.isEmpty ? "That request" : words
    }

    /// Runs a write and turns a failure into a status line.
    @discardableResult
    private func report(_ doing: String, _ body: () async throws -> Void) async -> Bool {
        do {
            try await body()
            return true
        } catch {
            if !isClosing { emit(.status(error.localizedDescription)) }
            return false
        }
    }

    /// Shows the radio's real settings again a moment after a refused save.
    private func echoLater(_ build: @escaping @Sendable (inout FromRadio) -> Void) {
        let delay = timings.settingsEchoDelay
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !self.isClosing else { return }
            self.emit(from: build)
        }
    }

    private func emitSelfNode() {
        let (me, selfInfo) = state.withLock { ($0.myNodeNum, $0.selfInfo) }
        guard let selfInfo else { return }
        emit(from: { $0.nodeInfo = MeshCoreMapping.selfNodeInfo(selfInfo, num: me, now: Self.now()) })
    }

    private func setName(_ name: String) async {
        let cut = MeshCoreProtocol.truncate(name.trimmingCharacters(in: .whitespacesAndNewlines),
                                            toBytes: MeshCoreProtocol.maxNameBytes)
        guard !cut.isEmpty else {
            emit(.status("The radio's name cannot be empty."))
            return
        }
        let saved = await report("rename the radio") {
            try await self.command(MeshCoreCommands.setAdvertName(cut), expecting: [.ok], doing: "rename the radio")
        }
        if saved {
            state.withLock { $0.selfInfo?.name = cut }
            noteChange()
            emitSelfNode()
        } else {
            let (me, selfInfo) = state.withLock { ($0.myNodeNum, $0.selfInfo) }
            if let selfInfo {
                echoLater { $0.nodeInfo = MeshCoreMapping.selfNodeInfo(selfInfo, num: me, now: Self.now()) }
            }
        }
    }

    private func setPosition(latitudeE6: Int32, longitudeE6: Int32) async {
        let saved = await report("set the radio's position") {
            try await self.command(MeshCoreCommands.setAdvertLatLon(latitudeE6: latitudeE6, longitudeE6: longitudeE6),
                                   expecting: [.ok], doing: "set the radio's position")
        }
        guard saved else { return }
        let updated: (MeshCoreSelfInfo, MeshCoreDeviceInfo?)? = state.withLock { state in
            state.selfInfo?.latitudeE6 = latitudeE6
            state.selfInfo?.longitudeE6 = longitudeE6
            return state.selfInfo.map { ($0, state.deviceInfo) }
        }
        noteChange()
        emitSelfNode()
        if let (selfInfo, device) = updated,
           let config = MeshCoreMapping.config(.positionConfig, selfInfo: selfInfo, device: device) {
            emit(from: { $0.config = config })
        }
    }

    /// Sends the LoRa settings that differ from what the radio has. MeshCore
    /// takes a frequency, bandwidth, spreading factor and coding rate as one
    /// command and the power as another; it has no presets and no regions.
    private func saveLoRa(_ lora: Config.LoRaConfig) async {
        guard let current = state.withLock({ $0.selfInfo }) else { return }
        var updated = current
        var problem: String?

        if lora.usePreset {
            problem = "A MeshCore radio has no modem presets. Set the frequency, bandwidth, spreading factor and coding rate by hand."
        } else if let frequency = MeshCoreMapping.frequencyKHz(fromMHz: lora.overrideFrequency),
                  let spreadingFactor = UInt8(exactly: lora.spreadFactor), (5...12).contains(spreadingFactor),
                  let codingRate = UInt8(exactly: lora.codingRate), (5...8).contains(codingRate),
                  lora.bandwidth > 0 {
            updated.frequencyKHz = frequency
            updated.bandwidthHz = MeshCoreMapping.bandwidthHz(forCode: lora.bandwidth, current: current.bandwidthHz)
            updated.spreadingFactor = spreadingFactor
            updated.codingRate = codingRate
        } else {
            problem = "Not saved: a MeshCore radio needs a frequency, a bandwidth, a spreading factor from 5 to 12 and a coding rate from 5 to 8."
        }

        var changed = false
        var failed = false
        if let problem {
            emit(.status(problem))
            failed = true
        } else if updated != current {
            let saved = await report("save the radio settings") {
                try await self.command(
                    MeshCoreCommands.setRadioParams(frequencyKHz: updated.frequencyKHz, bandwidthHz: updated.bandwidthHz,
                                                    spreadingFactor: updated.spreadingFactor,
                                                    codingRate: updated.codingRate),
                    expecting: [.ok], doing: "save the radio settings")
            }
            if saved { changed = true } else { updated = current; failed = true }
        }

        if Int(lora.txPower) != current.txPower, let power = Int8(exactly: lora.txPower) {
            let saved = await report("set the transmit power") {
                try await self.command(MeshCoreCommands.setRadioTxPower(power), expecting: [.ok],
                                       doing: "set the transmit power")
            }
            if saved { updated.txPower = Int(power); changed = true } else { failed = true }
        } else if Int(lora.txPower) != current.txPower {
            emit(.status("Not saved: \(lora.txPower) dBm is not a power the radio can be set to."))
            failed = true
        }

        if changed {
            let accepted = updated
            state.withLock { $0.selfInfo = accepted }
            noteChange()
            emit(.status("Radio settings saved. The radio may need a restart to use them."))
        }
        // What the radio now holds, which is not always what was asked for:
        // MeshCore keeps no region, preset or hop limit.
        let truth = updated
        var config = Config()
        config.lora = MeshCoreMapping.loRaConfig(from: truth)
        let shown = config
        if failed {
            echoLater { $0.config = shown }
        } else {
            emit(from: { $0.config = shown })
        }
    }

    private func saveChannel(_ channel: Channel) async {
        let wanted: MeshCoreChannel
        switch MeshCoreMapping.meshCoreChannel(from: channel) {
        case .failure(.badIndex):
            emit(.status("Channel \(channel.index) does not exist on this radio."))
            return
        case .failure(.unusableKey(let name, let keyBytes)):
            emit(.status("Channel “\(name)” was not saved: a MeshCore channel key is 16 bytes and this one is \(keyBytes). Give the channel a name that starts with # to have its key made from the name."))
            echoChannel(index: channel.index)
            return
        case .success(let converted):
            wanted = converted
        }

        let (count, existing) = state.withLock { ($0.channelCount, $0.channels[wanted.index]) }
        guard Int(wanted.index) < count else {
            // The session saves all eight Meshtastic slots; the empty ones
            // past the radio's own count need nothing.
            if !wanted.isEmpty {
                emit(.status("Channel “\(wanted.name)” was not saved: this radio has \(count) channel slot\(count == 1 ? "" : "s")."))
            }
            return
        }
        // Unchanged slots are not written again.
        if existing == wanted { return }

        let saved = await report("save channel \(wanted.index)") {
            try await self.command(MeshCoreCommands.setChannel(wanted), expecting: [.ok],
                                   doing: "save channel \(wanted.index)")
        }
        if saved {
            state.withLock { $0.channels[wanted.index] = wanted }
            noteChange()
            emit(from: { $0.channel = MeshCoreMapping.channel(from: wanted) })
        } else {
            echoChannel(index: channel.index)
        }
    }

    /// Shows a channel slot as the radio really has it, after a refused save.
    private func echoChannel(index: Int32) {
        guard let slot = UInt8(exactly: index), let known = state.withLock({ $0.channels[slot] }) else { return }
        echoLater { $0.channel = MeshCoreMapping.channel(from: known) }
    }

    private func removeContactQuietly(_ nodeNum: UInt32) async {
        await report("remove the contact") { try await self.removeContact(nodeNum) }
    }

    private func setFavouriteQuietly(_ nodeNum: UInt32, isFavourite: Bool) async {
        await report("update the contact") { try await self.setFavourite(nodeNum, isFavourite: isFavourite) }
    }
}
