import Foundation
import MeshtasticProtobufs

/// Translates Meshpoint's JSON into the protobufs the rest of MeshDash speaks.
enum MeshpointMapping {

    // MARK: - Identifiers

    /// Parses the node id forms Meshpoint emits: `!4358aef0`, `0x4358aef0`,
    /// bare hex, or a bare decimal number.
    ///
    /// A `!` or `0x` prefix, or any a–f digit, means hex. A string of digits
    /// alone is decimal — trying hex first would misread every decimal id under
    /// 100,000,000 — except for the one shape decimal never takes: exactly
    /// eight digits with a leading zero, which is a zero-padded hex id.
    static func nodeNum(from identifier: String?) -> UInt32? {
        guard var text = identifier?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !text.isEmpty else { return nil }
        var isHex = false
        if text.hasPrefix("!") { text.removeFirst(); isHex = true }
        if text.hasPrefix("0x") { text.removeFirst(2); isHex = true }
        guard !text.isEmpty, text.utf8.allSatisfy({ byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }) else { return nil }

        let allDigits = text.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        if !allDigits || (text.count == 8 && text.hasPrefix("0")) { isHex = true }
        return isHex ? UInt32(text, radix: 16) : UInt32(text, radix: 10)
    }

    // MARK: - Checked numeric conversions

    // Everything below comes from a server, so none of it may reach a trapping
    // initializer: NaN, infinity and out-of-range values are rejected or
    // clamped here instead.

    static func uint32(clamping value: Double?) -> UInt32? {
        guard let value, value.isFinite else { return nil }
        return UInt32(min(max(value.rounded(), 0), Double(UInt32.max)))
    }

    static func uint32(clamping value: Int?) -> UInt32? {
        value.map { UInt32(clamping: $0) }
    }

    static func int32(clamping value: Double?) -> Int32? {
        guard let value, value.isFinite else { return nil }
        return Int32(min(max(value.rounded(), Double(Int32.min)), Double(Int32.max)))
    }

    static func int(clamping value: Double?) -> Int? {
        guard let value, value.isFinite else { return nil }
        return Int(min(max(value.rounded(), -1e15), 1e15))
    }

    static func float(_ value: Double?) -> Float? {
        guard let value, value.isFinite else { return nil }
        return Float(value)
    }

    /// Seconds since 1970 for a protobuf `fixed32` time field.
    static func epochSeconds(_ date: Date?) -> UInt32? {
        uint32(clamping: date?.timeIntervalSince1970)
    }

