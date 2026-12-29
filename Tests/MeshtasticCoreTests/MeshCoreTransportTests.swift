import Foundation
import Synchronization
import Testing
@testable import MeshtasticCore
import MeshtasticProtobufs

/// A link with no radio behind it. A test scripts the radio's side: what to
/// answer to each command code, and pushes whenever it likes.
final class FakeMeshCoreLink: MeshCoreLink, Sendable {
    typealias Responder = @Sendable (Data) -> [Data]

    private struct State {
        var continuation: AsyncStream<MeshCoreLinkEvent>.Continuation?
        var sent: [Data] = []
        var responders: [UInt8: Responder] = [:]
    }
    private let state = Mutex(State())

    func frames() -> AsyncStream<MeshCoreLinkEvent> {
        AsyncStream { continuation in state.withLock { $0.continuation = continuation } }
    }

    func connect() async throws {}

    func send(_ frame: Data) async throws {
        let responder = state.withLock { state -> Responder? in
            state.sent.append(frame)
            return frame.first.flatMap { state.responders[$0] }
        }
        for reply in responder?(frame) ?? [] { push(reply) }
    }

    func disconnect() async {
        let stream = state.withLock { state -> AsyncStream<MeshCoreLinkEvent>.Continuation? in
            defer { state.continuation = nil }
            return state.continuation
        }
        stream?.yield(.closed(nil))
        stream?.finish()
    }

    /// Sends a frame from the radio, as a reply or a push.
    func push(_ frame: Data) {
        state.withLock { $0.continuation }?.yield(.frame(frame))
    }

    /// Sets what the radio answers to a command. No responder means silence.
    func respond(to command: MeshCoreCommand, _ responder: @escaping Responder) {
        state.withLock { $0.responders[command.rawValue] = responder }
    }

    func respond(to command: MeshCoreCommand, with frames: [Data]) {
        respond(to: command) { _ in frames }
    }

    var sent: [Data] { state.withLock { $0.sent } }

    func sent(_ command: MeshCoreCommand) -> [Data] {
        sent.filter { $0.first == command.rawValue }
    }
}

/// The radio most tests talk to: "Base Camp" with two contacts and two channels.
private enum Radio {
    static let ok = Data([0])
    static let noMore = Data([10])
    static func error(_ code: UInt8) -> Data { Data([1, code]) }

    static let myKey = meshCoreTestKey([0xA1, 0xB2, 0xC3, 0xD4])
    static let myNum: UInt32 = 0xA1B2_C3D4
    static let annKey = meshCoreTestKey([0x11, 0x22, 0x33, 0x44])
    static let annNum: UInt32 = 0x1122_3344
    static let ridgeKey = meshCoreTestKey([0x55, 0x66, 0x77, 0x88])
    static let ridgeNum: UInt32 = 0x5566_7788

    static var annPrefix: [UInt8] { Array(annKey.prefix(6)) }

    static let annFrame = meshCoreContactFrame(key: annKey, type: 1, flags: 0, pathByte: 0xFF, name: "Ann")
    static let ridgeFrame = meshCoreContactFrame(key: ridgeKey, type: 2, flags: 1, pathByte: 2, path: [0xC1, 0xC2],
                                                 name: "Ridge Repeater",
                                                 latitude: 37_774_900, longitude: -122_419_400)

    static let testSecret = Data([0x9C, 0xD8, 0xFC, 0xF2, 0x2A, 0x47, 0x33, 0x3B,
                                  0x59, 0x1D, 0x96, 0xA2, 0xB8, 0x48, 0xB7, 0x3F])

    static func channelFrame(_ index: UInt8, _ name: String, _ secret: Data) -> Data {
        Data([18, index] + meshCorePadded(name, 32) + secret)
    }

    /// SENT: direct, the given four bytes, and a suggested timeout.
    static func sent(_ ack: [UInt8], timeoutMilliseconds: UInt32) -> Data {
        Data([6, 0] + ack + meshCoreLE32(timeoutMilliseconds))
    }

    static func confirmed(_ ack: [UInt8]) -> Data {
        Data([0x82] + ack + meshCoreLE32(850))
    }

    /// A V3 direct message from Ann.
    static func direct(_ text: String, timestamp: UInt32 = 1_800_000_000, type: UInt8 = 0) -> Data {
        Data([16, 30, 0, 0] + annPrefix + [0xFF, type] + meshCoreLE32(timestamp) + Array(text.utf8))
    }

    static func channel(_ index: UInt8, _ text: String, timestamp: UInt32 = 1_800_000_000) -> Data {
        Data([17, 20, 0, 0, index, 0x01, 0] + meshCoreLE32(timestamp) + Array(text.utf8))
    }

    /// Scripts the opening exchange. `queued` are messages the radio held
    /// while no app was attached.
    static func script(_ link: FakeMeshCoreLink, queued: [Data] = []) {
        link.respond(to: .deviceQuery, with: [MeshCoreReplyTests.deviceInfoFrame(maxChannels: 4)])
        link.respond(to: .appStart, with: [MeshCoreReplyTests.selfInfoFrame(key: myKey)])
        // A clock far in the past, so the app sets it.
        link.respond(to: .getDeviceTime, with: [Data([9] + meshCoreLE32(1_000))])
        link.respond(to: .setDeviceTime, with: [ok])
        link.respond(to: .getContacts, with: [Data([2, 2, 0, 0, 0]), annFrame, ridgeFrame,
                                              Data([4] + meshCoreLE32(1_800_000_100))])
        link.respond(to: .getChannel) { request in
            switch request.dropFirst().first {
            case 0: [channelFrame(0, "Public", MeshCoreChannelSecret.publicKey)]
            case 1: [channelFrame(1, "#test", testSecret)]
            case 2, 3: [channelFrame(request[request.startIndex + 1], "", Data(count: 16))]
            default: [error(2)]
            }
        }
        let waiting = Mutex(queued)
        link.respond(to: .syncNextMessage) { _ in
            [waiting.withLock { $0.isEmpty ? noMore : $0.removeFirst() }]
        }
        // 4,100 mV.
        link.respond(to: .getBatteryAndStorage, with: [Data([12, 0x04, 0x10, 100, 0, 0, 0, 0xE8, 0x03, 0, 0])])
    }
}

