import Foundation
import MeshtasticProtobufs
import Synchronization

/// Presents a MeshCore companion radio as if it were a Meshtastic radio.
///
/// MeshCore is a different mesh protocol with its own command set, so this
/// adapter answers the `want_config_id` handshake by synthesizing the same
/// `FromRadio` messages a Meshtastic radio would send, and turns outgoing
/// `ToRadio` packets into MeshCore commands. Everything above the transport —
/// the session, the store, the UI — is unchanged.
///
/// What MeshCore has and Meshtastic does not (contact types, logging in to a
/// repeater, adverts, statistics) is offered as methods on this class; see
/// `MeshCoreTransport+Operations.swift`.
///
/// How the work is divided, since the radio answers one request at a time:
/// - `MeshCoreCommandQueue` sends requests strictly one after another.
/// - One task reads frames from the link. It hands replies to the queue and
///   deals with pushes itself, without ever waiting on a request.
/// - One worker task runs, in order, the jobs that pushes start and that
///   need requests of their own: the handshake, collecting waiting messages,
///   re-reading a contact.
/// - Packets the app sends are handled in the caller's own task.
public final class MeshCoreTransport: MeshTransport, Sendable {
    public let address: DeviceAddress
    let link: any MeshCoreLink
    let timings: MeshCoreTimings
    let queue: MeshCoreCommandQueue

    static let notMeshCoreMessage =
        "The device did not answer as a MeshCore radio. If it runs Meshtastic, choose Meshtastic instead."

    /// The `auth` field of a trace request. The notes do not say what it
    /// carries, so it is sent as zero.
    static let traceAuthCode: UInt32 = 0

    /// Work that needs requests of its own and must happen in order.
    enum Job: Sendable {
        case handshake(nonce: UInt32)
        case collectMessages
        case refreshContact(key: Data)
        case reloadContacts
        case readBattery
    }

    /// A push somebody may be waiting for.
    enum WaitKey: Hashable, Sendable {
        case acknowledgement(Data)
        case login(prefix: Data)
        case status(prefix: Data)
        case telemetry(prefix: Data)
        case pathDiscovery(prefix: Data)
        case trace(tag: UInt32)
    }

    struct Waiter {
        var keys: Set<WaitKey>
        var continuation: CheckedContinuation<Data?, Never>
    }

    struct State {
        var continuation: AsyncStream<TransportEvent>.Continuation?
        var isClosing = false
        var pumpTask: Task<Void, Never>?
        var workerTask: Task<Void, Never>?
        var batteryTask: Task<Void, Never>?
        var jobs: AsyncStream<Job>.Continuation?
        /// True while a `collectMessages` job is waiting its turn, so a burst
        /// of MSG_WAITING pushes starts one collection, not many.
        var isCollectionQueued = false

        var myNodeNum: UInt32 = 0
        var deviceInfo: MeshCoreDeviceInfo?
        var selfInfo: MeshCoreSelfInfo?
        /// Every contact the radio holds, by public key.
        var contacts: [Data: MeshCoreContact] = [:]
        /// Six-byte key prefix → key, to find who sent a message.
        var keyByPrefix: [Data: Data] = [:]
        /// Node number → key, to find who a packet is for.
        var keyByNode: [UInt32: Data] = [:]
        /// Contacts already reported as sharing a node number with another.
        var reportedCollisions: Set<Data> = []
        /// Nodes heard but not added to the radio's contacts.
        var discovered: [Data: MeshCoreContact] = [:]
        var channels: [UInt8: MeshCoreChannel] = [:]
        /// How many channel slots the radio answered for.
        var channelCount = 0
        var didAnnounceUnknownSender = false

        var revision: UInt64 = 0
        var observers: [UUID: AsyncStream<UInt64>.Continuation] = [:]

        var waiters: [UInt64: Waiter] = [:]
        var nextWaiterID: UInt64 = 0
        /// Pushes that arrived before anyone asked for them.
        var unclaimed: [(key: WaitKey, frame: Data, at: ContinuousClock.Instant)] = []
    }