    /// The gateway's own node number: the numeric field when it holds one,
    /// otherwise the `!aabbccdd` form beside it. Nil when neither is usable.
    static func gatewayNodeNum(from transmit: MeshpointAPI.TransmitConfig?) -> UInt32? {
        if let number = transmit?.node_id.flatMap(UInt32.init(exactly:)), number != 0 { return number }
        guard var text = transmit?.node_id_hex?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return nil
        }
        // This field is hex by definition, prefixed or not.
        if text.hasPrefix("!") { text.removeFirst() }
        if text.hasPrefix("0x") { text.removeFirst(2) }
        guard let number = UInt32(text, radix: 16), number != 0 else { return nil }
        return number
    }

    /// Meshpoint keys broadcast conversations as `broadcast:meshtastic:<index>`.
    static func channelIndex(fromConversation identifier: String) -> Int? {
        guard identifier.hasPrefix("broadcast:") else { return nil }
        let parts = identifier.split(separator: ":")
        guard parts.count >= 2, parts[1] == "meshtastic" else { return nil }
        return parts.count >= 3 ? Int(parts[2]) ?? 0 : 0
    }

    /// Packet ids arrive as strings and are sometimes hex, sometimes decimal.
    /// A stable fallback keeps replayed history from colliding in the store.
    static func packetID(_ raw: String?, fallbackSeed: String) -> UInt32 {
        if let raw, !raw.isEmpty, let parsed = nodeNum(from: raw), parsed != 0 {
            return parsed
        }
        // FNV-1a over the seed: deterministic, so re-syncing does not duplicate.
        var hash: UInt32 = 2_166_136_261
        for byte in fallbackSeed.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash == 0 ? 1 : hash
    }

    // MARK: - Configuration

    static func loRaConfig(from configuration: MeshpointAPI.Configuration) -> Config {
        var lora = Config.LoRaConfig()
        if let region = configuration.radio?.region, let code = regionCode(region) {
            lora.region = code
        }
        if let preset = configuration.radio?.current_preset, let modem = modemPreset(preset) {
            lora.usePreset = true
            lora.modemPreset = modem
        } else {
            lora.usePreset = false
            lora.spreadFactor = uint32(clamping: configuration.radio?.spreading_factor) ?? 0
            lora.bandwidth = uint32(clamping: configuration.radio?.bandwidth_khz) ?? 0
        }
        lora.txEnabled = configuration.transmit?.enabled ?? false
        lora.txPower = Int32(clamping: configuration.transmit?.tx_power_dbm ?? 0)
        lora.hopLimit = uint32(clamping: configuration.transmit?.hop_limit) ?? 3
        if let frequency = float(configuration.radio?.frequency_mhz) {
            lora.overrideFrequency = frequency
        }
        var config = Config()
        config.lora = lora
        return config
    }

    /// Meshpoint uses the Meshtastic region identifiers verbatim ("US", "EU_868",
    /// "TH"). The Swift case names drop the underscores, so they cannot be
    /// turned back into the gateway's spelling; this one table serves both
    /// directions.
    static let regionNames: [(code: Config.LoRaConfig.RegionCode, name: String)] = [
        (.us, "US"), (.eu433, "EU_433"), (.eu868, "EU_868"), (.cn, "CN"), (.jp, "JP"),
        (.anz, "ANZ"), (.kr, "KR"), (.tw, "TW"), (.ru, "RU"), (.in, "IN"),
        (.nz865, "NZ_865"), (.th, "TH"), (.lora24, "LORA_24"), (.ua433, "UA_433"),
        (.ua868, "UA_868"), (.my433, "MY_433"), (.my919, "MY_919"), (.sg923, "SG_923"),
        (.ph433, "PH_433"), (.ph868, "PH_868"), (.ph915, "PH_915"), (.anz433, "ANZ_433"),
        (.kz433, "KZ_433"), (.kz863, "KZ_863"), (.np865, "NP_865"), (.br902, "BR_902"),
        (.itu12M, "ITU1_2M"), (.itu22M, "ITU2_2M"), (.eu866, "EU_866"), (.eu874, "EU_874"),
        (.eu917, "EU_917"), (.euN868, "EU_N_868"), (.itu32M, "ITU3_2M"),
        (.itu170Cm, "ITU1_70CM"), (.itu270Cm, "ITU2_70CM"), (.itu370Cm, "ITU3_70CM"),
        (.itu2125Cm, "ITU2_125CM"),
    ]

    /// Tolerates a missing underscore or different case ("eu868").
    static func regionCode(_ raw: String) -> Config.LoRaConfig.RegionCode? {
        func normalize(_ text: String) -> String {
            text.replacingOccurrences(of: "_", with: "").lowercased()
        }
        let wanted = normalize(raw.trimmingCharacters(in: .whitespaces))
        return regionNames.first { normalize($0.name) == wanted }?.code
    }

    /// The gateway's spelling of a region, for writing it back. Nil for
    /// `unset` and for a region this build does not know.
    static func regionName(_ code: Config.LoRaConfig.RegionCode) -> String? {
        regionNames.first { $0.code == code }?.name
    }

    static func modemPreset(_ raw: String) -> Config.LoRaConfig.ModemPreset? {
        let normalized = raw.replacingOccurrences(of: "_", with: "").lowercased()
        for preset in Config.LoRaConfig.ModemPreset.allCases {
            if case .UNRECOGNIZED = preset { continue }
            if String(describing: preset).lowercased() == normalized { return preset }
        }
        return nil
    }

    /// The reverse mapping, for writing a preset back to the gateway.
    static func presetName(_ preset: Config.LoRaConfig.ModemPreset) -> String {
        // Meshpoint expects the firmware's SCREAMING_SNAKE spelling.
        var result = ""
        for character in String(describing: preset) {
            if character.isUppercase, !result.isEmpty { result.append("_") }
            result.append(Character(character.uppercased()))
        }
        return result
    }

    static func channels(from configuration: MeshpointAPI.Configuration) -> [Channel] {
        let entries = configuration.channels ?? []
        guard !entries.isEmpty else {
            var channel = Channel()
            channel.index = 0
            channel.role = .primary
            return [channel]
        }
        var seen = Set<Int32>()
        return entries.enumerated().compactMap { offset, entry -> Channel? in
            // A radio has eight channel slots; an index outside them, or one
            // already used, is a row this adapter cannot represent.
            guard let index = Int32(exactly: entry.index ?? offset), (0..<8).contains(index),
                  seen.insert(index).inserted else { return nil }
            var settings = ChannelSettings()
            settings.name = entry.name ?? ""
            if let key = entry.psk_b64, let data = Data(base64Encoded: key) {
                settings.psk = data
            }
            var channel = Channel()
            channel.index = index
            channel.settings = settings
            channel.role = index == 0 ? .primary : .secondary
            return channel
        }
    }

    // MARK: - Nodes

    static func selfNodeInfo(from configuration: MeshpointAPI.Configuration, num: UInt32) -> NodeInfo {
        var user = User()
        user.id = String(format: "!%08x", num)
        user.longName = configuration.transmit?.long_name ?? "Meshpoint"
        user.shortName = configuration.transmit?.short_name ?? "MP"
        // A gateway that relays is a router; otherwise it is an observer.
        user.role = (configuration.relay?.enabled ?? false) ? .router : .clientMute

        var info = NodeInfo()
        info.num = num
        info.user = user
        info.lastHeard = epochSeconds(Date()) ?? 0
        return info
    }

    static func nodeInfo(from node: MeshpointAPI.Node) -> NodeInfo? {
        guard let num = nodeNum(from: node.node_id), num != 0 else { return nil }

        var user = User()
        user.id = String(format: "!%08x", num)
        user.longName = node.long_name ?? node.display_name ?? ""
        user.shortName = node.short_name ?? ""
        if let role = node.role, let parsed = deviceRole(role) { user.role = parsed }
        if let hardware = node.hardware_model, let model = hardwareModel(hardware) { user.hwModel = model }
        if let key = node.public_key, let data = Data(base64Encoded: key) { user.publicKey = data }

        var info = NodeInfo()
        info.num = num
        info.user = user
        if let heard = epochSeconds(MeshpointDate.parse(node.last_heard)) {
            info.lastHeard = heard
        }
        if let position = position(from: node, time: info.lastHeard) {
            info.position = position
        }
        if let snr = float(node.effectiveSNR) { info.snr = snr }
        if let hops = uint32(clamping: node.latest_hops) { info.hopsAway = hops }
        if let telemetry = node.effectiveTelemetry, let metrics = deviceMetrics(telemetry) {
            info.deviceMetrics = metrics
        }
        return info
    }

    /// The node's reported position, or nil when it has none or the
    /// coordinates are not a place on Earth.
    static func position(from node: MeshpointAPI.Node, time: UInt32) -> Position? {
        guard let latitude = node.latitude, let longitude = node.longitude,
              latitude.isFinite, longitude.isFinite,
              abs(latitude) <= 90, abs(longitude) <= 180,
              latitude != 0 || longitude != 0 else { return nil }
        var position = Position()
        position.latitudeI = Int32((latitude * 1e7).rounded())
        position.longitudeI = Int32((longitude * 1e7).rounded())
        if let altitude = int32(clamping: node.altitude) { position.altitude = altitude }
        position.time = time
        return position
    }

    /// Wraps a position as a mesh packet, so a node that has moved gets a
    /// point on its track the same way it would from a radio.
    static func positionPacket(_ position: Position, from node: UInt32) -> MeshPacket {
        var data = DataMessage()
        data.portnum = .positionApp
        data.payload = (try? position.serializedData()) ?? Data()

        var packet = MeshPacket()
        packet.id = packetID(nil, fallbackSeed: "pos-\(node)-\(position.latitudeI)-\(position.longitudeI)-\(position.time)")
        packet.from = node
        packet.to = broadcastNodeNum
        packet.rxTime = position.time
        packet.decoded = data
        return packet
    }

    private static func deviceRole(_ raw: String) -> Config.DeviceConfig.Role? {
        let normalized = raw.replacingOccurrences(of: "_", with: "").lowercased()
        for role in Config.DeviceConfig.Role.allCases {
            if case .UNRECOGNIZED = role { continue }
            if String(describing: role).lowercased() == normalized { return role }
        }
        return nil
    }

    private static func hardwareModel(_ raw: String) -> HardwareModel? {
        let normalized = raw.replacingOccurrences(of: "_", with: "").lowercased()
        for model in HardwareModel.allCases {
            if case .UNRECOGNIZED = model { continue }
            if String(describing: model).lowercased() == normalized { return model }
        }
        return nil
    }

    // MARK: - Telemetry

    static func deviceMetrics(_ telemetry: MeshpointAPI.Telemetry) -> DeviceMetrics? {
        var metrics = DeviceMetrics()
        var populated = false
        if let battery = uint32(clamping: telemetry.battery_level) { metrics.batteryLevel = battery; populated = true }
        if let voltage = float(telemetry.voltage) { metrics.voltage = voltage; populated = true }
        if let utilization = float(telemetry.channel_utilization) { metrics.channelUtilization = utilization; populated = true }
        if let airtime = float(telemetry.air_util_tx) { metrics.airUtilTx = airtime; populated = true }
        if let uptime = uint32(clamping: telemetry.uptime_seconds) { metrics.uptimeSeconds = uptime; populated = true }
        return populated ? metrics : nil
    }

    static func environmentMetrics(_ telemetry: MeshpointAPI.Telemetry) -> EnvironmentMetrics? {
        var metrics = EnvironmentMetrics()
        var populated = false
        if let temperature = float(telemetry.temperature) { metrics.temperature = temperature; populated = true }
        if let humidity = float(telemetry.humidity) { metrics.relativeHumidity = humidity; populated = true }
        if let pressure = float(telemetry.barometric_pressure) { metrics.barometricPressure = pressure; populated = true }
        return populated ? metrics : nil
    }

    /// Wraps a telemetry reading as mesh packets so it flows through the normal
    /// decoding path and lands in the history store.
    ///
    /// A telemetry protobuf carries one kind of metrics, so a reading with both
    /// device and environment values becomes two packets. The time is the
    /// reading's own when the API gives one; otherwise it is left unset and
    /// the receiver stamps it on arrival.
    static func telemetryPackets(_ reading: MeshpointAPI.Telemetry, from node: UInt32) -> [MeshPacket] {
        let time = epochSeconds(MeshpointDate.parse(reading.timestamp)) ?? 0

        func packet(kind: String, _ fill: (inout Telemetry) -> Void) -> MeshPacket {
            var telemetry = Telemetry()
            telemetry.time = time
            fill(&telemetry)

            var data = DataMessage()
            data.portnum = .telemetryApp
            data.payload = (try? telemetry.serializedData()) ?? Data()

            var packet = MeshPacket()
            packet.id = packetID(nil, fallbackSeed: "tel-\(kind)-\(node)-\(time)-\(data.payload.base64EncodedString())")
            packet.from = node
            packet.to = broadcastNodeNum
            packet.rxTime = time
            packet.decoded = data
            return packet
        }

        var packets: [MeshPacket] = []
        if let device = deviceMetrics(reading) {
            packets.append(packet(kind: "device") { $0.deviceMetrics = device })
        }
        if let environment = environmentMetrics(reading) {
            packets.append(packet(kind: "environment") { $0.environmentMetrics = environment })
        }
        return packets
    }

    // MARK: - Messages

    /// Builds a packet from a stored message row.
    ///
    /// Stored broadcasts keep only the sender's display name, so the sender is
    /// resolved against the node list; a name we cannot match is attributed to
    /// the unknown-node id rather than inventing a node.
    static func messagePacket(_ message: MeshpointAPI.Message,
                              conversationID: String,
                              myNodeNum: UInt32,
                              names: [String: UInt32],
                              sourceID: String?) -> MeshPacket? {
        guard let text = message.text, !text.isEmpty else { return nil }
        let isOutgoing = (message.direction ?? "received") == "sent"
        // Nil when the row carries no usable time; the receiver then stamps it
        // on arrival. It must not default to "now" here, because the fallback
        // packet id below is seeded on it and has to come out the same on
        // every replay.
        let time = epochSeconds(MeshpointDate.parse(message.timestamp))

        let channelIndex = channelIndex(fromConversation: conversationID)
        let destination: UInt32
        let sender: UInt32

        if channelIndex != nil {
            destination = broadcastNodeNum
            if isOutgoing {
                sender = myNodeNum
            } else {
                sender = nodeNum(from: sourceID)
                    ?? message.node_name.flatMap { names[$0] }
                    ?? 0
            }
        } else {
            let peer = nodeNum(from: conversationID) ?? nodeNum(from: message.node_id) ?? 0
            destination = isOutgoing ? peer : myNodeNum
            sender = isOutgoing ? myNodeNum : peer
        }

        var data = DataMessage()
        data.portnum = .textMessageApp
        data.payload = Data(text.utf8)

        // A channel number no radio has is a row to skip, not to coerce.
        guard let channel = UInt32(exactly: channelIndex ?? message.channel ?? 0), channel < 8 else { return nil }

        var packet = MeshPacket()
        packet.id = packetID(message.packet_id,
                             fallbackSeed: messageSeed(message, conversationID: conversationID,
                                                       isOutgoing: isOutgoing, time: time))
        packet.from = sender
        packet.to = destination
        packet.channel = channel
        if let time { packet.rxTime = time }
        if let snr = float(message.snr) { packet.rxSnr = snr }
        if let rssi = int32(clamping: message.rssi) { packet.rxRssi = rssi }
        packet.decoded = data
        return packet
    }

    /// Seed for the fallback packet id of a message with no usable `packet_id`.
    ///
    /// Only content that is the same every time the gateway reports the
    /// message: the conversation, direction, sender, text and the message's
    /// own timestamp. A stored row and its live event then agree whenever both
    /// carry the timestamp; the row id separates repeats that lack one.
    static func messageSeed(_ message: MeshpointAPI.Message, conversationID: String,
                            isOutgoing: Bool, time: UInt32?) -> String {
        var parts = ["msg", conversationID, isOutgoing ? "sent" : "received",
                     message.node_name ?? "", message.text ?? ""]
        if let time {
            parts.append(String(time))
        } else if let row = message.id {
            parts.append("row-\(row)")
        }
        return parts.joined(separator: "\u{1F}")
    }

    /// Builds a packet from a live `message_received` websocket event, which —
    /// unlike stored history — carries the real sender id.
    static func messagePacket(fromSocket payload: MeshpointAPI.JSONValue,
                              myNodeNum: UInt32,
                              names: [String: UInt32]) -> MeshPacket? {
        guard (payload["protocol"]?.stringValue ?? "meshtastic") == "meshtastic" else { return nil }
        guard let text = payload["text"]?.stringValue, !text.isEmpty else { return nil }

        let conversationID = payload["node_id"]?.stringValue ?? ""
        var message = MeshpointAPI.Message(id: nil, direction: nil, text: nil, node_id: nil,
                                            node_name: nil, protocolName: nil, channel: nil,
                                            timestamp: nil, status: nil, packet_id: nil,
                                            rx_count: nil, rssi: nil, snr: nil)
        message.text = text
        message.direction = payload["direction"]?.stringValue
        message.node_id = conversationID
        message.node_name = payload["node_name"]?.stringValue
        message.packet_id = payload["packet_id"]?.stringValue
        message.snr = payload["snr"]?.doubleValue
        message.rssi = payload["rssi"]?.doubleValue
        message.channel = payload["channel"]?.intValue
        // Only the event's own time; inventing "now" would make the packet id
        // of an id-less message different on every delivery.
        message.timestamp = payload["timestamp"]?.stringValue

        return messagePacket(message,
                             conversationID: conversationID,
                             myNodeNum: myNodeNum,
                             names: names,
                             sourceID: payload["source_id"]?.stringValue)
    }

    /// One line for the diagnostics log from a raw packet event.
    static func packetLogLine(_ payload: MeshpointAPI.JSONValue) -> String? {
        let type = payload["packet_type"]?.stringValue ?? payload["type"]?.stringValue ?? "packet"
        let source = payload["source_id"]?.stringValue ?? "unknown"
        var line = "\(type) from \(source)"
        if let rssi = int(clamping: payload["rssi"]?.doubleValue) { line += " RSSI \(rssi)" }
        if let snr = payload["snr"]?.doubleValue, snr.isFinite { line += " SNR \(String(format: "%.1f", snr))" }
        return line + "\n"
    }
}