@MainActor
private func eventually(_ what: String = "condition", timeout: Duration = .seconds(3),
                        _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline {
            Issue.record("Timed out waiting for \(what)")
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// A real session on a scripted MeshCore radio.
@MainActor
private struct Rig {
    let session: MeshSession
    let link = FakeMeshCoreLink()
    let transport: MeshCoreTransport
    static let device = DiscoveredDevice(address: .meshCoreSerial(path: "/dev/cu.fake"), name: "MeshCore", detail: "")

    init(timings: MeshCoreTimings = MeshCoreTimings()) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "meshdash-test-\(UUID().uuidString).sqlite")
        session = MeshSession(store: try MeshStore(fileURL: url))
        session.automaticallyReconnects = false
        let transport = MeshCoreTransport(address: Self.device.address, link: link, timings: timings)
        self.transport = transport
        session.makeTransport = { _ in transport }
    }

    /// Connects and waits until the session has the radio's configuration.
    func connect(queued: [Data] = []) async throws {
        Radio.script(link, queued: queued)
        await session.connect(to: Self.device)
        let session = session
        try await eventually("sync") { session.isConnected }
    }

    /// Waits until the transport has sent `count` frames of a command, and returns them.
    func sent(_ what: String, _ command: MeshCoreCommand, count: Int = 1) async throws -> [Data] {
        let link = link
        try await eventually(what) { link.sent(command).count >= count }
        return link.sent(command)
    }
}

/// Timings for tests that wait on a timeout.
private func quickTimings() -> MeshCoreTimings {
    var timings = MeshCoreTimings()
    timings.requestTimeout = .milliseconds(300)
    timings.handshakeTimeout = .milliseconds(150)
    timings.settingsEchoDelay = .milliseconds(20)
    return timings
}

@MainActor
@Suite struct MeshCoreSessionTests {

    @Test func theHandshakeFillsTheSession() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session

        // Identity: the node number is the first four bytes of the key.
        #expect(session.myNodeNum == Radio.myNum)
        #expect(session.myNode?.longName == "Base Camp")
        #expect(session.myNode?.shortName == "Base")
        #expect(session.myNode?.user?.publicKey == Radio.myKey)
        #expect(session.myNode?.hexID == "!a1b2c3d4")
        #expect(session.firmwareSummary == "v1.9.0")

        // Contacts.
        #expect(session.nodes.keys.sorted() == [Radio.annNum, Radio.ridgeNum, Radio.myNum].sorted())
        let ann = try #require(session.nodes[Radio.annNum])
        #expect(ann.longName == "Ann")
        #expect(ann.user?.role == .client)
        #expect(!ann.isFavorite)
        #expect(ann.hopsAway == nil)
        #expect(ann.position == nil)
        let ridge = try #require(session.nodes[Radio.ridgeNum])
        #expect(ridge.longName == "Ridge Repeater")
        #expect(ridge.shortName == "Ridg")
        #expect(ridge.user?.role == .router)
        #expect(ridge.isFavorite)
        #expect(ridge.hopsAway == 2)
        #expect(ridge.position?.latitudeI == 377_749_000)
        #expect(ridge.position?.longitudeI == -1_224_194_000)
        #expect(ridge.lastHeard == Date(timeIntervalSince1970: 1_800_000_000))

        // Channels: 0 is primary, a named slot is secondary, empty ones are off.
        #expect(session.channels.map(\.settings.name) == ["Public", "#test", "", ""])
        #expect(session.channels.map(\.role) == [.primary, .secondary, .disabled, .disabled])
        #expect(session.channels[0].settings.psk == MeshCoreChannelSecret.publicKey)
        #expect(session.channels[1].settings.psk == Radio.testSecret)
        #expect(session.activeChannels.count == 2)

        // Radio settings.
        #expect(!session.loraConfig.usePreset)
        #expect(abs(session.loraConfig.overrideFrequency - 910.525) < 0.0005)
        #expect(session.loraConfig.bandwidth == 62)
        #expect(session.loraConfig.spreadFactor == 7)
        #expect(session.loraConfig.codingRate == 5)
        #expect(session.loraConfig.txPower == 20)
        #expect(session.loraConfig.txEnabled)
        #expect(session.loraConfig.region == .unset)
        #expect(session.positionConfig.fixedPosition)
        #expect(session.bluetoothConfig.fixedPin == 123_456)

        // What the app is told this backend can do.
        #expect(session.isMeshCoreBackend)
        #expect(!session.isMeshpointBackend)
        #expect(session.maximumMessageBytes == 140)
        #expect(!session.supportsModuleConfiguration)
        #expect(!session.supportsFullRadioConfiguration)
        #expect(!session.supportsDeviceLifecycle)
        #expect(session.supportsTraceroute)
        #expect(session.supportsChannelEditing)
        #expect(session.meshCore === rig.transport)

        // The transport's own view.
        #expect(rig.transport.deviceInfo?.model == "Heltec V3")
        #expect(rig.transport.selfInfo?.name == "Base Camp")
        #expect(rig.transport.contacts.map(\.name) == ["Ann", "Ridge Repeater"])
        #expect(rig.transport.contacts.map(\.type) == [.chat, .repeater])
        #expect(rig.transport.contact(for: Radio.ridgeNum)?.outPath == Data([0xC1, 0xC2]))
        #expect(rig.transport.revision > 0)

        // The opening requests, in order, and the clock moved forward.
        let codes = rig.link.sent.compactMap(\.first)
        #expect(Array(codes.prefix(5)) == [22, 1, 5, 6, 4])
        #expect(rig.link.sent(.deviceQuery) == [Data([22, 3])])
        #expect(rig.link.sent(.getChannel) == [Data([31, 0]), Data([31, 1]), Data([31, 2]), Data([31, 3])])
        let setTime = try #require(rig.link.sent(.setDeviceTime).first)
        #expect(MeshCoreReader(setTime).u32(1) ?? 0 > 1_700_000_000)

