import Foundation
import MeshtasticProtobufs
import Synchronization

/// Presents a Meshpoint gateway as if it were a Meshtastic radio.
///
/// A Meshpoint speaks a REST + WebSocket dashboard API, not the client API, so
/// this adapter answers the `want_config_id` handshake by synthesizing the same
/// `FromRadio` messages a radio would send, and turns outgoing `ToRadio`
/// packets back into REST calls. Everything above the transport — the session,
/// the store, the whole UI — is unchanged.
public final class MeshpointTransport: MeshTransport, @unchecked Sendable {
    public let address: DeviceAddress
    public let client: MeshpointClient
    /// The history database, when the session shares it. It lets the replay
    /// of the gateway's history recognise what this Mac has already been
    /// given, across launches; without it that knowledge lasts for one run.
    private let store: MeshStore?

    static let expiredSignInMessage = "Your sign-in to the gateway has expired. Sign in again from the Meshpoint tab."

    /// A text message handed to the gateway whose gateway-side id is not yet
    /// known, kept so the gateway's own report of it can be recognised.
    private struct RecentSend {
        var localID: UInt32
        var to: UInt32
        var channel: UInt32
        var text: String
        var at: Date
    }

    private struct State {
        var continuation: AsyncStream<TransportEvent>.Continuation?
        var isClosing = false
        /// Node number of the gateway itself.
        var myNodeNum: UInt32 = 0
        /// True once the first handshake has delivered the gateway's history.
        var hasBootstrapped = false
        /// Display name → node number, for attributing historical broadcasts.
        var namesToNodes: [String: UInt32] = [:]
        /// The LoRa settings last shown to the session, so a save can send
        /// only what the user changed.
        var shownLoRa: Config.LoRaConfig?

        var socketTask: Task<Void, Never>?
        var socket: URLSessionWebSocketTask?
        var socketSession: URLSession?

        /// Gateway packet ids already delivered to the session, or known to
        /// stand for a message it already has.
        var handledMessages: Set<UInt32> = []
        /// Ids of messages already in the history database.
        var storedMessages: Set<UInt32> = []
        var recentSends: [RecentSend] = []

        /// The last `NodeInfo` emitted per node, serialized, to spot changes.
        var nodeSnapshots: [UInt32: Data] = [:]
        var nodePositions: [UInt32: [Int32]] = [:]
        /// Set when the live feed reports something the node list would show.
        var nodesDirty = false
    }

    /// What is remembered about a gateway for as long as the app runs. Each
    /// reconnect builds a new transport, so this cannot live in an instance.
    private struct Memory {
        /// Gateway ids of messages sent from this app.
        var sentMessages: Set<UInt32> = []
        /// Last telemetry emitted per node and kind.
        var telemetry: [String: [String: Double]] = [:]
    }

    private static let memory = Mutex<[String: Memory]>([:])

    private let state = Mutex(State())

    public init(host: String, port: UInt16 = MeshpointClient.defaultPort, store: MeshStore? = nil) {
        self.client = MeshpointClient(host: host, port: port)
        self.address = .meshpoint(host: host, port: port)
        self.store = store
    }

    /// Meshpoint enforces its own 228-byte text limit server-side; this is the
    /// ceiling for a synthesized protobuf, which never goes over the air.
    public var maximumPayloadSize: Int { 4096 }

