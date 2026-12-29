import Foundation
import Synchronization
import Testing
@testable import MeshtasticCore
import MeshtasticProtobufs

/// A link with no radio behind it: it records what the app sends and lets a
/// test play the radio's side.
final class FakeTransport: MeshTransport, @unchecked Sendable {
    let address: DeviceAddress
    private struct State {
        var continuation: AsyncStream<TransportEvent>.Continuation?
        var sent: [ToRadio] = []
        var failSends = false
    }
    private let state = Mutex(State())

    init(address: DeviceAddress = .tcp(host: "test", port: 4403)) { self.address = address }

    func events() -> AsyncStream<TransportEvent> {
        AsyncStream { continuation in state.withLock { $0.continuation = continuation } }
    }
    func connect() async throws { emit(.connected) }
    func send(_ toRadio: Data) async throws {
        if state.withLock({ $0.failSends }) { throw TransportError.writeFailed("link is down") }
        let message = try ToRadio(serializedBytes: toRadio)
        state.withLock { $0.sent.append(message) }
    }
    func disconnect() async {
        let stream = state.withLock { s -> AsyncStream<TransportEvent>.Continuation? in
            defer { s.continuation = nil }
            return s.continuation
        }
        stream?.yield(.disconnected(nil))
        stream?.finish()
    }

    var sent: [ToRadio] { state.withLock { $0.sent } }
    var failSends: Bool {
        get { state.withLock { $0.failSends } }
        set { state.withLock { $0.failSends = newValue } }
    }
    private func emit(_ event: TransportEvent) { state.withLock { $0.continuation }?.yield(event) }

    func feed(_ message: FromRadio) { emit(.payload(try! message.serializedData())) }

    /// The nonce of the latest configuration request the app sent.
    var configNonce: UInt32? {
        sent.last(where: { $0.wantConfigID != 0 })?.wantConfigID
    }

    /// Admin messages the app sent, with the node each was addressed to.
    var adminMessages: [(to: UInt32, message: AdminMessage)] {
        sent.compactMap { toRadio in
            guard case .packet(let packet) = toRadio.payloadVariant, packet.decoded.portnum == .adminApp,
                  let message = try? AdminMessage(serializedBytes: packet.decoded.payload) else { return nil }
            return (packet.to, message)
        }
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
        try await Task.sleep(for: .milliseconds(10))
    }
}

/// Plays a radio through its opening exchange.
@MainActor
private struct Rig {
    let session: MeshSession
    var transports: [FakeTransport] = []

    init() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "meshdash-test-\(UUID().uuidString).sqlite")
        session = MeshSession(store: try MeshStore(fileURL: url))
        session.automaticallyReconnects = false
    }

    /// Connects to a radio whose own node number is `num` and which knows `others`.
    mutating func connect(num: UInt32, host: String, region: Config.LoRaConfig.RegionCode = .us,
                          others: [UInt32] = [], channelName: String = "LongFast") async throws -> FakeTransport {
        let transport = FakeTransport(address: .tcp(host: host, port: 4403))
        transports.append(transport)
        session.makeTransport = { _ in transport }
        await session.connect(to: DiscoveredDevice(address: transport.address, name: host, detail: ""))
        try await eventually("config request") { transport.configNonce != nil }

        var info = FromRadio(); info.myInfo.myNodeNum = num
        transport.feed(info)
        for node in [num] + others {
            var message = FromRadio()
            message.nodeInfo.num = node
            message.nodeInfo.user.longName = "Node \(node)"
            message.nodeInfo.user.shortName = "N\(node)"
            transport.feed(message)
        }
        var config = FromRadio(); config.config.lora.region = region; config.config.lora.txEnabled = true
        config.config.lora.hopLimit = 3
        transport.feed(config)
        var channel = FromRadio()
        channel.channel.index = 0; channel.channel.role = .primary; channel.channel.settings.name = channelName
        transport.feed(channel)
        var done = FromRadio(); done.configCompleteID = transport.configNonce!
        transport.feed(done)
        let session = session
        try await eventually("sync") { session.isConnected }
        return transport
    }
}