        // The battery is read once the handshake is over: 4.1 V is 89 %.
        try await eventually("battery") { session.myNode?.deviceMetrics?.batteryLevel == 89 }
        #expect(abs((session.myNode?.deviceMetrics?.voltage ?? 0) - 4.1) < 0.001)
    }

    @Test func aDeviceThatNeverAnswersIsNotAMeshCoreRadio() async throws {
        let rig = try Rig(timings: quickTimings())
        // Nothing is scripted: the link opens and the device stays silent.
        await rig.session.connect(to: Rig.device)
        let session = rig.session
        try await eventually("failure") {
            if case .failed = session.connectionState { return true }
            return false
        }
        guard case .failed(let reason) = session.connectionState else { return }
        #expect(reason.contains("The device did not answer as a MeshCore radio. If it runs Meshtastic, choose Meshtastic instead."))
        #expect(!session.isConnected)
        #expect(rig.link.sent == [Data([22, 3])])
    }

    @Test func messagesLandInTheRightConversations() async throws {
        let rig = try Rig()
        // One direct message was waiting on the radio.
        try await rig.connect(queued: [Radio.direct("are you there?")])
        let session = rig.session
        try await eventually("queued message") { session.messages.count == 1 }
        let direct = try #require(session.messages.first)
        #expect(direct.conversation == .direct(Radio.annNum))
        #expect(direct.fromNode == Radio.annNum)
        #expect(direct.toNode == Radio.myNum)
        #expect(direct.text == "are you there?")
        #expect(direct.status == .received)
        #expect(direct.timestamp == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(direct.snr == 7.5)

        // A channel message from a contact: the name comes off the text.
        rig.link.push(Radio.channel(1, "Ann: hello: world", timestamp: 1_800_000_010))
        try await eventually("channel message") { session.messages.count == 2 }
        let known = try #require(session.messages.last)
        #expect(known.conversation == .channel(1))
        #expect(known.fromNode == Radio.annNum)
        #expect(known.toNode == broadcastNodeNum)
        #expect(known.text == "hello: world")
        #expect(known.hopsAway == 1)

        // From somebody who is not a contact: the text is kept whole.
        rig.link.push(Radio.channel(0, "Zed: who is this", timestamp: 1_800_000_020))
        try await eventually("stranger's message") { session.messages.count == 3 }
        let stranger = try #require(session.messages.last)
        #expect(stranger.conversation == .channel(0))
        #expect(stranger.fromNode == MeshCoreMapping.unknownChannelSender)
        #expect(stranger.text == "Zed: who is this")
        #expect(stranger.status == .received)
        #expect(session.nodes[MeshCoreMapping.unknownChannelSender]?.longName == "Not in Contacts")
        #expect(session.messagableNodes.map(\.num).contains(MeshCoreMapping.unknownChannelSender) == false)

        // The answer to a command line (type 1) reads as a message from that node.
        rig.link.push(Radio.direct("v1.9.0 (Build: 01 Dec 2026)", timestamp: 1_800_000_030, type: 1))
        try await eventually("command answer") { session.messages.count == 4 }
        #expect(session.messages.last?.conversation == .direct(Radio.annNum))

        // The same message handed over again is not a new one.
        rig.link.push(Radio.direct("are you there?"))
        rig.link.push(Radio.channel(0, "Zed: marker", timestamp: 1_800_000_040))
        try await eventually("marker") { session.messages.count == 5 }
        #expect(session.messages.filter { $0.text == "are you there?" }.count == 1)
    }

    @Test func messageWaitingCollectsEverythingQueued() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session
        let collectedAtStart = rig.link.sent(.syncNextMessage).count
        #expect(collectedAtStart == 1)

        let waiting = Mutex([Radio.direct("one", timestamp: 1), Radio.channel(0, "Ann: two", timestamp: 2),
                             Radio.direct("three", timestamp: 3)])
        rig.link.respond(to: .syncNextMessage) { _ in
            [waiting.withLock { $0.isEmpty ? Radio.noMore : $0.removeFirst() }]
        }
        rig.link.push(Data([0x83]))
        try await eventually("three messages") { session.messages.count == 3 }
        #expect(Set(session.messages.map(\.text)) == ["one", "two", "three"])
        // Three messages and then the "no more" that ends the collection.
        _ = try await rig.sent("the last sync", .syncNextMessage, count: collectedAtStart + 4)
    }

    @Test func aChannelMessageGoesOutOnItsChannel() async throws {
        let rig = try Rig()
        try await rig.connect()
        rig.link.respond(to: .sendChannelTextMessage, with: [Radio.ok])

        #expect(await rig.session.sendMessage("hello mesh", to: .channel(1)))
        let frame = try #require(rig.link.sent(.sendChannelTextMessage).first)
        // Code, type 0, channel 1, a four-byte timestamp, then the text.
        #expect(frame.prefix(3) == Data([3, 0, 1]))
        #expect(MeshCoreReader(frame).u32(3) ?? 0 > 1_700_000_000)
        #expect(frame.dropFirst(7) == Data("hello mesh".utf8))
        #expect(rig.link.sent(.sendTextMessage).isEmpty)

        // Nothing ever confirms a channel message, so it stays "sent".
        let id = try #require(rig.session.messages.last?.id)
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.session.message(id)?.status == .sent)
    }

    @Test func aDirectMessageIsDeliveredWhenTheRecipientConfirms() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session
        rig.link.respond(to: .sendTextMessage, with: [Radio.sent([0xDE, 0xAD, 0xBE, 0xEF], timeoutMilliseconds: 5_000)])

        #expect(await session.sendMessage("hi Ann", to: .direct(Radio.annNum)))
        let id = try #require(session.messages.last?.id)
        let frame = try #require(rig.link.sent(.sendTextMessage).first)
        // Code, type 0, attempt 0, timestamp, Ann's six-byte prefix, the text.
        #expect(frame.prefix(3) == Data([2, 0, 0]))
        #expect(frame.dropFirst(7).prefix(6) == Radio.annKey.prefix(6))
        #expect(frame.dropFirst(13) == Data("hi Ann".utf8))
        #expect(session.message(id)?.status == .sent)

        // Somebody else's confirmation changes nothing.
        rig.link.push(Radio.confirmed([1, 2, 3, 4]))
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.message(id)?.status == .sent)

        rig.link.push(Radio.confirmed([0xDE, 0xAD, 0xBE, 0xEF]))
        try await eventually("delivery") { session.message(id)?.status == .delivered }
        #expect(rig.link.sent(.sendTextMessage).count == 1)
    }

    @Test func aConfirmationThatArrivesWithTheReplyStillCounts() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session
        // The acknowledgement is on the wire before the app has even read SENT.
        rig.link.respond(to: .sendTextMessage, with: [Radio.sent([9, 9, 9, 9], timeoutMilliseconds: 5_000),
                                                      Radio.confirmed([9, 9, 9, 9])])
        #expect(await session.sendMessage("quick", to: .direct(Radio.annNum)))
        let id = try #require(session.messages.last?.id)
        try await eventually("delivery") { session.message(id)?.status == .delivered }
    }

    @Test func anUnconfirmedMessageIsTriedThreeTimesThenFails() async throws {
        let rig = try Rig(timings: quickTimings())
        try await rig.connect()
        let session = rig.session
        // Each attempt gets its own code and a 40 ms timeout; none is confirmed.
        let attempts = Mutex(UInt8(0))
        rig.link.respond(to: .sendTextMessage) { _ in
            let number = attempts.withLock { value -> UInt8 in value += 1; return value }
            return [Radio.sent([number, 0, 0, 0], timeoutMilliseconds: 40)]
        }
        rig.link.respond(to: .resetPath, with: [Radio.ok])

        let started = ContinuousClock.now
        #expect(await session.sendMessage("anyone?", to: .direct(Radio.annNum)))
        let id = try #require(session.messages.last?.id)
        try await eventually("failure") { session.message(id)?.status == .failed }
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(session.message(id)?.failureReason == Routing.Error.maxRetransmit.displayName)

        let frames = rig.link.sent(.sendTextMessage)
        #expect(frames.count == 3)
        #expect(frames.map { $0[$0.startIndex + 2] } == [0, 1, 2])
        // Every attempt carries the same timestamp and text.
        #expect(Set(frames.map { $0.dropFirst(3) }).count == 1)
        // The route is reset once, before the last attempt.
        #expect(rig.link.sent(.resetPath) == [Data([13] + Radio.annKey)])
        let order = rig.link.sent.compactMap(\.first).filter { $0 == 2 || $0 == 13 }
        #expect(order == [2, 2, 13, 2])
    }

    @Test func aLateConfirmationOfAnEarlierAttemptStillCounts() async throws {
        let rig = try Rig(timings: quickTimings())
        try await rig.connect()
        let session = rig.session
        let attempts = Mutex(UInt8(0))
        rig.link.respond(to: .sendTextMessage) { _ in
            let number = attempts.withLock { value -> UInt8 in value += 1; return value }
            // The first attempt times out quickly; the second waits long.
            return [Radio.sent([number, 0, 0, 0], timeoutMilliseconds: number == 1 ? 30 : 5_000)]
        }
        #expect(await session.sendMessage("slow path", to: .direct(Radio.annNum)))
        let id = try #require(session.messages.last?.id)
        _ = try await rig.sent("second attempt", .sendTextMessage, count: 2)
        rig.link.push(Radio.confirmed([1, 0, 0, 0]))
        try await eventually("delivery") { session.message(id)?.status == .delivered }
        #expect(rig.link.sent(.sendTextMessage).count == 2)
    }

    @Test func messagesTheRadioCannotTakeFailAtOnce() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session

        // To a node that is not a contact: nothing is sent.
        #expect(await session.sendMessage("hello?", to: .direct(0x0BAD_F00D)))
        var id = try #require(session.messages.last?.id)
        try await eventually("unknown node") { session.message(id)?.status == .failed }
        #expect(rig.link.sent(.sendTextMessage).isEmpty)

        // Longer than MeshCore text may be.
        #expect(await session.sendMessage(String(repeating: "x", count: 141), to: .direct(Radio.annNum)))
        id = try #require(session.messages.last?.id)
        try await eventually("too large") { session.message(id)?.status == .failed }
        #expect(session.message(id)?.failureReason == Routing.Error.tooLarge.displayName)
        #expect(rig.link.sent(.sendTextMessage).isEmpty)

        // The radio says no.
        rig.link.respond(to: .sendChannelTextMessage, with: [Radio.error(6)])
        #expect(await session.sendMessage("refused", to: .channel(0)))
        id = try #require(session.messages.last?.id)
        try await eventually("refused") { session.message(id)?.status == .failed }
    }

    @Test func renamingSendsTheNewName() async throws {
        let rig = try Rig()
        try await rig.connect()
        rig.link.respond(to: .setAdvertName, with: [Radio.ok])

        await rig.session.setOwner(longName: "Summit", shortName: "SUM", isLicensed: false, isUnmessagable: nil)
        #expect(rig.link.sent(.setAdvertName) == [Data([8, 0x53, 0x75, 0x6D, 0x6D, 0x69, 0x74])])
        #expect(rig.transport.selfInfo?.name == "Summit")
        let session = rig.session
        // The node comes back from the radio's side with MeshCore's short name.
        try await eventually("renamed node") { session.myNode?.shortName == "Summ" }
        #expect(session.myNode?.longName == "Summit")
    }

    @Test func savingLoRaSendsRadioParamsAndPower() async throws {
        let rig = try Rig()
        try await rig.connect()
        rig.link.respond(to: .setRadioParams, with: [Radio.ok])
        rig.link.respond(to: .setRadioTxPower, with: [Radio.ok])

        var lora = rig.session.loraConfig
        lora.overrideFrequency = 869.525
        lora.bandwidth = 250
        lora.spreadFactor = 11
        lora.codingRate = 8
        lora.txPower = 14
        #expect(await rig.session.save(config: { var c = Config(); c.lora = lora; return c }()))

        // 869,525 kHz is 0x0D4495; 250,000 Hz is 0x03D090.
        #expect(rig.link.sent(.setRadioParams) == [Data([11, 0x95, 0x44, 0x0D, 0x00, 0x90, 0xD0, 0x03, 0x00, 11, 8])])
        #expect(rig.link.sent(.setRadioTxPower) == [Data([12, 14])])
        #expect(rig.transport.selfInfo?.frequencyKHz == 869_525)
        #expect(rig.transport.selfInfo?.txPower == 14)

        // Saving the same values again sends nothing.
        #expect(await rig.session.save(config: { var c = Config(); c.lora = lora; return c }()))
        #expect(rig.link.sent(.setRadioParams).count == 1)
        #expect(rig.link.sent(.setRadioTxPower).count == 1)

        // Only the power changed: only the power is sent.
        lora.txPower = 10
        #expect(await rig.session.save(config: { var c = Config(); c.lora = lora; return c }()))
        #expect(rig.link.sent(.setRadioParams).count == 1)
        #expect(rig.link.sent(.setRadioTxPower).last == Data([12, 10]))
    }

    @Test func aRefusedLoRaSaveShowsTheRadiosValuesAgain() async throws {
        let rig = try Rig(timings: quickTimings())
        try await rig.connect()
        rig.link.respond(to: .setRadioParams, with: [Radio.error(6)])
        let session = rig.session

        var lora = session.loraConfig
        lora.spreadFactor = 12
        _ = await session.save(config: { var c = Config(); c.lora = lora; return c }())
        #expect(rig.link.sent(.setRadioParams).count == 1)
        try await eventually("the radio's own value") { session.loraConfig.spreadFactor == 7 }
        #expect(rig.transport.selfInfo?.spreadingFactor == 7)

        // A spreading factor the radio cannot have is not sent at all.
        lora.spreadFactor = 4
        _ = await session.save(config: { var c = Config(); c.lora = lora; return c }())
        #expect(rig.link.sent(.setRadioParams).count == 1)
    }

    @Test func savingChannelsSendsOnlyWhatChanged() async throws {
        let rig = try Rig()
        try await rig.connect()
        rig.link.respond(to: .setChannel, with: [Radio.ok])
        let session = rig.session

        var channels = session.channels
        // Slot 1 is cleared; slot 2 becomes a hashtag channel with a key that
        // is not 16 bytes, so its key is made from the name.
        channels[1].role = .disabled
        channels[2].role = .secondary
        channels[2].settings.name = "#general"
        channels[2].settings.psk = Data([1])
        // The session pads to eight slots; this radio has four.
        for index in 4..<8 {
            var padding = Channel()
            padding.index = Int32(index)
            padding.role = .disabled
            channels.append(padding)
        }
        #expect(await session.saveChannels(channels))

        let general = Data([0x4C, 0x49, 0xF3, 0xF2, 0x46, 0x29, 0xF5, 0xEE, 0x4A, 0xD5, 0xB3, 0x96, 0x5D, 0xB4, 0x79, 0x85])
        #expect(rig.link.sent(.setChannel) == [
            Data([32, 1] + [UInt8](repeating: 0, count: 48)),
            Data([32, 2] + meshCorePadded("#general", 32) + general),
        ])
        #expect(rig.link.sent(.setChannel).allSatisfy { $0.count == 50 })
    }

    @Test func aChannelWithAnUnusableKeyIsNotSent() async throws {
        let rig = try Rig(timings: quickTimings())
        try await rig.connect()
        let session = rig.session
        var channel = session.channels[2]
        channel.role = .secondary
        channel.settings.name = "Private"
        channel.settings.psk = Data(repeating: 7, count: 32)
        _ = await session.saveChannels([channel])
        try await Task.sleep(for: .milliseconds(80))
        #expect(rig.link.sent(.setChannel).isEmpty)
        // The slot is shown as the radio has it: empty.
        try await eventually("slot shown empty") { session.channels[2].role == .disabled }
    }

    @Test func favouritesSendTheWholeContactBack() async throws {
        let rig = try Rig()
        try await rig.connect()
        rig.link.respond(to: .addUpdateContact, with: [Radio.ok])

        await rig.session.setFavorite(Radio.annNum, isFavorite: true)
        // Ann's record as the radio gave it, with only the flags byte changed
        // and without the trailing "last modified".
        var expected = Array(Radio.annFrame.prefix(144))
        expected[0] = 9
        expected[34] = 1
        #expect(rig.link.sent(.addUpdateContact) == [Data(expected)])
        #expect(rig.transport.contact(for: Radio.annNum)?.isFavourite == true)

        // Ridge starts as a favourite; taking it off clears the bit and keeps the route.
        await rig.session.setFavorite(Radio.ridgeNum, isFavorite: false)
        var ridge = Array(Radio.ridgeFrame.prefix(144))
        ridge[0] = 9
        ridge[34] = 0
        #expect(rig.link.sent(.addUpdateContact).last == Data(ridge))
        #expect(rig.session.nodes[Radio.ridgeNum]?.isFavorite == false)
    }

    @Test func removingANodeRemovesTheContact() async throws {
        let rig = try Rig()
        try await rig.connect()
        rig.link.respond(to: .removeContact, with: [Radio.ok])

        await rig.session.removeNode(Radio.annNum)
        #expect(rig.link.sent(.removeContact) == [Data([15] + Radio.annKey)])
        #expect(rig.session.nodes[Radio.annNum] == nil)
        #expect(rig.transport.contacts.map(\.name) == ["Ridge Repeater"])
        #expect(rig.transport.contact(for: Radio.annNum) == nil)
    }

    @Test func anAdvertUpdatesTheNode() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session
        // Ann has a new name, a route and a position.
        rig.link.respond(to: .getContactByKey, with: [meshCoreContactFrame(
            key: Radio.annKey, pathByte: 1, path: [0xC1], name: "Ann (mobile)", lastAdvert: 1_800_000_500,
            latitude: 47_600_000, longitude: -122_330_000)])

        rig.link.push(Data([0x80] + Radio.annKey))
        try await eventually("updated node") { session.nodes[Radio.annNum]?.longName == "Ann (mobile)" }
        #expect(rig.link.sent(.getContactByKey) == [Data([30] + Radio.annKey)])
        let ann = try #require(session.nodes[Radio.annNum])
        #expect(ann.hopsAway == 1)
        #expect(ann.position?.latitudeI == 476_000_000)
        #expect(ann.lastHeard == Date(timeIntervalSince1970: 1_800_000_500))
        #expect(rig.transport.contact(for: Radio.annNum)?.name == "Ann (mobile)")

        // A node the radio heard but did not add is only remembered.
        let stranger = meshCoreTestKey([0x99, 0x88, 0x77, 0x66])
        rig.link.push(meshCoreContactFrame(code: 0x8A, key: stranger, type: 2, name: "Far Repeater"))
        let transport = rig.transport
        try await eventually("discovered") { transport.discovered.count == 1 }
        #expect(transport.discovered.first?.name == "Far Repeater")
        #expect(session.nodes[0x9988_7766] == nil)

        // The radio dropped a contact to make room.
        rig.link.push(Data([0x8F] + Radio.ridgeKey))
        try await eventually("dropped") { transport.contact(for: Radio.ridgeNum) == nil }
    }

    @Test func aTracerouteFollowsTheStoredRoute() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session
        let link = rig.link
        // The radio echoes the tag in SENT, then reports the trace.
        link.respond(to: .sendTracePath) { request in
            let tag = Array(request.dropFirst().prefix(4))
            return [Radio.sent(tag, timeoutMilliseconds: 5_000),
                    Data([0x89, 0, 2, 0] + tag + [0, 0, 0, 0, 0xC1, 0xC2, 40, 0xF4, 20])]
        }

        await session.traceroute(to: Radio.ridgeNum)
        let frame = try #require(link.sent(.sendTracePath).first)
        // Code, tag, auth 0, flags 0, then Ridge's two-hop route.
        #expect(frame.count == 12)
        #expect(frame.dropFirst(5) == Data([0, 0, 0, 0, 0, 0xC1, 0xC2]))
        try await eventually("trace result") { session.traceroutes.first?.completedAt != nil }
        let result = try #require(session.traceroutes.first)
        #expect(result.target == Radio.ridgeNum)
        #expect(result.failureReason == nil)
        #expect(result.forwardRoute.map(\.nodeNum) == [0xC1, 0xC2])
        #expect(result.forwardRoute.map(\.snr) == [10, -3])

        // Ann has no stored route, so there is nothing to trace.
        await session.traceroute(to: Radio.annNum)
        try await eventually("no route") { session.traceroutes.first?.failureReason != nil }
        #expect(session.traceroutes.first?.failureReason == Routing.Error.noRoute.displayName)
        #expect(link.sent(.sendTracePath).count == 1)
    }

    @Test func settingsScreensAreAnsweredFromWhatIsKnown() async throws {
        let rig = try Rig()
        try await rig.connect()
        let session = rig.session
        let sentBefore = rig.link.sent.count

        // Asking for the radio's settings again needs nothing from the radio.
        await session.refreshAllSettings(for: Radio.myNum)
        await session.refreshDeviceMetadata()
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.link.sent.count == sentBefore)
        #expect(session.loraConfig.spreadFactor == 7)
        #expect(session.isConnected)

        // Position: Meshtastic's degrees × 1e7 become MeshCore's × 1e6.
        rig.link.respond(to: .setAdvertLatLon, with: [Radio.ok])
        await session.setFixedPosition(latitude: 47.6, longitude: -122.33, altitude: nil)
        #expect(rig.link.sent(.setAdvertLatLon) == [
            Data([14] + meshCoreLE32(47_600_000) + meshCoreLE32(UInt32(bitPattern: -122_330_000)) + [0, 0, 0, 0]),
        ])
        await session.clearFixedPosition()
        #expect(rig.link.sent(.setAdvertLatLon).last == Data([14] + [UInt8](repeating: 0, count: 12)))

        // Something MeshCore cannot do is refused in words, and nothing is sent.
        let before = rig.link.sent.count
        await session.shutdown()
        await session.setIgnored(Radio.annNum, isIgnored: true)
        #expect(rig.link.sent.count == before)
    }
}