    public func events() -> AsyncStream<TransportEvent> {
        AsyncStream { continuation in
            state.withLock { $0.continuation = continuation }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.disconnect() }
            }
        }
    }

    private var isClosing: Bool { state.withLock { $0.isClosing } }
    private var memoryKey: String { address.storageKey }
    private var radioID: String { String(state.withLock { $0.myNodeNum }) }

    // MARK: - Lifecycle

    public func connect() async throws {
        state.withLock { $0.isClosing = false }
        emit(.status("Contacting the Meshpoint…"))
        try await client.probe()

        guard await client.hasStoredToken else {
            throw MeshpointError.authenticationRequired
        }
        // Prove the stored token still works before declaring the link up, so an
        // expired session surfaces as a sign-in prompt rather than an empty app.
        emit(.status("Signing in…"))
        _ = try await client.deviceStatus()

        emit(.connected)
        if let warning = await client.keychainWarning {
            emit(.status(warning))
        }
        startSocket()
    }

    public func disconnect() async {
        shutDown(reporting: nil)
    }

    /// Ends the session: stops the live feed, closes its socket and finishes
    /// the event stream. Safe to call more than once and from any task.
    private func shutDown(reporting error: TransportError?) {
        let (stream, task, socket, session) = state.withLock { state in
            let stream = state.isClosing ? nil : state.continuation
            state.isClosing = true
            state.continuation = nil
            defer {
                state.socketTask = nil
                state.socket = nil
                state.socketSession = nil
            }
            return (stream, state.socketTask, state.socket, state.socketSession)
        }
        task?.cancel()
        // Cancelling the Swift task does not interrupt a pending `receive()`;
        // only closing the socket itself does.
        socket?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        stream?.yield(.disconnected(error))
        stream?.finish()
    }

    /// Ends the session over an error from the gateway.
    private func fail(_ error: Error) {
        if case MeshpointError.authenticationRequired = error {
            shutDown(reporting: .openFailed(Self.expiredSignInMessage))
        } else if let error = error as? MeshpointError {
            shutDown(reporting: .openFailed(error.localizedDescription))
        } else {
            shutDown(reporting: .readFailed(error.localizedDescription))
        }
    }

    /// A rejected token ends the session wherever it turns up; the app must
    /// not go on showing "connected" to a gateway that no longer answers it.
    /// Returns true when it did.
    @discardableResult
    private func endIfSignInExpired(_ error: Error) -> Bool {
        guard case MeshpointError.authenticationRequired = error else { return false }
        fail(error)
        return true
    }

    // MARK: - Outbound

    public func send(_ toRadio: Data) async throws {
        guard let message = try? ToRadio(serializedBytes: toRadio),
              let variant = message.payloadVariant else { return }

        switch variant {
        case .wantConfigID(let nonce):
            await bootstrap(nonce: nonce)
        case .packet(let packet):
            await handleOutgoing(packet)
        case .heartbeat, .disconnect:
            break
        default:
            emit(.status("This Meshpoint does not support that request."))
        }
    }

    private func handleOutgoing(_ packet: MeshPacket) async {
        guard case .decoded(let data) = packet.payloadVariant else { return }
        switch data.portnum {
        case .textMessageApp:
            await sendText(packet: packet, data: data)
        case .adminApp:
            await handleAdmin(data: data)
        default:
            emit(.status("A Meshpoint cannot send \(data.portnum.displayName) packets."))
        }
    }

    private func sendText(packet: MeshPacket, data: DataMessage) async {
        let text = String(decoding: data.payload, as: UTF8.self)
        let channel = Int(packet.channel)
        let destination = packet.to == broadcastNodeNum
            ? "broadcast"
            : String(format: "!%08x", packet.to)
        let myNodeNum = state.withLock { state in
            // Noted before the request goes out: the gateway can announce the
            // message on the live feed before its reply to this call arrives.
            let now = Date()
            state.recentSends.removeAll { now.timeIntervalSince($0.at) > 300 }
            state.recentSends.append(RecentSend(localID: packet.id, to: packet.to, channel: packet.channel,
                                                text: text, at: now))
            return state.myNodeNum
        }
        func forgetSend() {
            state.withLock { $0.recentSends.removeAll { $0.localID == packet.id } }
        }

        do {
            let result = try await client.send(text: text, destination: destination,
                                               channel: channel, wantAck: packet.wantAck)
            if result.success {
                // Accepted for transmission, which is all the gateway can say.
                // Nothing here is a delivery acknowledgement, so none is
                // synthesized: the session marks the message sent when this
                // call returns, and that is the truthful state.
                if let gatewayID = MeshpointMapping.nodeNum(from: result.packet_id), gatewayID != 0 {
                    forgetSend()
                    await remember(gatewayID: gatewayID, standsFor: packet.id)
                }
            } else {
                forgetSend()
                emitRouting(requestID: packet.id, error: .noResponse, from: myNodeNum)
                emit(.status(result.error ?? "The Meshpoint could not transmit that message."))
            }
        } catch {
            forgetSend()
            emitRouting(requestID: packet.id, error: .noResponse, from: myNodeNum)
            if !endIfSignInExpired(error) {
                emit(.status(error.localizedDescription))
            }
        }
    }

    /// Maps the admin messages a Meshpoint can actually honour onto its config
    /// endpoints, and says so plainly for the ones it cannot.
    private func handleAdmin(data: DataMessage) async {
        guard let admin = try? AdminMessage(serializedBytes: data.payload),
              let variant = admin.payloadVariant else { return }
        do {
            switch variant {
            case .setOwner(let user):
                try await client.updateIdentity(longName: user.longName.isEmpty ? nil : user.longName,
                                                shortName: user.shortName.isEmpty ? nil : user.shortName)
                emit(.status("Identity updated."))
            case .setConfig(let config):
                guard case .lora(let lora) = config.payloadVariant else {
                    emit(.status("A Meshpoint only accepts LoRa and identity settings."))
                    return
                }
                try await saveLoRa(lora)
            case .beginEditSettings, .commitEditSettings:
                break
            default:
                emit(.status("A Meshpoint does not support that setting."))
            }
        } catch {
            if !endIfSignInExpired(error) {
                emit(.status(error.localizedDescription))
            }
        }
    }

    /// Sends the gateway only the LoRa settings that differ from what it last
    /// reported.
    ///
    /// The form the user edits is filled from the gateway's configuration,
    /// with defaults standing in for anything the gateway did not say. Writing
    /// the whole form back would turn those stand-ins into settings — most
    /// seriously `enabled: false`, which switches the transmitter off.
    private func saveLoRa(_ lora: Config.LoRaConfig) async throws {
        let shown = state.withLock { $0.shownLoRa } ?? Config.LoRaConfig()

        let region = lora.region != shown.region ? MeshpointMapping.regionName(lora.region) : nil
        let presetChanged = lora.usePreset && (!shown.usePreset || lora.modemPreset != shown.modemPreset)
        let preset = presetChanged ? MeshpointMapping.presetName(lora.modemPreset) : nil
        // The dashboard API takes a region and a preset and nothing finer, so
        // a hand-set modem cannot be written.
        let customModemRequested = !lora.usePreset
            && (shown.usePreset || lora.spreadFactor != shown.spreadFactor
                || lora.bandwidth != shown.bandwidth || lora.codingRate != shown.codingRate)

        let enabled = lora.txEnabled != shown.txEnabled ? lora.txEnabled : nil
        let txPower = lora.txPower != shown.txPower && lora.txPower != 0 ? Int(lora.txPower) : nil
        let hopLimit = lora.hopLimit != shown.hopLimit && lora.hopLimit != 0 ? Int(lora.hopLimit) : nil

        let sendsRadio = region != nil || preset != nil
        let sendsTransmit = enabled != nil || txPower != nil || hopLimit != nil

        if sendsRadio {
            try await client.updateRadio(region: region, preset: preset)
        }
        if sendsTransmit {
            try await client.updateTransmit(enabled: enabled, txPowerDBm: txPower, hopLimit: hopLimit,
                                            relayEnabled: nil, routerMode: nil)
        }

        if sendsRadio || sendsTransmit {
            // What the gateway now holds: everything sent, but not the custom
            // modem values it never received.
            var accepted = lora
            if customModemRequested {
                accepted.usePreset = shown.usePreset
                accepted.modemPreset = shown.modemPreset
                accepted.spreadFactor = shown.spreadFactor
                accepted.bandwidth = shown.bandwidth
                accepted.codingRate = shown.codingRate
            }
            state.withLock { $0.shownLoRa = accepted }
        }

        let customNote = "a Meshpoint only accepts a standard modem preset, so the custom spreading factor and bandwidth were not sent."
        switch (sendsRadio || sendsTransmit, customModemRequested) {
        case (true, false):
            emit(.status("Radio settings updated. The Meshpoint may need a restart to apply them."))
        case (true, true):
            emit(.status("Some radio settings were updated, but \(customNote)"))
        case (false, true):
            emit(.status("Not saved: \(customNote)"))
        case (false, false):
            emit(.status("No radio settings were changed."))
        }
    }

    // MARK: - Bootstrap

    /// Answers `want_config_id` with the same sequence a radio would send.
    ///
    /// Each step after the first degrades on its own. A field this adapter
    /// reads wrongly — the dashboard API evolves independently of MeshDash —
    /// should cost that one piece of data, never the whole connection. The
    /// exception is the gateway's own node id: everything is filed under it,
    /// so without it there is no session to have.
    private func bootstrap(nonce: UInt32) async {
        emit(.status("Loading gateway configuration…"))

        let configuration: MeshpointAPI.Configuration
        do {
            configuration = try await client.configuration()
        } catch {
            fail(error)
            return
        }

        guard let myNodeNum = MeshpointMapping.gatewayNodeNum(from: configuration.transmit) else {
            // Carrying on as node 0 would file this gateway's history under a
            // made-up radio and show its transmitter as switched off.
            shutDown(reporting: .openFailed(
                "The gateway's configuration does not include its node id, so MeshDash cannot tell which mesh node it is. Check that the Meshpoint software is up to date."))
            return
        }
        let lora = MeshpointMapping.loRaConfig(from: configuration)
        state.withLock {
            $0.myNodeNum = myNodeNum
            $0.shownLoRa = lora.lora
        }
        await loadHandledMessages()

        // 1. Identity and metadata.
        var info = MyNodeInfo()
        info.myNodeNum = myNodeNum
        emit(from: { $0.myInfo = info })

        var metadata = DeviceMetadata()
        metadata.firmwareVersion = (try? await client.deviceStatus().firmware_version) ?? ""
        metadata.role = .router
        metadata.hasWifi_p = true
        emit(from: { $0.metadata = metadata })

        // 2. LoRa configuration, so the radio page shows real values.
        emit(from: { $0.config = lora })
        emit(from: { $0.moduleConfig = ModuleConfig() })

        // 3. Channels.
        for channel in MeshpointMapping.channels(from: configuration) {
            emit(from: { $0.channel = channel })
        }

        // 4. The gateway itself, then every node it has heard.
        emit(from: { $0.nodeInfo = MeshpointMapping.selfNodeInfo(from: configuration, num: myNodeNum) })

        do {
            try await syncNodes(emitAll: true, announce: true)
        } catch let error as MeshpointError {
            if case .decodingFailed(let detail) = error {
                emit(.status("Could not read the node list: \(detail)"))
            } else {
                fail(error)
                return
            }
        } catch {
            emit(.status("Could not read the node list: \(error.localizedDescription)"))
        }

        // 5. Message history, replayed as packets so conversations populate.
        emit(.status("Loading message history…"))
        guard await replayConversations() else { return }

        // 6. Done — this is what unblocks the session.
        state.withLock { $0.hasBootstrapped = true }
        emit(from: { $0.configCompleteID = nonce })
    }

    /// Fetches the node list and emits what changed since the last time.
    ///
    /// Used for the handshake (`emitAll`, since the session starts empty) and
    /// then to keep up with the mesh while connected.
    private func syncNodes(emitAll: Bool, announce: Bool = false) async throws {
        let nodes = try await client.nodes()
        if announce { emit(.status("Loading \(nodes.count) nodes…")) }
        let myNodeNum = state.withLock { $0.myNodeNum }

        var nameIndex: [String: UInt32] = [:]
        for node in nodes where (node.protocolName ?? "meshtastic") == "meshtastic" {
            guard let nodeInfo = MeshpointMapping.nodeInfo(from: node) else { continue }
            if nodeInfo.num == myNodeNum { continue }
            if let name = node.display_name ?? node.long_name, !name.isEmpty {
                nameIndex[name] = nodeInfo.num
            }
            if let short = node.short_name, !short.isEmpty {
                nameIndex[short] = nodeInfo.num
            }

            let snapshot = try? nodeInfo.serializedData()
            let coordinates = nodeInfo.hasPosition
                ? [nodeInfo.position.latitudeI, nodeInfo.position.longitudeI, nodeInfo.position.altitude]
                : nil
            let (changed, moved) = state.withLock { state in
                let changed = state.nodeSnapshots[nodeInfo.num] != snapshot
                state.nodeSnapshots[nodeInfo.num] = snapshot
                // A move is a change from a position seen earlier, not the
                // first sight of one: `last_heard` advances whether or not
                // the node went anywhere, so the first sighting would add a
                // track point on every connect.
                let previous = state.nodePositions[nodeInfo.num]
                if let coordinates { state.nodePositions[nodeInfo.num] = coordinates }
                return (changed, coordinates != nil && previous != nil && previous != coordinates)
            }
            if emitAll || changed {
                emit(from: { $0.nodeInfo = nodeInfo })
            }
            if moved {
                emit(from: { $0.packet = MeshpointMapping.positionPacket(nodeInfo.position, from: nodeInfo.num) })
            }
            if let telemetry = node.effectiveTelemetry {
                await emitTelemetry(telemetry, from: nodeInfo.num)
            }
        }
        state.withLock { $0.namesToNodes = nameIndex }
    }

    /// Emits a node's latest telemetry unless it is the reading already given.
    ///
    /// The node list repeats each node's last reading for as long as nothing
    /// newer arrives, so emitting it on every fetch would fill the history
    /// with copies of one stale value dated at each reconnect.
    private func emitTelemetry(_ reading: MeshpointAPI.Telemetry, from node: UInt32) async {
        for packet in MeshpointMapping.telemetryPackets(reading, from: node) {
            guard let telemetry = try? Telemetry(serializedBytes: packet.decoded.payload),
                  let sample = TelemetryMetrics.sample(from: telemetry, nodeNum: node,
                                                       fallbackTime: .distantPast) else { continue }
            let key = "\(node)-\(sample.kind.rawValue)"
            let hasOwnTime = telemetry.time != 0
            var signature = sample.metrics
            if hasOwnTime { signature["time"] = Double(telemetry.time) }

            let previous = Self.memory.withLock { $0[memoryKey]?.telemetry[key] }
            if previous == signature { continue }

            var isRepeat = false
            if previous == nil, !hasOwnTime, let store {
                // First sight this run of a reading with no time of its own:
                // the history says whether it has been recorded before.
                let latest = try? await store.telemetry(for: node, kind: sample.kind,
                                                        radioID: radioID, limit: 1).last
                isRepeat = latest.map { Self.sameMetrics($0.metrics, sample.metrics) } ?? false
            }
            Self.memory.withLock { $0[memoryKey, default: Memory()].telemetry[key] = signature }
            if !isRepeat {
                emit(from: { $0.packet = packet })
            }
        }
    }

    private static func sameMetrics(_ left: [String: Double], _ right: [String: Double]) -> Bool {
        guard left.count == right.count else { return false }
        return left.allSatisfy { key, value in
            guard let other = right[key] else { return false }
            return abs(value - other) <= 1e-6 * max(1, abs(value))
        }
    }

    // MARK: - Message history

    /// Loads what is already known about this gateway's messages, so the
    /// replay below delivers only what is new.
    private func loadHandledMessages() async {
        var handled = Self.memory.withLock { $0[memoryKey]?.sentMessages } ?? []
        var stored: Set<UInt32> = []
        if let store {
            let radioID = radioID
            handled.formUnion(((try? await store.meshpointMessageIDs(radioID: radioID)) ?? [:]).keys)
            stored = (try? await store.messageIDs(radioID: radioID)) ?? []
        }
        state.withLock {
            $0.handledMessages.formUnion(handled)
            $0.storedMessages = stored
        }
    }

    /// Notes that a gateway packet id stands for a message stored here under
    /// `localID`, so the gateway's own copy is never added beside it.
    private func remember(gatewayID: UInt32, standsFor localID: UInt32) async {
        state.withLock { _ = $0.handledMessages.insert(gatewayID) }
        Self.memory.withLock { _ = $0[memoryKey, default: Memory()].sentMessages.insert(gatewayID) }
        try? await store?.recordMeshpointMessages([(gatewayID, localID)], radioID: radioID)
    }

    /// Decides whether a message from the gateway is new to the session.
    ///
    /// The gateway replays its whole history on every connect and reports
    /// messages sent from here under ids of its own, so the same message can
    /// arrive many times and under two ids. It is delivered once: not again
    /// after it has been delivered, stored, or — for a "sent" row — matched to
    /// the message the user actually sent. That also keeps a conversation the
    /// user deleted here from coming back unread.
    ///
    /// Pairs to persist accumulate in `pending`; the caller flushes them.
    private func isNew(_ packet: MeshPacket, pending: inout [(gatewayID: UInt32, localID: UInt32)]) async -> Bool {
        let text = String(decoding: packet.decoded.payload, as: UTF8.self)
        let time = packet.rxTime > 0 ? Date(timeIntervalSince1970: TimeInterval(packet.rxTime)) : Date()

        enum Claim { case seen, stored, sentJustNow(UInt32), unknown(isOutgoing: Bool) }
        let claim: Claim = state.withLock { state in
            // Claiming and checking in one step keeps two replays running at
            // once from both delivering the same message.
            guard state.handledMessages.insert(packet.id).inserted else { return .seen }
            if state.storedMessages.contains(packet.id) { return .stored }
            guard packet.from == state.myNodeNum else { return .unknown(isOutgoing: false) }
            if let index = state.recentSends.firstIndex(where: {
                $0.to == packet.to && $0.channel == packet.channel && $0.text == text
                    && abs($0.at.timeIntervalSince(time)) <= 120
            }) {
                return .sentJustNow(state.recentSends.remove(at: index).localID)
            }
            return .unknown(isOutgoing: true)
        }

        switch claim {
        case .seen:
            return false
        case .stored:
            pending.append((packet.id, packet.id))
            return false
        case .sentJustNow(let localID):
            Self.memory.withLock { _ = $0[memoryKey, default: Memory()].sentMessages.insert(packet.id) }
            pending.append((packet.id, localID))
            return false
        case .unknown(let isOutgoing):
            if isOutgoing, let store {
                // The lookup excludes messages already tied to a gateway id,
                // so those pairs have to be on disk first.
                await flush(&pending)
                let conversation: ConversationKey = packet.to == broadcastNodeNum
                    ? .channel(Int(packet.channel)) : .direct(packet.to)
                if let localID = try? await store.unmatchedOutgoingMessageID(
                    in: conversation, text: text, near: time, radioID: radioID) {
                    pending.append((packet.id, localID))
                    return false
                }
            }
            pending.append((packet.id, packet.id))
            return true
        }
    }

    private func flush(_ pending: inout [(gatewayID: UInt32, localID: UInt32)]) async {
        guard !pending.isEmpty else { return }
        try? await store?.recordMeshpointMessages(pending, radioID: radioID)
        pending.removeAll()
    }

    /// Replays the gateway's stored conversations. Returns false when the
    /// session was ended because the sign-in is no longer accepted.
    private func replayConversations() async -> Bool {
        let (myNodeNum, names) = state.withLock { ($0.myNodeNum, $0.namesToNodes) }
        let conversations: [MeshpointAPI.Conversation]
        do {
            conversations = try await client.conversations()
        } catch {
            if endIfSignInExpired(error) { return false }
            emit(.status("Could not read the message history: \(error.localizedDescription)"))
            return true
        }

        var unreadable = 0
        var pending: [(gatewayID: UInt32, localID: UInt32)] = []
        for conversation in conversations {
            guard (conversation.protocolName ?? "meshtastic") == "meshtastic" else { continue }
            let messages: [MeshpointAPI.Message]
            do {
                messages = try await client.messages(in: conversation.node_id)
            } catch {
                if endIfSignInExpired(error) { return false }
                unreadable += 1
                continue
            }
            for message in messages {
                guard let packet = MeshpointMapping.messagePacket(message,
                                                                  conversationID: conversation.node_id,
                                                                  myNodeNum: myNodeNum,
                                                                  names: names,
                                                                  sourceID: nil) else { continue }
                if await isNew(packet, pending: &pending) {
                    emit(from: { $0.packet = packet })
                }
            }
            await flush(&pending)
        }
        if unreadable > 0 {
            emit(.status(unreadable == 1
                ? "One conversation could not be read from the gateway."
                : "\(unreadable) conversations could not be read from the gateway."))
        }
        return true
    }

    // MARK: - Live stream

    private enum SocketOutcome {
        /// The feed connected and later ended.
        case opened
        /// The feed could not be established.
        case failed
    }

    private func startSocket() {
        let task = Task { [weak self] in
            // Reconnect the feed on its own; a dropped websocket should not tear
            // down the whole session when REST still works.
            var backoff: UInt64 = 1
            while !Task.isCancelled {
                guard let outcome = await self?.runSocket() else { return }
                guard await self?.confirmSignIn() == true, !Task.isCancelled else { return }
                // A feed that did connect earns a prompt first retry; the
                // delay only grows across consecutive failures.
                if outcome == .opened { backoff = 1 }
                try? await Task.sleep(for: .seconds(backoff))
                backoff = min(backoff * 2, 30)
            }
        }
        let previous = state.withLock { state -> Task<Void, Never>? in
            defer { state.socketTask = task }
            return state.socketTask
        }
        previous?.cancel()
    }

    /// After the feed ends, asks the gateway whether the token is still good.
    /// A revoked token closes the socket like any other failure, and retrying
    /// it forever would leave the app "connected" to nothing. Returns false
    /// when the session is over.
    private func confirmSignIn() async -> Bool {
        if isClosing { return false }
        do {
            _ = try await client.deviceStatus()
        } catch {
            if endIfSignInExpired(error) { return false }
            // Unreachable or erroring: that is what the retry loop is for.
        }
        return !isClosing
    }

    /// Runs one websocket connection to completion. Nil when the session is
    /// closing and there is nothing to retry.
    private func runSocket() async -> SocketOutcome? {
        guard let token = await client.currentToken() else {
            fail(MeshpointError.authenticationRequired)
            return nil
        }
        let request = client.socketRequest(token: token)
        let created: URLSessionWebSocketTask? = state.withLock { state in
            guard !state.isClosing else { return nil }
            // One session for every reconnect; it is invalidated on shutdown.
            let session = state.socketSession ?? URLSession(configuration: .ephemeral)
            state.socketSession = session
            let socket = session.webSocketTask(with: request)
            // Held so that shutting down can close it from outside this task.
            state.socket = socket
            return socket
        }
        guard let socket = created else { return nil }
        socket.resume()
        defer {
            socket.cancel(with: .goingAway, reason: nil)
            state.withLock { if $0.socket === socket { $0.socket = nil } }
        }

        // A pong is the first proof the handshake went through.
        guard await Self.ping(socket) else { return isClosing ? nil : .failed }

        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.receive(from: socket) }
            group.addTask { await self.keepAlive(socket) }
            group.addTask { await self.keepNodesCurrent() }
            // Whichever ends first — the feed closing, or a ping going
            // unanswered — takes the others with it.
            await group.next()
            group.cancelAll()
            socket.cancel(with: .goingAway, reason: nil)
        }
        return isClosing ? nil : .opened
    }

    private func receive(from socket: URLSessionWebSocketTask) async {
        while !Task.isCancelled, !isClosing {
            guard let message = try? await socket.receive() else { return }
            switch message {
            case .string(let value): await handleSocket(text: value)
            case .data(let value): await handleSocket(text: String(decoding: value, as: UTF8.self))
            @unknown default: continue
            }
        }
    }

    /// Pings every 30 seconds. A connection whose other end has gone away
    /// without closing never fails a `receive()`; an unanswered ping is the
    /// only sign, and closing the socket hands over to the reconnect loop.
    private func keepAlive(_ socket: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: .seconds(30))) != nil else { return }
            if await !Self.ping(socket) {
                socket.cancel(with: .abnormalClosure, reason: nil)
                return
            }
        }
    }

    /// Sends one ping and waits up to ten seconds for the pong.
    private static func ping(_ socket: URLSessionWebSocketTask) async -> Bool {
        await withCheckedContinuation { continuation in
            // The pong handler and the timeout race; only the first counts.
            let waiter = Mutex<CheckedContinuation<Bool, Never>?>(continuation)
            let box = PingWaiter(waiter)
            socket.sendPing { error in box.finish(error == nil) }
            Task {
                try? await Task.sleep(for: .seconds(10))
                box.finish(false)
            }
        }
    }

    private final class PingWaiter: Sendable {
        private let continuation: Mutex<CheckedContinuation<Bool, Never>?>

        init(_ continuation: consuming Mutex<CheckedContinuation<Bool, Never>?>) {
            self.continuation = continuation
        }

        func finish(_ answered: Bool) {
            let waiting = continuation.withLock { waiting -> CheckedContinuation<Bool, Never>? in
                defer { waiting = nil }
                return waiting
            }
            waiting?.resume(returning: answered)
        }
    }

    /// Keeps nodes, positions and telemetry current while the feed is up.
    ///
    /// The feed's `packet` events are summaries for the dashboard's log, and
    /// their payloads are not a contract this adapter can decode node data
    /// from. The node list is: it is re-read every minute, sooner when the
    /// feed shows node activity, and only what changed is passed on. On a
    /// reconnect it first collects whatever arrived while the feed was down.
    private func keepNodesCurrent() async {
        if state.withLock({ $0.hasBootstrapped }) {
            guard await refreshNodes(), await replayConversations() else { return }
        }
        var elapsed = 0
        while !Task.isCancelled {
            guard (try? await Task.sleep(for: .seconds(10))) != nil else { return }
            elapsed += 10
            let (ready, dirty) = state.withLock { state in
                defer { if state.hasBootstrapped { state.nodesDirty = false } }
                return (state.hasBootstrapped, state.nodesDirty)
            }
            guard ready, dirty || elapsed >= 60 else { continue }
            elapsed = 0
            guard await refreshNodes() else { return }
        }
    }

    /// Returns false when the session was ended over an expired sign-in.
    private func refreshNodes() async -> Bool {
        do {
            try await syncNodes(emitAll: false)
        } catch {
            if endIfSignInExpired(error) { return false }
            // A failed refresh is retried on the next tick.
        }
        return true
    }

    private func handleSocket(text: String) async {
        guard let envelope = try? JSONDecoder().decode(MeshpointAPI.SocketEnvelope.self, from: Data(text.utf8)),
              let payload = envelope.data else { return }

        switch envelope.type {
        case "message_received":
            let (myNodeNum, names) = state.withLock { ($0.myNodeNum, $0.namesToNodes) }
            guard let packet = MeshpointMapping.messagePacket(fromSocket: payload,
                                                             myNodeNum: myNodeNum,
                                                             names: names) else { return }
            var pending: [(gatewayID: UInt32, localID: UInt32)] = []
            let deliver = await isNew(packet, pending: &pending)
            await flush(&pending)
            if deliver {
                emit(from: { $0.packet = packet })
            }
        case "packet":
            // Raw packet feed — surfaced in Diagnostics rather than as a message.
            if let summary = MeshpointMapping.packetLogLine(payload) {
                emit(.deviceLog(summary))
            }
            noteNodeActivity(payload)
        case "noise_floor":
            if let value = MeshpointMapping.int(clamping: payload["noise_floor"]?.doubleValue
                                                    ?? payload["value"]?.doubleValue) {
                emit(.deviceLog("Noise floor: \(value) dBm\n"))
            }
        default:
            break
        }
    }

    /// Flags the node list for an early refresh when a packet is of a kind
    /// that changes it, or comes from a node not seen before.
    private func noteNodeActivity(_ payload: MeshpointAPI.JSONValue) {
        let type = (payload["packet_type"]?.stringValue ?? payload["type"]?.stringValue ?? "").lowercased()
        let changesNodeList = ["node", "position", "telemetry"].contains { type.contains($0) }
        let source = MeshpointMapping.nodeNum(from: payload["source_id"]?.stringValue)
        state.withLock { state in
            let isNewNode = source.map { $0 != state.myNodeNum && state.nodeSnapshots[$0] == nil } ?? false
            if changesNodeList || isNewNode { state.nodesDirty = true }
        }
    }

    // MARK: - Emission helpers

    private func emit(_ event: TransportEvent) {
        state.withLock { $0.continuation }?.yield(event)
    }

    /// Builds a `FromRadio`, serializes it, and pushes it as a transport payload.
    private func emit(from build: (inout FromRadio) -> Void) {
        var message = FromRadio()
        build(&message)
        guard let data = try? message.serializedData() else { return }
        emit(.payload(data))
    }

    /// Synthesizes the routing ACK that a radio would produce for a sent packet.
    private func emitRouting(requestID: UInt32, error: Routing.Error, from node: UInt32) {
        var routing = Routing()
        routing.errorReason = error

        var data = DataMessage()
        data.portnum = .routingApp
        data.requestID = requestID
        data.payload = (try? routing.serializedData()) ?? Data()

        var packet = MeshPacket()
        packet.id = MeshRadio.makePacketID()
        packet.from = node
        packet.to = node
        packet.decoded = data
        emit(from: { $0.packet = packet })
    }
}