private func packet(from: UInt32, to: UInt32, port: PortNum, payload: Data, requestID: UInt32 = 0,
                    id: UInt32 = UInt32.random(in: 1...UInt32.max)) -> FromRadio {
    var message = FromRadio()
    message.packet.from = from
    message.packet.to = to
    message.packet.id = id
    message.packet.decoded.portnum = port
    message.packet.decoded.payload = payload
    message.packet.decoded.requestID = requestID
    return message
}

@MainActor
@Suite struct SessionBehaviorTests {

    @Test func connectingToAnotherRadioStartsFromNothing() async throws {
        var rig = try Rig()
        _ = try await rig.connect(num: 1, host: "a", others: [10, 11], channelName: "Alpha")
        let session = rig.session
        #expect(session.nodes.keys.sorted() == [1, 10, 11])
        let generation = session.radioGeneration

        _ = try await rig.connect(num: 2, host: "b", region: .eu868, others: [20], channelName: "Bravo")
        #expect(session.myNodeNum == 2)
        #expect(session.nodes.keys.sorted() == [2, 20])
        #expect(session.channels.map(\.settings.name) == ["Bravo"])
        #expect(session.loraConfig.region == .eu868)
        #expect(session.radioGeneration > generation)
    }

    @Test func remoteSettingsStayWithTheRemoteNode() async throws {
        var rig = try Rig()
        let transport = try await rig.connect(num: 1, host: "a", others: [99, 77])
        let session = rig.session

        // An answer nobody asked for must not replace this radio's settings.
        var stray = AdminMessage(); stray.getConfigResponse.lora.region = .jp
        transport.feed(packet(from: 77, to: 1, port: .adminApp, payload: try stray.serializedData()))
        var marker = FromRadio(); marker.queueStatus.free = 7
        transport.feed(marker)
        try await eventually("stray answer handled") { session.queueStatus?.free == 7 }
        #expect(session.loraConfig.region == .us)
        #expect(!session.isEditingRemoteNode)

        await session.refreshAllSettings(for: 99)
        #expect(session.loraConfig.region == .us, "nothing changes until the remote node answers")

        var answer = AdminMessage()
        answer.getConfigResponse.lora.region = .eu868
        answer.sessionPasskey = Data([1, 2, 3, 4])
        transport.feed(packet(from: 99, to: 1, port: .adminApp, payload: try answer.serializedData()))
        try await eventually("remote settings") { session.configNode == 99 }
        #expect(session.loraConfig.region == .eu868)

        // A section the remote node has not sent cannot be saved to it.
        #expect(await session.save(config: { var c = Config(); c.device.role = .router; return c }()) == false)

        // A section it did send is saved back to it, not to this radio.
        var lora = session.loraConfig; lora.hopLimit = 5
        #expect(await session.save(config: { var c = Config(); c.lora = lora; return c }()))
        let write = try #require(transport.adminMessages.last { $0.message.setConfig.lora.hopLimit == 5 })
        #expect(write.to == 99)
        #expect(write.message.sessionPasskey == Data([1, 2, 3, 4]))

        await session.endRemoteEditing()
        #expect(!session.isEditingRemoteNode)
    }

    @Test func aFailedSaveChangesNothing() async throws {
        var rig = try Rig()
        let transport = try await rig.connect(num: 1, host: "a", others: [10])
        let session = rig.session
        transport.failSends = true

        var channel = Channel(); channel.index = 0; channel.role = .primary; channel.settings.name = "Changed"
        #expect(await session.saveChannels([channel]) == false)
        #expect(session.channels.map(\.settings.name) == ["LongFast"])

        await session.removeNode(10)
        #expect(session.nodes[10] != nil)

        #expect(await session.sendMessage("hello", to: .channel(0)) == false)
        #expect(session.messages.last?.status == .failed)
    }

    @Test func aDirectMessageIsDeliveredOnlyWhenTheRecipientSaysSo() async throws {
        var rig = try Rig()
        let transport = try await rig.connect(num: 1, host: "a", others: [10, 11])
        let session = rig.session
        #expect(await session.sendMessage("hi", to: .direct(10)))
        let id = try #require(session.messages.last?.id)
        let ack = try Routing().serializedData()

        transport.feed(packet(from: 11, to: 1, port: .routingApp, payload: ack, requestID: id))
        try await eventually("relay") { session.message(id)?.status == .relayed }

        transport.feed(packet(from: 10, to: 1, port: .routingApp, payload: ack, requestID: id))
        try await eventually("delivery") { session.message(id)?.status == .delivered }

        // A late rebroadcast does not undo the recipient's confirmation.
        transport.feed(packet(from: 11, to: 1, port: .routingApp, payload: ack, requestID: id))
        var marker = FromRadio(); marker.queueStatus.free = 3
        transport.feed(marker)
        try await eventually("marker") { session.queueStatus?.free == 3 }
        #expect(session.message(id)?.status == .delivered)
    }