@Suite struct MeshCoreTransportTests {

    /// A transport on a scripted radio, taken through the handshake without
    /// a session. Returns once the configuration is complete.
    private static func connected(timings: MeshCoreTimings = MeshCoreTimings())
        async throws -> (MeshCoreTransport, FakeMeshCoreLink) {
        let link = FakeMeshCoreLink()
        Radio.script(link)
        let transport = MeshCoreTransport(address: .meshCoreTCP(host: "radio.test", port: 5000), link: link,
                                          timings: timings)
        // Read for as long as the transport lives: dropping the stream is
        // how a transport is told to disconnect.
        let events = transport.events()
        let isConfigured = Mutex(false)
        Task {
            for await event in events {
                guard case .payload(let data) = event,
                      let message = try? FromRadio(serializedBytes: data) else { continue }
                if message.configCompleteID == 42 { isConfigured.withLock { $0 = true } }
            }
        }
        try await transport.connect()
        var request = ToRadio()
        request.wantConfigID = 42
        try await transport.send(try request.serializedData())
        let deadline = ContinuousClock.now + .seconds(3)
        while !isConfigured.withLock({ $0 }) {
            guard ContinuousClock.now < deadline else { throw MeshCoreError.timedOut("finish the handshake") }
            try await Task.sleep(for: .milliseconds(5))
        }
        return (transport, link)
    }

