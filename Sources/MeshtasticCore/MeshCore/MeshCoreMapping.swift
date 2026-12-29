import Foundation
import MeshtasticProtobufs

/// Translates MeshCore values into the protobufs the rest of MeshDash speaks,
/// and back. Pure functions; the transport decides when to use them.
enum MeshCoreMapping {

    // MARK: - Identity

    /// The sender given to a channel message whose author cannot be matched
    /// to exactly one contact. Channel messages carry a name, not a key, so
    /// there is no node to attribute them to; the name stays in the text.
    /// Node numbers below 4 are reserved in Meshtastic, so no real node has it.
    static let unknownChannelSender: UInt32 = 3
    static let unknownChannelSenderName = "Not in Contacts"

    static func nodeID(_ num: UInt32) -> String { String(format: "!%08x", num) }

    /// Node numbers that cannot stand for a contact: zero means "this radio"
    /// to the session, and the others are spoken for.
    static func isUsableNodeNum(_ num: UInt32) -> Bool {
        num != 0 && num != broadcastNodeNum && num != unknownChannelSender
    }

    /// MeshCore has one name; the short name is its first four characters.
    static func shortName(for name: String) -> String {
        String(name.trimmingCharacters(in: .whitespaces).prefix(4))
    }

    static func role(forTypeCode code: UInt8) -> Config.DeviceConfig.Role {
        switch MeshCoreContactType(rawValue: code) {
        case .repeater: .router
        case .sensor: .sensor
        case .chat, .roomServer, .none: .client
        }
    }

    static func user(num: UInt32, name: String, publicKey: Data, typeCode: UInt8) -> User {
        var user = User()
        user.id = nodeID(num)
        user.longName = name
        user.shortName = shortName(for: name)
        user.publicKey = publicKey
        user.role = role(forTypeCode: typeCode)
        return user
    }

    /// A position from MeshCore's degrees × 1e6, or nil when there is none
    /// (both zero) or the values are not a place on Earth.
    static func position(latitudeE6: Int32, longitudeE6: Int32, time: UInt32) -> Position? {
        guard latitudeE6 != 0 || longitudeE6 != 0,
              abs(Int64(latitudeE6)) <= 90_000_000, abs(Int64(longitudeE6)) <= 180_000_000 else { return nil }
        var position = Position()
        // Meshtastic stores degrees × 1e7.
        position.latitudeI = latitudeE6 * 10
        position.longitudeI = longitudeE6 * 10
        position.time = time
        return position
    }

    static func nodeInfo(for contact: MeshCoreContact, num: UInt32) -> NodeInfo {
        var info = NodeInfo()
        info.num = num
        info.user = user(num: num, name: contact.name, publicKey: contact.publicKey, typeCode: contact.typeCode)
        info.lastHeard = contact.lastAdvert
        if let position = position(latitudeE6: contact.latitudeE6, longitudeE6: contact.longitudeE6,
                                   time: contact.lastAdvert) {
            info.position = position
        }
        if let route = contact.route { info.hopsAway = UInt32(route.hops) }
        info.isFavorite = contact.isFavourite
        return info
    }

    static func selfNodeInfo(_ me: MeshCoreSelfInfo, num: UInt32, now: UInt32) -> NodeInfo {
        var info = NodeInfo()
        info.num = num
        info.user = user(num: num, name: me.name, publicKey: me.publicKey, typeCode: me.advertType)
        info.lastHeard = now
        if let position = position(latitudeE6: me.latitudeE6, longitudeE6: me.longitudeE6, time: now) {
            info.position = position
        }
        return info
    }

    /// The node that stands in for channel senders who are not contacts.
    static func unknownSenderNodeInfo() -> NodeInfo {
        var user = User()
        user.id = nodeID(unknownChannelSender)
        user.longName = unknownChannelSenderName
        user.shortName = "?"
        // There is no key behind it, so it cannot be written to.
        user.isUnmessagable = true
        var info = NodeInfo()
        info.num = unknownChannelSender
        info.user = user
        return info
    }