    @Test func someoneElsesTracerouteIsNotAResult() async throws {
        var rig = try Rig()
        let transport = try await rig.connect(num: 1, host: "a", others: [10])
        let session = rig.session
        var route = RouteDiscovery(); route.route = [5]
        transport.feed(packet(from: 10, to: 1, port: .tracerouteApp, payload: try route.serializedData()))
        var marker = FromRadio(); marker.queueStatus.free = 9
        transport.feed(marker)
        try await eventually("marker") { session.queueStatus?.free == 9 }
        #expect(session.traceroutes.isEmpty)
    }

    @Test func speedAndHeadingUseTheProtocolsUnits() async throws {
        var rig = try Rig()
        let transport = try await rig.connect(num: 1, host: "a", others: [10])
        let session = rig.session
        var position = Position()
        position.latitudeI = 377_400_000; position.longitudeI = -1_195_900_000
        position.groundSpeed = 50          // km/h
        position.groundTrack = 9_000       // hundredths of a degree
        position.time = 1_800_000_000
        transport.feed(packet(from: 10, to: 0xFFFF_FFFF, port: .positionApp, payload: try position.serializedData()))
        try await eventually("position") { session.nodes[10]?.position?.latitudeI == 377_400_000 }
        var history: [PositionSample] = []
        for _ in 0..<100 where history.isEmpty {
            history = await session.positionHistory(for: 10)
            if history.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        }
        let sample = try #require(history.last)
        #expect(sample.speedKmH == 50)
        #expect(sample.headingDegrees == 90)
    }

    @Test func coordinatesAreChecked() {
        #expect(MeshSession.isValidCoordinate(latitude: 37.74, longitude: -119.59))
        #expect(!MeshSession.isValidCoordinate(latitude: 500, longitude: 0))
        #expect(!MeshSession.isValidCoordinate(latitude: .nan, longitude: 0))
        #expect(!MeshSession.isValidCoordinate(latitude: 0, longitude: .infinity))
    }
}

@Suite struct RadioLinkTests {

    @Test func aDeviceThatNeverAnswersIsGivenUpOn() async throws {
        let transport = FakeTransport()
        let radio = MeshRadio(transport: transport, handshakeSilenceLimit: .milliseconds(200))
        var failure: TransportError?
        var sawEnd = false
        for await event in try await radio.connect() {
            if case .disconnected(let error) = event { failure = error; sawEnd = true }
        }
        #expect(sawEnd)
        #expect(failure?.localizedDescription.contains("did not answer as a Meshtastic radio") == true)
    }

    @Test func aRadioThatAnswersIsNotGivenUpOn() async throws {
        let transport = FakeTransport()
        let radio = MeshRadio(transport: transport, handshakeSilenceLimit: .milliseconds(200))
        let events = try await radio.connect()
        var configured = false
        for await event in events {
            switch event {
            case .linkUp:
                _ = Task {
                    while transport.configNonce == nil { try await Task.sleep(for: .milliseconds(5)) }
                    var done = FromRadio(); done.configCompleteID = transport.configNonce!
                    transport.feed(done)
                    try await Task.sleep(for: .milliseconds(600))
                    await radio.disconnect()
                }
            case .configComplete:
                configured = true
            case .disconnected(let error):
                #expect(error == nil)
            default:
                break
            }
        }
        #expect(configured)
    }

    @Test func framesSurviveNoiseAndSplitting() {
        var decoder = FrameDecoder()
        let payload = Data([1, 2, 3, 4, 5])
        let stream = Data("boot log\n".utf8) + StreamFraming.frame(payload) + StreamFraming.frame(payload)
        var payloads: [Data] = []
        var text = ""
        for byte in stream {
            let output = decoder.consume(Data([byte]))
            payloads += output.payloads
            text += output.debugText
        }
        #expect(payloads == [payload, payload])
        #expect(text == "boot log\n")
    }
}