    @Test func aPushBetweenARequestAndItsReplyDoesNotConfuseTheQueue() async throws {
        let (transport, link) = try await Self.connected()
        // The radio slips three pushes in before answering: a packet log, a
        // confirmation nobody asked for, and "messages waiting".
        link.respond(to: .getTuningParams, with: [
            Data([0x88, 30, 0xA6, 1, 2, 3]),
            Radio.confirmed([7, 7, 7, 7]),
            Data([0x83]),
            Data([23, 0xDC, 0x05, 0, 0, 0xD0, 0x07, 0, 0]),
        ])
        let tuning = try await transport.tuning()
        #expect(tuning.rxDelay == 1.5)
        #expect(tuning.airtimeFactor == 2)

        // Requests made at the same moment are answered one at a time, each
        // with its own reply.
        link.respond(to: .getStats) { request in
            switch request.last {
            case 0: [Data([24, 0, 0x04, 0x10, 0x10, 0x0E, 0, 0, 5, 0, 2])]
            case 1: [Data([24, 1, 0x92, 0xFF, 0xA6, 30, 100, 0, 0, 0, 200, 0, 0, 0])]
            default: [Data([24, 2] + [UInt8](repeating: 1, count: 24))]
            }
        }
        async let first = transport.stats()
        async let second = transport.tuning()
        async let third = transport.batteryAndStorage()
        let (stats, again, battery) = try await (first, second, third)
        #expect(stats.core?.uptimeSeconds == 3600)
        #expect(stats.radio?.noiseFloor == -110)
        #expect(stats.packets?.received == 0x0101_0101)
        #expect(again == tuning)
        #expect(battery.millivolts == 4100)
        await transport.disconnect()
    }