    static func metadata(device: MeshCoreDeviceInfo?) -> DeviceMetadata {
        var metadata = DeviceMetadata()
        if let device {
            metadata.firmwareVersion = device.version.isEmpty
                ? "MeshCore firmware \(device.firmwareCode)"
                : device.version
        } else {
            metadata.firmwareVersion = "MeshCore"
        }
        metadata.role = .client
        metadata.hasBluetooth_p = true
        // A MeshCore radio can reboot but has no shutdown command.
        metadata.canShutdown = false
        return metadata
    }

    // MARK: - Radio settings

    /// Bandwidth the way Meshtastic stores it: whole kHz, with 31 standing
    /// for 31.25 and 62 for 62.5.
    static func bandwidthCode(forHz hz: UInt32) -> UInt32 {
        switch hz {
        case 31_250: 31
        case 62_500: 62
        default: UInt32((Double(hz) / 1000).rounded())
        }
    }

    /// The reverse. A code that still matches what the radio reported keeps
    /// the radio's exact value, so a narrow bandwidth such as 41.7 kHz that
    /// the code can only round is not changed by saving something else.
    static func bandwidthHz(forCode code: UInt32, current: UInt32) -> UInt32 {
        if code == bandwidthCode(forHz: current) { return current }
        switch code {
        case 31: return 31_250
        case 62: return 62_500
        default: return UInt32(clamping: UInt64(code) * 1000)
        }
    }

    static func loRaConfig(from me: MeshCoreSelfInfo) -> Config.LoRaConfig {
        var lora = Config.LoRaConfig()
        // MeshCore has no presets and no regions: the four values are set by hand.
        lora.usePreset = false
        lora.overrideFrequency = Float(Double(me.frequencyKHz) / 1000)
        lora.bandwidth = bandwidthCode(forHz: me.bandwidthHz)
        lora.spreadFactor = UInt32(me.spreadingFactor)
        lora.codingRate = UInt32(me.codingRate)
        lora.txPower = Int32(me.txPower)
        lora.txEnabled = true
        return lora
    }

    static func frequencyKHz(fromMHz value: Float) -> UInt32? {
        guard value.isFinite, value > 0, value < 100_000 else { return nil }
        return UInt32((Double(value) * 1000).rounded())
    }

    /// The settings sections a MeshCore radio has something to say about.
    static func configs(selfInfo me: MeshCoreSelfInfo, device: MeshCoreDeviceInfo?) -> [Config] {
        var deviceConfig = Config()
        deviceConfig.device.role = role(forTypeCode: me.advertType)

        var lora = Config()
        lora.lora = loRaConfig(from: me)

        var position = Config()
        position.position.fixedPosition = me.hasPosition

        var bluetooth = Config()
        bluetooth.bluetooth.enabled = true
        bluetooth.bluetooth.mode = .fixedPin
        bluetooth.bluetooth.fixedPin = device?.blePIN ?? 0

        return [deviceConfig, lora, position, bluetooth]
    }

    static func config(_ type: AdminMessage.ConfigType, selfInfo me: MeshCoreSelfInfo,
                       device: MeshCoreDeviceInfo?) -> Config? {
        let all = configs(selfInfo: me, device: device)
        switch type {
        case .deviceConfig: return all[0]
        case .loraConfig: return all[1]
        case .positionConfig: return all[2]
        case .bluetoothConfig: return all[3]
        default: return nil
        }
    }

    // MARK: - Channels

    static func channel(from channel: MeshCoreChannel) -> Channel {
        var settings = ChannelSettings()
        settings.name = channel.name
        if !channel.isEmpty { settings.psk = channel.secret }
        var result = Channel()
        result.index = Int32(channel.index)
        result.settings = settings
        // Slot 0 is always the primary; another slot is in use when it has a name.
        result.role = channel.index == 0 ? .primary : (channel.name.isEmpty ? .disabled : .secondary)
        return result
    }