    let state = Mutex(State())

    public init(address: DeviceAddress, link: any MeshCoreLink, timings: MeshCoreTimings = MeshCoreTimings()) {
        self.address = address
        self.link = link
        self.timings = timings
        self.queue = MeshCoreCommandQueue { [link] frame in try await link.send(frame) }
    }

    /// Builds the link that suits the address: serial, network or Bluetooth.
    public convenience init(address: DeviceAddress) {
        let link: any MeshCoreLink
        switch address {
        case .meshCoreSerial(let path): link = MeshCoreSerialLink(path: path)
        case .meshCoreTCP(let host, let port): link = MeshCoreTCPLink(host: host, port: port)
        case .meshCoreBluetooth(let uuid): link = MeshCoreBLELink(peripheralID: uuid)
        case .serial, .tcp, .bluetooth, .meshpoint: link = NoMeshCoreLink()
        }
        self.init(address: address, link: link)
    }

    /// The protobufs exchanged with the session never go over the air; this
    /// is only the ceiling for one of them.
    public var maximumPayloadSize: Int { 4096 }

    public func events() -> AsyncStream<TransportEvent> {
        AsyncStream { continuation in
            state.withLock { $0.continuation = continuation }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.disconnect() }
            }
        }
    }

    var isClosing: Bool { state.withLock { $0.isClosing } }
    var myNodeNum: UInt32 { state.withLock { $0.myNodeNum } }

    // MARK: - Lifecycle

    public func connect() async throws {
        let linkEvents = link.frames()
        try await link.connect()

        let (jobStream, jobs) = AsyncStream<Job>.makeStream(bufferingPolicy: .unbounded)
        let worker = Task { [weak self] in
            for await job in jobStream {
                guard let self, !self.isClosing else { return }
                await self.run(job)
            }
        }
        let pump = Task { [weak self] in
            for await event in linkEvents {
                guard let self else { return }
                await self.handle(event)
            }
        }
        state.withLock {
            $0.isClosing = false
            $0.jobs = jobs
            $0.workerTask = worker
            $0.pumpTask = pump
        }
        emit(.connected)
    }

    public func disconnect() async {
        await shutDown(reporting: nil)
    }

    /// Ends the session: stops the tasks, fails whatever is waiting, closes
    /// the link and finishes the event stream. Safe to call more than once
    /// and from any task.
    func shutDown(reporting error: TransportError?) async {
        let old: State? = state.withLock { state in
            guard !state.isClosing else { return nil }
            state.isClosing = true
            let old = state
            state.continuation = nil
            state.jobs = nil
            state.pumpTask = nil
            state.workerTask = nil
            state.batteryTask = nil
            state.waiters = [:]
            state.unclaimed = []
            state.observers = [:]
            return old
        }
        guard let old else { return }

        old.continuation?.yield(.disconnected(error))
        old.continuation?.finish()
        old.jobs?.finish()
        old.batteryTask?.cancel()
        old.workerTask?.cancel()
        for waiter in old.waiters.values { waiter.continuation.resume(returning: nil) }
        for observer in old.observers.values { observer.finish() }
        await queue.close()
        await link.disconnect()
        old.pumpTask?.cancel()
    }

    private func handle(_ event: MeshCoreLinkEvent) async {
        switch event {
        case .frame(let frame):
            guard !frame.isEmpty else { return }
            if MeshCoreProtocol.isPush(frame) {
                handlePush(frame)
            } else if await !queue.deliver(frame) {
                handleUnrequested(frame)
            }
        case .status(let text):
            emit(.status(text))
        case .closed(let error):
            await shutDown(reporting: error)
        }
    }

    /// A reply nobody was waiting for. A message is still a message; anything
    /// else is noted and dropped.
    private func handleUnrequested(_ frame: Data) {
        if MeshCoreIncomingMessage(frame: frame) != nil {
            deliver(messageFrame: frame)
        } else {
            emit(.deviceLog("MeshCore: unrequested reply, code \(frame.first ?? 0), \(frame.count) bytes\n"))
        }
    }

    func enqueue(_ job: Job) {
        state.withLock { $0.jobs }?.yield(job)
    }

    private func run(_ job: Job) async {
        switch job {
        case .handshake(let nonce):
            await handshake(nonce: nonce)
        case .collectMessages:
            state.withLock { $0.isCollectionQueued = false }
            await collectMessages()
        case .refreshContact(let key):
            await refreshContact(key: key)
        case .reloadContacts:
            do {
                try await loadContacts(emitAll: false)
            } catch {
                emit(.status("Could not read the contact list: \(error.localizedDescription)"))
            }
        case .readBattery:
            await readBattery()
        }
    }

    // MARK: - Requests

    /// Sends one request and returns its reply.
    ///
    /// `expecting` lists the reply codes that answer it. ERR always ends the
    /// wait and is thrown as `MeshCoreError.refused`, unless ERR is itself
    /// listed. `doing` finishes the sentence "Could not …" in error messages.
    @discardableResult
    func command(_ frame: Data, expecting: Set<MeshCoreReply>, doing: String,
                 timeout: Duration? = nil) async throws -> Data {
        guard frame.count <= MeshCoreProtocol.maxSendFrame else {
            throw MeshCoreError.invalid("Could not \(doing): it is too long for the radio to take.")
        }
        let codes = Set(expecting.map(\.rawValue))
        let reply = try await exchange(frame, doing: doing, timeout: timeout ?? timings.requestTimeout) { reply in
            guard let code = reply.first else { return .unrelated }
            return code == MeshCoreReply.error.rawValue || codes.contains(code) ? .done : .unrelated
        }
        if reply.first == MeshCoreReply.error.rawValue, !expecting.contains(.error) {
            throw MeshCoreError.refused(MeshCoreProtocol.errorCode(of: reply), doing)
        }
        return reply
    }

    /// Runs a request through the queue and returns the last frame of its
    /// answer, with the queue's failures put in plain words.
    private func exchange(_ frame: Data, doing: String, timeout: Duration,
                          accept: @escaping @Sendable (Data) -> MeshCoreCommandQueue.Step) async throws -> Data {
        do {
            let frames = try await queue.request(frame, timeout: timeout, accept: accept)
            guard let last = frames.last else { throw MeshCoreError.unexpectedReply(doing) }
            return last
        } catch MeshCoreCommandQueue.Failure.timedOut {
            throw MeshCoreError.timedOut(doing)
        } catch MeshCoreCommandQueue.Failure.closed {
            throw MeshCoreError.notConnected
        } catch let error as TransportError {
            // The link could not write the request.
            throw MeshCoreError.invalid("Could not \(doing): \(error.localizedDescription)")
        }
    }

    /// Sends a frame the radio does not answer.
    func post(_ frame: Data, doing: String) async throws {
        do {
            try await queue.post(frame)
        } catch MeshCoreCommandQueue.Failure.closed {
            throw MeshCoreError.notConnected
        } catch let error as TransportError {
            throw MeshCoreError.invalid("Could not \(doing): \(error.localizedDescription)")
        }
    }

    // MARK: - Waiting for pushes

    /// How long to wait for the push that follows a SENT reply.
    func wait(after sent: MeshCoreSent) -> Duration {
        let suggested: Duration = sent.suggestedTimeoutMilliseconds == 0
            ? timings.fallbackAcknowledgementTimeout
            : .milliseconds(Int(sent.suggestedTimeoutMilliseconds))
        return suggested * timings.acknowledgementScale
    }

    /// Waits for a push matching any of `keys`. Nil when none comes in time
    /// or the link ends.
    func waitForPush(_ keys: [WaitKey], timeout: Duration) async -> Data? {
        let lifetime = timings.unclaimedPushLifetime
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            enum Outcome { case found(Data), closed, waiting(UInt64) }
            let outcome: Outcome = state.withLock { state in
                if state.isClosing { return .closed }
                // The push may have beaten the request that expects it.
                let now = ContinuousClock.now
                state.unclaimed.removeAll { now - $0.at > lifetime }
                if let index = state.unclaimed.firstIndex(where: { keys.contains($0.key) }) {
                    return .found(state.unclaimed.remove(at: index).frame)
                }
                state.nextWaiterID += 1
                state.waiters[state.nextWaiterID] = Waiter(keys: Set(keys), continuation: continuation)
                return .waiting(state.nextWaiterID)
            }
            switch outcome {
            case .found(let frame):
                continuation.resume(returning: frame)
            case .closed:
                continuation.resume(returning: nil)
            case .waiting(let id):
                Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    let waiter = self?.state.withLock { $0.waiters.removeValue(forKey: id) }
                    waiter?.continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Hands a push to whoever waits for it, or keeps it briefly for a
    /// request that is about to ask.
    private func resolve(_ key: WaitKey, with frame: Data) {
        let waiter: Waiter? = state.withLock { state in
            if let id = state.waiters.first(where: { $0.value.keys.contains(key) })?.key {
                return state.waiters.removeValue(forKey: id)
            }
            state.unclaimed.append((key, frame, .now))
            if state.unclaimed.count > 16 { state.unclaimed.removeFirst(state.unclaimed.count - 16) }
            return nil
        }
        waiter?.continuation.resume(returning: frame)
    }

    // MARK: - Handshake

    /// Answers `want_config_id` with the sequence a Meshtastic radio would send.
    ///
    /// The two opening requests decide whether this is a MeshCore radio at
    /// all. After them each step stands on its own: one that fails costs that
    /// piece of data and a status line, not the connection.
    private func handshake(nonce: UInt32) async {
        emit(.status("Asking the radio who it is…"))
        let device: MeshCoreDeviceInfo?
        let me: MeshCoreSelfInfo
        do {
            // ERR is accepted here: firmware too old for the query still
            // answers APP_START.
            let deviceReply = try await command(MeshCoreCommands.deviceQuery(), expecting: [.deviceInfo, .error],
                                                doing: "identify the radio", timeout: timings.handshakeTimeout)
            device = MeshCoreDeviceInfo(frame: deviceReply)
            let selfReply = try await command(MeshCoreCommands.appStart(), expecting: [.selfInfo],
                                              doing: "identify the radio", timeout: timings.handshakeTimeout)
            guard let info = MeshCoreSelfInfo(frame: selfReply) else {
                throw MeshCoreError.unexpectedReply("identify the radio")
            }
            me = info
        } catch {
            // A link that has already ended has reported its own reason.
            await shutDown(reporting: .openFailed(Self.notMeshCoreMessage))
            return
        }

        let myNodeNum = MeshCoreProtocol.nodeNum(forKey: me.publicKey)
        guard MeshCoreMapping.isUsableNodeNum(myNodeNum) else {
            await shutDown(reporting: .openFailed(
                "The radio's public key cannot be used as a node number. Its identity may need to be regenerated."))
            return
        }
        state.withLock { state in
            state.myNodeNum = myNodeNum
            state.deviceInfo = device
            state.selfInfo = me
            state.contacts = [:]
            state.keyByPrefix = [:]
            state.keyByNode = [:]
            state.reportedCollisions = []
            state.channels = [:]
            state.channelCount = 0
            state.didAnnounceUnknownSender = false
        }
        noteChange()

        // 1. Identity. Sent before the slow steps, so the session knows which
        // radio this is and sees progress while the contacts arrive.
        var info = MyNodeInfo()
        info.myNodeNum = myNodeNum
        emit(from: { $0.myInfo = info })
        emit(from: { $0.metadata = MeshCoreMapping.metadata(device: device) })
        emit(from: { $0.nodeInfo = MeshCoreMapping.selfNodeInfo(me, num: myNodeNum, now: Self.now()) })

        // 2. The clock. A radio without GPS knows the time only from its apps.
        await setClockIfBehind()

        // 3. Contacts, each passed on as a node as it arrives.
        emit(.status("Loading contacts…"))
        do {
            try await loadContacts(emitAll: true)
        } catch {
            if isClosing { return }
            emit(.status("Could not read the contact list: \(error.localizedDescription)"))
        }

        // 4. Settings.
        for config in MeshCoreMapping.configs(selfInfo: me, device: device) {
            emit(from: { $0.config = config })
        }

        // 5. Channels.
        await loadChannels(limit: device?.maxChannels)
        if isClosing { return }

        // 6. Done — this is what unblocks the session.
        emit(from: { $0.configCompleteID = nonce })

        // 7. Whatever the radio received while no app was attached.
        await collectMessages()
        await readBattery()
        startBatteryTimer()
    }

    static func now() -> UInt32 {
        UInt32(clamping: Int(Date().timeIntervalSince1970))
    }

    private func setClockIfBehind() async {
        do {
            let reply = try await command(MeshCoreCommands.getDeviceTime(), expecting: [.currentTime],
                                          doing: "read the radio's clock")
            let now = Self.now()
            if let radioTime = MeshCoreProtocol.currentTime(reply), radioTime < now {
                // The radio refuses a time earlier than its own, which is why
                // it is only ever moved forward.
                try await command(MeshCoreCommands.setDeviceTime(now), expecting: [.ok],
                                  doing: "set the radio's clock")
            }
        } catch {
            if !isClosing { emit(.status("The radio's clock was not set: \(error.localizedDescription)")) }
        }
    }

    /// Reads the whole contact table. Each contact is filed, and passed on as
    /// a node when it is new or changed (or always, with `emitAll`).
    func loadContacts(emitAll: Bool) async throws {
        let doing = "read the contact list"
        let last = try await exchange(MeshCoreCommands.getContacts(), doing: doing,
                                      timeout: timings.contactsTimeout) { [weak self] reply in
            switch reply.first {
            case MeshCoreReply.contactsStart.rawValue:
                return .more
            case MeshCoreReply.contact.rawValue:
                if let contact = MeshCoreContact(frame: reply) {
                    self?.file(contact, alwaysEmit: emitAll, reportMove: !emitAll)
                }
                return .more
            case MeshCoreReply.endOfContacts.rawValue, MeshCoreReply.error.rawValue:
                return .done
            default:
                return .unrelated
            }
        }
        if last.first == MeshCoreReply.error.rawValue {
            throw MeshCoreError.refused(MeshCoreProtocol.errorCode(of: last), doing)
        }
    }

    /// Reads channel slots from 0 up. Stops at the radio's count, at eight
    /// (all the session has room for), or at the first slot the radio says
    /// does not exist.
    private func loadChannels(limit: Int?) async {
        let count = min(limit ?? 8, 8)
        var read = 0
        for index in 0..<count {
            do {
                let reply = try await command(MeshCoreCommands.getChannel(index: UInt8(index)),
                                              expecting: [.channelInfo], doing: "read channel \(index)")
                guard let channel = MeshCoreChannel(frame: reply), channel.index == UInt8(index) else { continue }
                state.withLock { $0.channels[channel.index] = channel }
                emit(from: { $0.channel = MeshCoreMapping.channel(from: channel) })
                read = index + 1
            } catch MeshCoreError.refused(.notFound, _) {
                break
            } catch {
                if isClosing { return }
                emit(.status("Could not read channel \(index): \(error.localizedDescription)"))
                break
            }
        }
        state.withLock { $0.channelCount = read }
        noteChange()
        if read == 0 {
            // The session needs a primary channel to file broadcasts under.
            var channel = Channel()
            channel.index = 0
            channel.role = .primary
            emit(from: { $0.channel = channel })
        }
    }

    // MARK: - Contacts

    /// Files a contact in the tables and passes it on as a node.
    ///
    /// The node number is the first four bytes of the key. If two contacts
    /// share one, the first keeps it and the other is reported once.
    @discardableResult
    func file(_ contact: MeshCoreContact, alwaysEmit: Bool, reportMove: Bool) -> UInt32? {
        enum Outcome { case filed(previous: MeshCoreContact?), collision(with: String?, isNew: Bool) }
        let num = contact.nodeNum
        let key = contact.publicKey
        let outcome: Outcome = state.withLock { state in
            let previous = state.contacts[key]
            state.contacts[key] = contact
            state.discovered[key] = nil
            if state.keyByPrefix[contact.prefix] == nil { state.keyByPrefix[contact.prefix] = key }

            let owner = state.keyByNode[num]
            let isFree = MeshCoreMapping.isUsableNodeNum(num) && num != state.myNodeNum
                && (owner == nil || owner == key)
            guard isFree else {
                let holder = num == state.myNodeNum ? state.selfInfo?.name : owner.flatMap { state.contacts[$0]?.name }
                return .collision(with: holder, isNew: state.reportedCollisions.insert(key).inserted)
            }
            state.keyByNode[num] = key
            return .filed(previous: previous)
        }
        noteChange()

        switch outcome {
        case .collision(let holder, let isNew):
            if isNew {
                emit(.status("The contact “\(contact.name)” has the same node number, \(MeshCoreMapping.nodeID(num)), as \(holder.map { "“\($0)”" } ?? "another node"), so it is not shown as a node of its own."))
            }
            return nil
        case .filed(let previous):
            if alwaysEmit || previous != contact {
                emit(from: { $0.nodeInfo = MeshCoreMapping.nodeInfo(for: contact, num: num) })
            }
            if reportMove, let previous,
               previous.latitudeE6 != contact.latitudeE6 || previous.longitudeE6 != contact.longitudeE6,
               let position = MeshCoreMapping.position(latitudeE6: contact.latitudeE6,
                                                       longitudeE6: contact.longitudeE6,
                                                       time: contact.lastAdvert) {
                emit(from: { $0.packet = MeshCoreMapping.positionPacket(position, from: num) })
            }
            return num
        }
    }

    /// Removes a contact from every table.
    func forget(key: Data) {
        state.withLock { state in
            guard let contact = state.contacts.removeValue(forKey: key) else { return }
            if state.keyByPrefix[contact.prefix] == key { state.keyByPrefix[contact.prefix] = nil }
            if state.keyByNode[contact.nodeNum] == key { state.keyByNode[contact.nodeNum] = nil }
            state.reportedCollisions.remove(key)
        }
        noteChange()
    }

    /// Asks the radio for one contact again, after it advertised or its route changed.
    private func refreshContact(key: Data) async {
        do {
            let reply = try await command(MeshCoreCommands.getContactByKey(key), expecting: [.contact],
                                          doing: "read a contact")
            if let contact = MeshCoreContact(frame: reply) {
                file(contact, alwaysEmit: false, reportMove: true)
            }
        } catch {
            // Not found means it has gone again; nothing to update either way.
        }
    }

    /// The contact filed under a node number.
    func contactRecord(for nodeNum: UInt32) -> MeshCoreContact? {
        state.withLock { state in state.keyByNode[nodeNum].flatMap { state.contacts[$0] } }
    }

    func requireContact(_ nodeNum: UInt32) throws -> MeshCoreContact {
        guard let contact = contactRecord(for: nodeNum) else { throw MeshCoreError.unknownContact }
        return contact
    }

    // MARK: - Incoming messages

    /// Collects queued messages until the radio says there are no more.
    private func collectMessages() async {
        for _ in 0..<timings.drainLimit {
            do {
                let reply = try await command(MeshCoreCommands.syncNextMessage(),
                                              expecting: [.contactMessage, .channelMessage, .contactMessageV3,
                                                          .channelMessageV3, .noMoreMessages],
                                              doing: "collect waiting messages")
                if reply.first == MeshCoreReply.noMoreMessages.rawValue { return }
                deliver(messageFrame: reply)
            } catch {
                return
            }
        }
        // Still more: carry on after anything else that is waiting its turn.
        requestCollection()
    }

    private func requestCollection() {
        let shouldQueue = state.withLock { state -> Bool in
            guard !state.isCollectionQueued else { return false }
            state.isCollectionQueued = true
            return true
        }
        if shouldQueue { enqueue(.collectMessages) }
    }

    /// Turns a message frame into a text packet for the session.
    private func deliver(messageFrame frame: Data) {
        guard let message = MeshCoreIncomingMessage(frame: frame) else {
            emit(.deviceLog("MeshCore: a \(frame.count)-byte message frame could not be read\n"))
            return
        }
        switch message.origin {
        case .contact:
            if let packet = MeshCoreMapping.directPacket(message, myNodeNum: myNodeNum) {
                emit(from: { $0.packet = packet })
            }
        case .channel:
            let (namesToNodes, announce): ([String: [UInt32]], Bool) = state.withLock { state in
                var names: [String: [UInt32]] = [:]
                for (num, key) in state.keyByNode {
                    if let name = state.contacts[key]?.name, !name.isEmpty { names[name, default: []].append(num) }
                }
                return (names, !state.didAnnounceUnknownSender)
            }
            let (sender, text) = MeshCoreMapping.attributeChannelText(message.text, namesToNodes: namesToNodes)
            if sender == MeshCoreMapping.unknownChannelSender, announce {
                // Named once, the first time it is needed, so its messages do
                // not appear to come from a bare number.
                state.withLock { $0.didAnnounceUnknownSender = true }
                emit(from: { $0.nodeInfo = MeshCoreMapping.unknownSenderNodeInfo() })
            }
            if let packet = MeshCoreMapping.channelPacket(message, sender: sender, text: text) {
                emit(from: { $0.packet = packet })
            }
        }
    }

    // MARK: - Pushes

    /// Deals with a frame the radio sent on its own. Runs on the task that
    /// reads the link, so it must never wait for a request; anything that
    /// needs one becomes a job.
    private func handlePush(_ frame: Data) {
        guard let code = frame.first, let push = MeshCorePush(rawValue: code) else {
            emit(.deviceLog("MeshCore: unknown push, code \(frame.first ?? 0), \(frame.count) bytes\n"))
            return
        }
        switch push {
        case .advert, .pathUpdated:
            if let key = MeshCoreProtocol.pushedKey(frame) { enqueue(.refreshContact(key: key)) }
        case .sendConfirmed:
            if let confirmed = MeshCoreSendConfirmed(frame: frame) {
                resolve(.acknowledgement(confirmed.ack), with: frame)
            }
        case .messageWaiting:
            requestCollection()
        case .rawData, .logRxData:
            if let packet = MeshCoreReceivedPacket(frame: frame) {
                let what = push == .rawData ? "raw data" : "packet"
                emit(.deviceLog("MeshCore heard a \(what): SNR \(String(format: "%.1f", packet.snr)) dB, RSSI \(packet.rssi) dBm, \(packet.payload.count) bytes\n"))
            }
        case .loginSuccess, .loginFail:
            if let result = MeshCoreLoginResult(frame: frame) {
                resolve(.login(prefix: result.prefix), with: frame)
            }
        case .statusResponse:
            if let status = MeshCoreStatus(frame: frame) {
                resolve(.status(prefix: status.prefix), with: frame)
            }
        case .traceData:
            if let trace = MeshCoreTrace(frame: frame) {
                resolve(.trace(tag: trace.tag), with: frame)
            }
        case .newAdvert:
            guard let contact = MeshCoreContact(frame: frame) else { return }
            let isNew = state.withLock { state -> Bool in
                guard state.contacts[contact.publicKey] == nil else { return false }
                let isNew = state.discovered[contact.publicKey] == nil
                state.discovered[contact.publicKey] = contact
                return isNew
            }
            noteChange()
            if isNew {
                let kind = contact.type?.displayName.lowercased() ?? "node"
                emit(.status("Heard a new MeshCore \(kind), “\(contact.name)”. It has not been added to the radio's contacts."))
            }
        case .telemetryResponse:
            guard let response = MeshCoreTelemetryResponse(frame: frame) else { return }
            emitTelemetry(response)
            resolve(.telemetry(prefix: response.prefix), with: frame)
        case .pathDiscoveryResponse:
            if let discovery = MeshCorePathDiscovery(frame: frame) {
                resolve(.pathDiscovery(prefix: discovery.prefix), with: frame)
            }
        case .contactDeleted:
            guard let key = MeshCoreProtocol.pushedKey(frame) else { return }
            let name = state.withLock { $0.contacts[key]?.name }
            forget(key: key)
            if let name {
                emit(.status("The radio dropped the contact “\(name)” to make room for a new one."))
            }
        case .contactsFull:
            emit(.status("The radio's contact list is full."))
        }
    }

    /// Passes a node's sensor readings on as telemetry and position packets.
    private func emitTelemetry(_ response: MeshCoreTelemetryResponse) {
        let node: UInt32? = state.withLock { state in
            if response.prefix == state.selfInfo?.prefix { return state.myNodeNum }
            guard let key = state.keyByPrefix[response.prefix], let contact = state.contacts[key],
                  state.keyByNode[contact.nodeNum] == key else { return nil }
            return contact.nodeNum
        }
        guard let node else { return }
        for packet in MeshCoreMapping.telemetryPackets(response.readings, from: node, time: Self.now()) {
            emit(from: { $0.packet = packet })
        }
    }

    // MARK: - Battery

    private func readBattery() async {
        guard let reply = try? await command(MeshCoreCommands.getBatteryAndStorage(),
                                             expecting: [.batteryAndStorage], doing: "read the battery"),
              let battery = MeshCoreBattery(frame: reply) else { return }
        let node = myNodeNum
        emit(from: { $0.packet = MeshCoreMapping.batteryPacket(battery, from: node, time: Self.now()) })
    }

    /// Reads the battery on a timer for as long as the link is up.
    private func startBatteryTimer() {
        let interval = timings.batteryInterval
        let task = Task { [weak self] in
            while !Task.isCancelled {
                guard (try? await Task.sleep(for: interval)) != nil, let self, !self.isClosing else { return }
                self.enqueue(.readBattery)
            }
        }
        let previous = state.withLock { state -> Task<Void, Never>? in
            guard !state.isClosing else { return task }
            defer { state.batteryTask = task }
            return state.batteryTask
        }
        previous?.cancel()
    }

    // MARK: - Emission helpers

    func emit(_ event: TransportEvent) {
        state.withLock { $0.continuation }?.yield(event)
    }

    /// Builds a `FromRadio`, serializes it, and passes it on as a payload.
    func emit(from build: (inout FromRadio) -> Void) {
        var message = FromRadio()
        build(&message)
        guard let data = try? message.serializedData() else { return }
        emit(.payload(data))
    }

    /// Tells the session what became of a packet it sent: an acknowledgement
    /// when `error` is `.none`, a failure otherwise.
    func emitRouting(requestID: UInt32, error: Routing.Error, from node: UInt32? = nil) {
        let me = myNodeNum
        emit(from: { $0.packet = MeshCoreMapping.routingPacket(requestID: requestID, error: error,
                                                              from: node ?? me, to: me) })
    }

    /// Records that a snapshot changed and wakes whoever is watching.
    func noteChange() {
        let (revision, observers) = state.withLock { state -> (UInt64, [AsyncStream<UInt64>.Continuation]) in
            state.revision += 1
            return (state.revision, Array(state.observers.values))
        }
        for observer in observers { observer.yield(revision) }
    }
}

/// Stands in when a MeshCore transport is built for an address that is not a
/// MeshCore one, so the mistake is reported instead of crashing.
private final class NoMeshCoreLink: MeshCoreLink, Sendable {
    func frames() -> AsyncStream<MeshCoreLinkEvent> { AsyncStream { $0.finish() } }
    func connect() async throws {
        throw TransportError.openFailed("This address does not belong to a MeshCore radio.")
    }
    func send(_ frame: Data) async throws {
        throw TransportError.writeFailed("There is no MeshCore link.")
    }
    func disconnect() async {}
}