    @Test func aLateReplyIsNotTakenForTheNextAnswer() async throws {
        var timings = MeshCoreTimings()
        timings.requestTimeout = .milliseconds(80)
        let (transport, link) = try await Self.connected(timings: timings)

        // The radio does not answer the tuning request in time.
        await #expect(throws: MeshCoreError.timedOut("read the tuning settings")) {
            try await transport.tuning()
        }
        // Its answer turns up while the next request is waiting.
        link.respond(to: .getAutoAddConfig, with: [Data([23, 0xDC, 0x05, 0, 0, 0xD0, 0x07, 0, 0]), Data([25, 0x06, 3])])
        #expect(try await transport.autoAddConfig() == MeshCoreAutoAddConfig(bitmask: 0x06, maxHops: 3))
        await transport.disconnect()
    }

    @Test func errorsFromTheRadioAreReportedInWords() async throws {
        let (transport, link) = try await Self.connected()
        link.respond(to: .sendSelfAdvert, with: [Radio.error(4)])
        do {
            try await transport.sendAdvert(flood: true)
            Issue.record("the advert should have been refused")
        } catch {
            #expect(error as? MeshCoreError == .refused(.badState, "send the advert"))
            #expect(error.localizedDescription == "Could not send the advert: the radio is busy with something else.")
        }
        #expect(link.sent(.sendSelfAdvert) == [Data([7, 1])])

        await #expect(throws: MeshCoreError.unknownContact) { try await transport.resetPath(for: 0x0BAD_F00D) }
        await #expect(throws: MeshCoreError.self) { try await transport.setDevicePIN(12) }
        await #expect(throws: MeshCoreError.self) { try await transport.importContact("meshcore://zz") }
        await #expect(throws: MeshCoreError.self) { try await transport.importContact("meshcore://abcd") }
        await transport.disconnect()
        await #expect(throws: MeshCoreError.notConnected) { try await transport.tuning() }
    }

    @Test func loggingInWaitsForTheNodesAnswer() async throws {
        let (transport, link) = try await Self.connected()
        let ridgePrefix = Array(Radio.ridgeKey.prefix(6))
        link.respond(to: .sendLogin, with: [Radio.sent([1, 1, 1, 1], timeoutMilliseconds: 5_000)])

        async let login = transport.login(to: Radio.ridgeNum, password: "hunter2")
        for _ in 0..<400 where link.sent(.sendLogin).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(link.sent(.sendLogin) == [Data([26] + Radio.ridgeKey + Array("hunter2".utf8))])
        link.push(Data([0x85, 1] + ridgePrefix))
        let result = try await login
        #expect(result.isAdmin)

        // A wrong password.
        link.respond(to: .sendLogin, with: [Radio.sent([2, 2, 2, 2], timeoutMilliseconds: 5_000),
                                            Data([0x86, 0] + ridgePrefix)])
        await #expect(throws: MeshCoreError.loginRefused) {
            try await transport.login(to: Radio.ridgeNum, password: "wrong")
        }

        // No answer at all, within the time the radio suggested.
        link.respond(to: .sendLogin, with: [Radio.sent([3, 3, 3, 3], timeoutMilliseconds: 30)])
        await #expect(throws: MeshCoreError.timedOut("log in to Ridge Repeater")) {
            try await transport.login(to: Radio.ridgeNum, password: "slow")
        }

        // A command line goes out as text of type 3.
        link.respond(to: .sendTextMessage, with: [Radio.sent([4, 4, 4, 4], timeoutMilliseconds: 5_000)])
        try await transport.sendCommand("ver", to: Radio.ridgeNum)
        let command = try #require(link.sent(.sendTextMessage).last)
        #expect(command.prefix(3) == Data([2, 3, 0]))
        #expect(command.dropFirst(7) == Data(ridgePrefix + Array("ver".utf8)))
        await transport.disconnect()
    }

    @Test func statusTelemetryAndContactLinks() async throws {
        let (transport, link) = try await Self.connected()
        let ridgePrefix = Array(Radio.ridgeKey.prefix(6))

        link.respond(to: .sendStatusRequest, with: [Radio.sent([5, 5, 5, 5], timeoutMilliseconds: 5_000),
                                                    MeshCorePushTests.statusFrame(prefix: ridgePrefix, withErrors: true)])
        let status = try await transport.requestStatus(of: Radio.ridgeNum)
        #expect(status.uptimeSeconds == 86_400)
        #expect(link.sent(.sendStatusRequest) == [Data([27] + Radio.ridgeKey)])

        link.respond(to: .sendTelemetryRequest) { request in
            // Three zero bytes alone ask the radio about itself.
            request.count == 4
                ? [Data([0x8B, 0] + Array(Radio.myKey.prefix(6)) + [1, 0x74, 0x01, 0x9B])]
                : [Radio.sent([6, 6, 6, 6], timeoutMilliseconds: 5_000),
                   Data([0x8B, 0] + ridgePrefix + [1, 0x67, 0x00, 0xEB])]
        }
        #expect(try await transport.requestTelemetry(of: Radio.ridgeNum)
                == [MeshCoreLPPReading(channel: 1, value: .temperature(celsius: 23.5))])
        #expect(try await transport.requestTelemetry(of: Radio.myNum)
                == [MeshCoreLPPReading(channel: 1, value: .voltage(volts: 4.11))])
        #expect(link.sent(.sendTelemetryRequest) == [Data([39, 0, 0, 0] + Radio.ridgeKey), Data([39, 0, 0, 0])])

        link.respond(to: .exportContact, with: [Data([11, 0xDE, 0xAD, 0x01])])
        #expect(try await transport.exportContact(nil) == "meshcore://dead01")
        #expect(try await transport.exportContact(Radio.annNum) == "meshcore://dead01")
        #expect(link.sent(.exportContact) == [Data([17]), Data([17] + Radio.annKey)])

        link.respond(to: .importContact, with: [Radio.ok])
        let blob = Data(repeating: 0xAB, count: 100)
        try await transport.importContact("meshcore://" + blob.meshCoreHex)
        #expect(link.sent(.importContact) == [Data([18]) + blob])

        // A heard node is added whole and becomes a contact.
        link.respond(to: .addUpdateContact, with: [Radio.ok])
        let strangerKey = meshCoreTestKey([0x99, 0x88, 0x77, 0x66])
        let stranger = try #require(MeshCoreContact(frame: meshCoreContactFrame(code: 0x8A, key: strangerKey, name: "Far")))
        try await transport.addDiscovered(stranger)
        #expect(link.sent(.addUpdateContact).last?.count == 144)
        #expect(transport.contact(for: 0x9988_7766)?.name == "Far")

        link.respond(to: .setOtherParams, with: [Radio.ok])
        try await transport.setManualAddContacts(false)
        // The other three values are the ones the radio reported.
        #expect(link.sent(.setOtherParams) == [Data([38, 0, 0x15, 2, 1])])
        #expect(transport.selfInfo?.manualAddContacts == false)
        await transport.disconnect()
    }

    @Test func snapshotChangesAreAnnounced() async throws {
        let (transport, link) = try await Self.connected()
        let before = transport.revision
        var changes = transport.snapshotChanges().makeAsyncIterator()
        link.push(meshCoreContactFrame(code: 0x8A, key: meshCoreTestKey([1, 2, 3, 4]), name: "New"))
        let revision = await changes.next()
        #expect(try #require(revision) > before)
        #expect(transport.discovered.map(\.name) == ["New"])
        await transport.disconnect()
        // The stream ends with the link.
        while await changes.next() != nil {}
    }

    @Test func theLinkClosingEndsTheSession() async throws {
        let link = FakeMeshCoreLink()
        Radio.script(link)
        let transport = MeshCoreTransport(address: .meshCoreBluetooth(uuid: UUID()), link: link)
        let events = transport.events()
        try await transport.connect()
        await link.disconnect()
        var ended = false
        for await event in events {
            if case .disconnected = event { ended = true }
        }
        #expect(ended)
    }
}