    enum ChannelProblem: Error, Equatable {
        case badIndex
        /// The key is not 16 bytes and the name is not a hashtag to derive one from.
        case unusableKey(name: String, keyBytes: Int)
    }

    /// Turns a Meshtastic channel into what SET_CHANNEL takes.
    static func meshCoreChannel(from channel: Channel) -> Result<MeshCoreChannel, ChannelProblem> {
        guard let index = UInt8(exactly: channel.index) else { return .failure(.badIndex) }
        if channel.role == .disabled {
            // Clearing a slot: no name and an all-zero secret.
            return .success(MeshCoreChannel(index: index, name: "",
                                            secret: Data(count: MeshCoreProtocol.secretLength)))
        }
        let name = channel.settings.name
        let key = channel.settings.psk
        if key.count == MeshCoreProtocol.secretLength {
            return .success(MeshCoreChannel(index: index, name: name, secret: key))
        }
        if let derived = MeshCoreChannelSecret.derive(fromName: name) {
            return .success(MeshCoreChannel(index: index, name: name, secret: derived))
        }
        return .failure(.unusableKey(name: name, keyBytes: key.count))
    }

    // MARK: - Messages

    /// FNV-1a over the parts of a message that are the same every time the
    /// radio hands it over, so a replay updates the stored message and does
    /// not add another.
    static func messageID(_ parts: [Data]) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for part in parts {
            for byte in part {
                hash ^= UInt32(byte)
                hash = hash &* 16_777_619
            }
            // A separator, so ("ab","c") and ("a","bc") differ.
            hash ^= 0x1F
            hash = hash &* 16_777_619
        }
        return hash == 0 ? 1 : hash
    }

    private static func littleEndian(_ value: UInt32) -> Data {
        var data = Data()
        data.appendLE(value)
        return data
    }

    private static func textPacket(id: UInt32, from: UInt32, to: UInt32, channel: UInt32,
                                   text: String, message: MeshCoreIncomingMessage) -> MeshPacket {
        var data = DataMessage()
        data.portnum = .textMessageApp
        data.payload = Data(text.utf8)

        var packet = MeshPacket()
        packet.id = id
        packet.from = from
        packet.to = to
        packet.channel = channel
        packet.rxTime = message.timestamp
        if let snr = message.snr { packet.rxSnr = snr }
        // The session reads hops as the difference of these two.
        if let hops = message.hops, hops > 0 {
            packet.hopStart = UInt32(hops)
            packet.hopLimit = 0
        }
        packet.decoded = data
        return packet
    }

    /// A direct message as a packet from its sender to this radio. Replies to
    /// CLI commands (type 1) arrive the same way and are delivered as text.
    static func directPacket(_ message: MeshCoreIncomingMessage, myNodeNum: UInt32) -> MeshPacket? {
        guard case .contact(let prefix) = message.origin, !message.text.isEmpty else { return nil }
        let sender = MeshCoreProtocol.nodeNum(forKey: prefix)
        guard sender != 0 else { return nil }
        let id = messageID([Data("dm".utf8), prefix, littleEndian(message.timestamp), Data(message.text.utf8)])
        return textPacket(id: id, from: sender, to: myNodeNum, channel: 0, text: message.text, message: message)
    }

    /// Splits `name: text` on the first ": ". Nil when there is no such
    /// separator or either side would be empty.
    static func splitChannelText(_ text: String) -> (name: String, body: String)? {
        guard let range = text.range(of: ": ") else { return nil }
        let name = String(text[..<range.lowerBound])
        let body = String(text[range.upperBound...])
        guard !name.isEmpty, !body.isEmpty else { return nil }
        return (name, body)
    }

    /// Decides who a channel message is from and what text to show.
    ///
    /// The author is the one contact with exactly the name in front of the
    /// text. With no such contact, or more than one, the whole text is kept
    /// and the sender is the stand-in for people who are not contacts.
    static func attributeChannelText(_ text: String, namesToNodes: [String: [UInt32]]) -> (sender: UInt32, text: String) {
        if let parts = splitChannelText(text), let nodes = namesToNodes[parts.name], nodes.count == 1 {
            return (nodes[0], parts.body)
        }
        return (unknownChannelSender, text)
    }

    /// A channel message as a broadcast on that channel.
    static func channelPacket(_ message: MeshCoreIncomingMessage, sender: UInt32, text: String) -> MeshPacket? {
        guard case .channel(let index) = message.origin, !text.isEmpty, index < 8 else { return nil }
        // Seeded on the text as received, so the id does not depend on who
        // happens to be a contact at the time.
        let id = messageID([Data("ch".utf8), Data([index]), littleEndian(message.timestamp), Data(message.text.utf8)])
        return textPacket(id: id, from: sender, to: broadcastNodeNum, channel: UInt32(index), text: text,
                          message: message)
    }

    // MARK: - Routing, admin and traceroute replies

    /// The routing packet a Meshtastic radio would produce about a sent
    /// packet: an acknowledgement when `error` is `.none`, a failure otherwise.
    static func routingPacket(requestID: UInt32, error: Routing.Error, from: UInt32, to: UInt32) -> MeshPacket {
        var routing = Routing()
        routing.errorReason = error

        var data = DataMessage()
        data.portnum = .routingApp
        data.requestID = requestID
        data.payload = (try? routing.serializedData()) ?? Data()

        var packet = MeshPacket()
        packet.id = MeshRadio.makePacketID()
        packet.from = from
        packet.to = to
        packet.decoded = data
        return packet
    }

    /// An admin answer from this radio to itself, as the session expects one.
    static func adminPacket(_ message: AdminMessage, requestID: UInt32, node: UInt32) -> MeshPacket {
        var data = DataMessage()
        data.portnum = .adminApp
        data.requestID = requestID
        data.payload = (try? message.serializedData()) ?? Data()

        var packet = MeshPacket()
        packet.id = MeshRadio.makePacketID()
        packet.from = node
        packet.to = node
        packet.decoded = data
        return packet
    }

    /// A traceroute answer built from TRACE_DATA.
    ///
    /// `route` lists the repeaters on the way out and `snrTowards` how well
    /// each heard the trace. `snrBack` holds the one figure MeshCore gives for
    /// the way back: how well this radio heard it return. SNR travels scaled
    /// by four, as in MeshCore.
    static func traceroutePacket(_ trace: MeshCoreTrace, requestID: UInt32, target: UInt32, myNodeNum: UInt32,
                                 nodeForHash: (Data) -> UInt32) -> MeshPacket {
        func scaled(_ snr: Float) -> Int32 { Int32((snr * 4).rounded()) }

        var discovery = RouteDiscovery()
        discovery.route = trace.hashes.map(nodeForHash)
        discovery.snrTowards = trace.hopSNRs.map(scaled)
        if let final = trace.finalSNR { discovery.snrBack = [scaled(final)] }

        var data = DataMessage()
        data.portnum = .tracerouteApp
        data.requestID = requestID
        data.payload = (try? discovery.serializedData()) ?? Data()

        var packet = MeshPacket()
        packet.id = MeshRadio.makePacketID()
        packet.from = target
        packet.to = myNodeNum
        packet.decoded = data
        return packet
    }

    /// The node number shown for a repeater hash that matches no contact, or
    /// more than one: the hash itself, so `!000000a1` names hash `a1`.
    static func nodeNum(forUnmatchedHash hash: Data) -> UInt32 {
        hash.prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    // MARK: - Telemetry

    /// A lithium cell runs from about 4.2 V full to 3.3 V empty; the percent
    /// is a straight line between the two.
    static let batteryEmptyMillivolts = 3300.0
    static let batteryFullMillivolts = 4200.0

    static func batteryPercent(millivolts: UInt16) -> UInt32 {
        let fraction = (Double(millivolts) - batteryEmptyMillivolts) / (batteryFullMillivolts - batteryEmptyMillivolts)
        return UInt32((min(max(fraction, 0), 1) * 100).rounded())
    }

    private static func telemetryPacket(from node: UInt32, time: UInt32, _ fill: (inout Telemetry) -> Void) -> MeshPacket {
        var telemetry = Telemetry()
        telemetry.time = time
        fill(&telemetry)

        var data = DataMessage()
        data.portnum = .telemetryApp
        data.payload = (try? telemetry.serializedData()) ?? Data()

        var packet = MeshPacket()
        packet.id = MeshRadio.makePacketID()
        packet.from = node
        packet.to = broadcastNodeNum
        packet.rxTime = time
        packet.decoded = data
        return packet
    }

    /// This radio's own battery reading as a device-metrics packet.
    static func batteryPacket(_ battery: MeshCoreBattery, from node: UInt32, time: UInt32) -> MeshPacket {
        telemetryPacket(from: node, time: time) {
            var metrics = DeviceMetrics()
            metrics.voltage = Float(battery.volts)
            metrics.batteryLevel = batteryPercent(millivolts: battery.millivolts)
            $0.deviceMetrics = metrics
        }
    }

    /// Sensor readings as the packets a Meshtastic node would send: device
    /// metrics for a voltage, environment metrics for the weather values, and
    /// a position for a GPS fix. The first reading of each kind is used.
    static func telemetryPackets(_ readings: [MeshCoreLPPReading], from node: UInt32, time: UInt32) -> [MeshPacket] {
        var device = DeviceMetrics()
        var hasDevice = false
        var environment = EnvironmentMetrics()
        var hasTemperature = false, hasHumidity = false, hasPressure = false
        var fix: Position?

        for reading in readings {
            switch reading.value {
            case .voltage(let volts):
                if !hasDevice { device.voltage = Float(volts); hasDevice = true }
            case .temperature(let celsius):
                if !hasTemperature { environment.temperature = Float(celsius); hasTemperature = true }
            case .humidity(let percent):
                if !hasHumidity { environment.relativeHumidity = Float(percent); hasHumidity = true }
            case .barometer(let hectopascals):
                if !hasPressure { environment.barometricPressure = Float(hectopascals); hasPressure = true }
            case .current:
                // Kept in the readings the caller gets; Meshtastic's metrics
                // have no field with a matching meaning.
                break
            case .gps(let latitude, let longitude, let altitude):
                guard fix == nil, abs(latitude) <= 90, abs(longitude) <= 180,
                      latitude != 0 || longitude != 0 else { break }
                var position = Position()
                position.latitudeI = Int32((latitude * 1e7).rounded())
                position.longitudeI = Int32((longitude * 1e7).rounded())
                position.altitude = Int32(altitude.rounded())
                position.time = time
                fix = position
            }
        }

        var packets: [MeshPacket] = []
        if hasDevice {
            packets.append(telemetryPacket(from: node, time: time) { $0.deviceMetrics = device })
        }
        if hasTemperature || hasHumidity || hasPressure {
            packets.append(telemetryPacket(from: node, time: time) { $0.environmentMetrics = environment })
        }
        if let fix {
            packets.append(positionPacket(fix, from: node))
        }
        return packets
    }

    /// Wraps a position as a mesh packet, so a node that has moved gets a
    /// point on its track the same way it would from a Meshtastic radio.
    static func positionPacket(_ position: Position, from node: UInt32) -> MeshPacket {
        var data = DataMessage()
        data.portnum = .positionApp
        data.payload = (try? position.serializedData()) ?? Data()

        var packet = MeshPacket()
        packet.id = MeshRadio.makePacketID()
        packet.from = node
        packet.to = broadcastNodeNum
        packet.rxTime = position.time
        packet.decoded = data
        return packet
    }
}