@Suite struct MeshCoreAddressTests {

    @Test func addressesKeepTheirKindAndStoreUnderTheirOwnKeys() throws {
        let uuid = try #require(UUID(uuidString: "12345678-1234-1234-1234-123456789ABC"))
        let serial = DeviceAddress.meshCoreSerial(path: "/dev/cu.usbmodem1")
        let network = DeviceAddress.meshCoreTCP(host: "192.0.2.5", port: DeviceAddress.meshCoreDefaultTCPPort)
        let bluetooth = DeviceAddress.meshCoreBluetooth(uuid: uuid)

        #expect(serial.kind == .serial && network.kind == .tcp && bluetooth.kind == .bluetooth)
        #expect(serial.isMeshCore && network.isMeshCore && bluetooth.isMeshCore)
        #expect(!DeviceAddress.serial(path: "/dev/cu.usbmodem1").isMeshCore)
        #expect(!DeviceAddress.meshpoint(host: "h", port: 1).isMeshCore)
        #expect(serial.storageKey == "meshcore-serial:/dev/cu.usbmodem1")
        #expect(network.storageKey == "meshcore-tcp:192.0.2.5:5000")
        #expect(bluetooth.storageKey == "meshcore-ble:12345678-1234-1234-1234-123456789ABC")
        // A Meshtastic radio on the same port is a different device.
        #expect(serial.storageKey != DeviceAddress.serial(path: "/dev/cu.usbmodem1").storageKey)

        for address in [serial, network, bluetooth] {
            let encoded = try JSONEncoder().encode(address)
            #expect(try JSONDecoder().decode(DeviceAddress.self, from: encoded) == address)
        }
    }

    @Test func addressesStoredBeforeMeshCoreStillDecode() throws {
        // What the encoder wrote for the four original cases.
        let stored: [(json: String, address: DeviceAddress)] = [
            (#"{"serial":{"path":"/dev/cu.usbserial-0001"}}"#, .serial(path: "/dev/cu.usbserial-0001")),
            (#"{"tcp":{"host":"192.0.2.9","port":4403}}"#, .tcp(host: "192.0.2.9", port: 4403)),
            (#"{"bluetooth":{"uuid":"12345678-1234-1234-1234-123456789ABC"}}"#,
             .bluetooth(uuid: UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!)),
            (#"{"meshpoint":{"host":"gateway.local","port":8080}}"#, .meshpoint(host: "gateway.local", port: 8080)),
        ]
        for entry in stored {
            #expect(try JSONDecoder().decode(DeviceAddress.self, from: Data(entry.json.utf8)) == entry.address)
        }
    }

    @Test func knownDevicesRememberAMeshCoreRadio() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "meshdash-test-\(UUID().uuidString).sqlite")
        let store = try MeshStore(fileURL: url)
        let radio = DiscoveredDevice(address: .meshCoreTCP(host: "192.0.2.5", port: 5000), name: "MeshCore-Base", detail: "")
        let other = DiscoveredDevice(address: .tcp(host: "192.0.2.5", port: 5000), name: "Meshtastic", detail: "")
        try await store.rememberDevice(radio)
        try await store.rememberDevice(other)
        let known = try await store.knownDevices()
        #expect(Set(known.map(\.address)) == [radio.address, other.address])
        #expect(known.first { $0.address == radio.address }?.name == "MeshCore-Base")
    }
}
