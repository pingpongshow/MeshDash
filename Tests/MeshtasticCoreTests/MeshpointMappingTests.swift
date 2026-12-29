import Foundation
import MeshtasticProtobufs
import Testing
@testable import MeshtasticCore

/// Mapping of values a gateway could send but a radio never would: the server
/// is Python, so NaN, infinity, huge integers and loose types all turn up, and
/// none of them may trap.
struct MeshpointMappingTests {

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    // MARK: - Identifiers

    @Test func hexAndDecimalIdsAreToldApart() {
        // Marked as hex.
        #expect(MeshpointMapping.nodeNum(from: "!4358aef0") == 0x4358_AEF0)
        #expect(MeshpointMapping.nodeNum(from: "0X4358AEF0") == 0x4358_AEF0)
        #expect(MeshpointMapping.nodeNum(from: "!12345678") == 0x1234_5678)
        #expect(MeshpointMapping.nodeNum(from: "0x10") == 16)
        // A letter makes it hex.
        #expect(MeshpointMapping.nodeNum(from: "4358aef0") == 0x4358_AEF0)
        #expect(MeshpointMapping.nodeNum(from: "DEADBEEF") == 0xDEAD_BEEF)
        // Digits alone are decimal, including the ones that would also be valid hex.
        #expect(MeshpointMapping.nodeNum(from: "12345") == 12345)
        #expect(MeshpointMapping.nodeNum(from: "1129467120") == 1_129_467_120)
        #expect(MeshpointMapping.nodeNum(from: "12345678") == 12_345_678)
        #expect(MeshpointMapping.nodeNum(from: "4294967295") == .max)
        // Eight digits with a leading zero is a zero-padded hex id.
        #expect(MeshpointMapping.nodeNum(from: "00123456") == 0x0012_3456)
        #expect(MeshpointMapping.nodeNum(from: "0012345") == 12345)
        #expect(MeshpointMapping.nodeNum(from: "  !4358aef0\n") == 0x4358_AEF0)
    }

    @Test func unusableIdsAreNilNotATrap() {
        #expect(MeshpointMapping.nodeNum(from: "4294967296") == nil)
        #expect(MeshpointMapping.nodeNum(from: "!123456789") == nil)
        #expect(MeshpointMapping.nodeNum(from: "-5") == nil)
        #expect(MeshpointMapping.nodeNum(from: "!") == nil)
        #expect(MeshpointMapping.nodeNum(from: "0x") == nil)
        #expect(MeshpointMapping.nodeNum(from: "12 34") == nil)
        #expect(MeshpointMapping.nodeNum(from: "１２３") == nil, "non-ASCII digits")
    }

    @Test func packetIdsFollowTheSameRule() {
        #expect(MeshpointMapping.packetID("12345", fallbackSeed: "x") == 12345)
        #expect(MeshpointMapping.packetID("0x1a2b3c4d", fallbackSeed: "x") == 0x1A2B_3C4D)
        #expect(MeshpointMapping.packetID("1a2b3c4d", fallbackSeed: "x") == 0x1A2B_3C4D)
        // Zero and rubbish fall back to the seed.
        let fallback = MeshpointMapping.packetID(nil, fallbackSeed: "x")
        #expect(MeshpointMapping.packetID("0", fallbackSeed: "x") == fallback)
        #expect(MeshpointMapping.packetID("not-an-id", fallbackSeed: "x") == fallback)
    }

    @Test func gatewayNodeIdComesFromEitherField() throws {
        let numeric = try decode(MeshpointAPI.TransmitConfig.self, #"{"node_id": 1129467120, "node_id_hex": "!ffffffff"}"#)
        #expect(MeshpointMapping.gatewayNodeNum(from: numeric) == 1_129_467_120)

        let hexOnly = try decode(MeshpointAPI.TransmitConfig.self, #"{"node_id": null, "node_id_hex": "!4358aef0"}"#)
        #expect(MeshpointMapping.gatewayNodeNum(from: hexOnly) == 0x4358_AEF0)
        // The hex field is hex even when it happens to be all digits.
        let digits = try decode(MeshpointAPI.TransmitConfig.self, #"{"node_id_hex": "12345678"}"#)
        #expect(MeshpointMapping.gatewayNodeNum(from: digits) == 0x1234_5678)

        let outOfRange = try decode(MeshpointAPI.TransmitConfig.self, #"{"node_id": 99999999999, "node_id_hex": "!4358aef0"}"#)
        #expect(MeshpointMapping.gatewayNodeNum(from: outOfRange) == 0x4358_AEF0)
        let negative = try decode(MeshpointAPI.TransmitConfig.self, #"{"node_id": -1}"#)
        #expect(MeshpointMapping.gatewayNodeNum(from: negative) == nil)
        let asString = try decode(MeshpointAPI.TransmitConfig.self, #"{"node_id": "1129467120"}"#)
        #expect(MeshpointMapping.gatewayNodeNum(from: asString) == 1_129_467_120)
        #expect(MeshpointMapping.gatewayNodeNum(from: nil) == nil)
    }

    // MARK: - Regions

    @Test func regionTableWorksBothWays() {
        #expect(MeshpointMapping.regionName(.eu868) == "EU_868")
        #expect(MeshpointMapping.regionName(.us) == "US")
        #expect(MeshpointMapping.regionName(.lora24) == "LORA_24")
        #expect(MeshpointMapping.regionName(.euN868) == "EU_N_868")
        #expect(MeshpointMapping.regionName(.itu2125Cm) == "ITU2_125CM")
        #expect(MeshpointMapping.regionName(.unset) == nil)

        #expect(MeshpointMapping.regionCode("EU_868") == .eu868)
        #expect(MeshpointMapping.regionCode("eu868") == .eu868)
        #expect(MeshpointMapping.regionCode("MY_919") == .my919)
        #expect(MeshpointMapping.regionCode("ATLANTIS") == nil)
    }

    /// Every region the protobufs define survives the trip out and back, and
    /// no two share a name.
    @Test func everyRegionRoundTrips() {
        var named = 0
        for code in Config.LoRaConfig.RegionCode.allCases where code != .unset {
            guard let name = MeshpointMapping.regionName(code) else {
                Issue.record("\(code) has no gateway name")
                continue
            }
            named += 1
            #expect(MeshpointMapping.regionCode(name) == code, "\(name)")
            #expect(name == name.uppercased())
        }
        #expect(named == MeshpointMapping.regionNames.count)
        #expect(Set(MeshpointMapping.regionNames.map(\.name)).count == MeshpointMapping.regionNames.count)
    }

    // MARK: - Out-of-range values

    @Test func checkedConversionsClampAndReject() {
        #expect(MeshpointMapping.uint32(clamping: Double.nan) == nil)
        #expect(MeshpointMapping.uint32(clamping: Double.infinity) == nil)
        #expect(MeshpointMapping.uint32(clamping: -5.0) == 0)
        #expect(MeshpointMapping.uint32(clamping: 1e20) == .max)
        #expect(MeshpointMapping.uint32(clamping: 86.6) == 87)
        #expect(MeshpointMapping.uint32(clamping: Int.max) == .max)
        #expect(MeshpointMapping.uint32(clamping: -1) == 0)
        #expect(MeshpointMapping.int32(clamping: -1e20) == .min)
        #expect(MeshpointMapping.int32(clamping: -Double.infinity) == nil)
        #expect(MeshpointMapping.float(Double.nan) == nil)
        #expect(MeshpointMapping.epochSeconds(Date(timeIntervalSince1970: 1e12)) == .max)
        #expect(MeshpointMapping.epochSeconds(Date(timeIntervalSince1970: -10)) == 0)
    }

    @Test func aNodeWithAbsurdValuesMapsWithoutTrapping() throws {
        let json = """
        {"node_id": "!a1b2c3d4", "long_name": "Odd", "protocol": "meshtastic",
         "latitude": 37.7749, "longitude": -122.4194, "altitude": 1e300,
         "last_heard": "9999-12-31T23:59:59+00:00",
         "latest_snr": "nan", "latest_hops": -3,
         "latest_battery": -40.0, "latest_voltage": "inf", "latest_channel_util": 3.5}
        """
        let node = try decode(MeshpointAPI.Node.self, json)
        let info = try #require(MeshpointMapping.nodeInfo(from: node))
        #expect(info.num == 0xA1B2_C3D4)
        #expect(info.lastHeard == .max)
        #expect(info.position.latitudeI == 377_749_000)
        #expect(info.position.altitude == .max)
        #expect(info.snr == 0)
        #expect(info.hopsAway == 0)
        #expect(info.deviceMetrics.batteryLevel == 0)
        #expect(!info.deviceMetrics.hasVoltage)
        #expect(info.deviceMetrics.channelUtilization == 3.5)
    }

    @Test func coordinatesThatAreNotOnEarthAreNoPosition() throws {
        for (latitude, longitude) in [("1e9", "2.0"), ("91.0", "0.5"), ("10.0", "-181.0"), ("0", "0")] {
            let node = try decode(MeshpointAPI.Node.self,
                                  #"{"node_id": "!a1b2c3d4", "latitude": \#(latitude), "longitude": \#(longitude)}"#)
            let info = try #require(MeshpointMapping.nodeInfo(from: node))
            #expect(!info.hasPosition, "\(latitude), \(longitude)")
        }
    }

    @Test func radioSettingsOutOfRangeDoNotTrap() throws {
        let json = """
        {"radio": {"region": "US", "spreading_factor": -7, "bandwidth_khz": 1e12, "frequency_mhz": 906.875},
         "transmit": {"enabled": true, "tx_power_dbm": 99999999999, "hop_limit": -2}}
        """
        let config = MeshpointMapping.loRaConfig(from: try decode(MeshpointAPI.Configuration.self, json))
        #expect(config.lora.region == .us)
        #expect(!config.lora.usePreset)
        #expect(config.lora.spreadFactor == 0)
        #expect(config.lora.bandwidth == .max)
        #expect(config.lora.txPower == .max)
        #expect(config.lora.hopLimit == 0)
        #expect(config.lora.txEnabled)
    }

    @Test func channelsWithImpossibleOrRepeatedIndicesAreSkipped() throws {
        let json = """
        {"channels": [{"index": 0, "name": "LongFast", "psk_b64": "AQ=="},
                      {"index": 1, "name": "Ops"},
                      {"index": 1, "name": "Ops again"},
                      {"index": 9000000000, "name": "Huge"},
                      {"index": -1, "name": "Negative"},
                      {"index": 40, "name": "No such slot"}]}
        """
        let channels = MeshpointMapping.channels(from: try decode(MeshpointAPI.Configuration.self, json))
        #expect(channels.map(\.index) == [0, 1])
        #expect(channels.map(\.settings.name) == ["LongFast", "Ops"])
        #expect(channels.map(\.role) == [.primary, .secondary])
    }

    @Test func messagesWithAbsurdValues() throws {
        let odd = try decode(MeshpointAPI.Message.self, """
            {"id": 5, "direction": "received", "text": "hi", "node_id": "!a1b2c3d4",
             "channel": 0, "timestamp": "2026-08-27T18:20:00+00:00", "packet_id": 305419896,
             "rssi": "-inf", "snr": 1e300}
            """)
        let packet = try #require(MeshpointMapping.messagePacket(
            odd, conversationID: "!a1b2c3d4", myNodeNum: 1, names: [:], sourceID: nil))
        // A numeric packet id is read as the number it is.
        #expect(packet.id == 305_419_896)
        #expect(packet.rxRssi == 0)
        #expect(packet.rxTime == 1_787_854_800)

        let badChannel = try decode(MeshpointAPI.Message.self,
                                    #"{"text": "hi", "node_id": "!a1b2c3d4", "channel": -4}"#)
        #expect(MeshpointMapping.messagePacket(
            badChannel, conversationID: "!a1b2c3d4", myNodeNum: 1, names: [:], sourceID: nil) == nil)
        #expect(MeshpointMapping.messagePacket(
            odd, conversationID: "broadcast:meshtastic:99999999999", myNodeNum: 1, names: [:], sourceID: nil) == nil)
    }

    @Test func jsonValuesWithNonFiniteNumbers() throws {
        let payload = try decode(MeshpointAPI.JSONValue.self,
                                 #"{"a": "inf", "b": "nan", "c": 1e300, "d": "42", "e": 7.6, "f": "x", "rssi": "nan"}"#)
        #expect(payload["a"]?.intValue == nil)
        #expect(payload["b"]?.intValue == nil)
        #expect(payload["c"]?.intValue == nil)
        #expect(payload["d"]?.intValue == 42)
        #expect(payload["e"]?.intValue == 8)
        #expect(payload["f"]?.intValue == nil)
        #expect(MeshpointMapping.packetLogLine(payload) == "packet from unknown\n")
    }

    // MARK: - Telemetry

    private func kinds(_ packets: [MeshPacket]) throws -> [Telemetry] {
        try packets.map { try Telemetry(serializedBytes: $0.decoded.payload) }
    }

    /// A telemetry protobuf holds one kind of metrics, so a node reporting
    /// both needs two packets; choosing one lost the device metrics.
    @Test func deviceAndEnvironmentTelemetryAreBothEmitted() throws {
        let reading = try decode(MeshpointAPI.Telemetry.self, """
            {"battery_level": 87.0, "voltage": 4.02, "temperature": 21.5, "humidity": 44.0,
             "timestamp": "2026-08-27T18:20:00+00:00"}
            """)
        let packets = MeshpointMapping.telemetryPackets(reading, from: 0xA1B2_C3D4)
        let decoded = try kinds(packets)
        #expect(decoded.count == 2)
        #expect(decoded.first?.deviceMetrics.batteryLevel == 87)
        #expect(decoded.last?.environmentMetrics.temperature == 21.5)
        #expect(decoded.allSatisfy { $0.time == 1_787_854_800 })
        #expect(packets.allSatisfy { $0.from == 0xA1B2_C3D4 && $0.rxTime == 1_787_854_800 })
        #expect(packets[0].id != packets[1].id)
        // The same reading maps to the same packets every time.
        #expect(MeshpointMapping.telemetryPackets(reading, from: 0xA1B2_C3D4) == packets)
    }

    @Test func telemetryOfOneKindOrNone() throws {
        let deviceOnly = try decode(MeshpointAPI.Telemetry.self, #"{"battery_level": 55.0}"#)
        let packets = try kinds(MeshpointMapping.telemetryPackets(deviceOnly, from: 1))
        #expect(packets.count == 1)
        #expect(packets.first?.deviceMetrics.batteryLevel == 55)

        var nothing = try decode(MeshpointAPI.Telemetry.self, #"{"voltage": null}"#)
        #expect(MeshpointMapping.telemetryPackets(nothing, from: 1).isEmpty)
        // Values that are not numbers at all count as absent.
        nothing.voltage = .nan
        nothing.temperature = .infinity
        #expect(MeshpointMapping.telemetryPackets(nothing, from: 1).isEmpty)
    }

    /// The flattened node row does not say when its telemetry was taken, and
    /// `last_heard` moves with every packet. Borrowing it re-dated one stale
    /// reading as a new sample on each reconnect.
    @Test func flattenedTelemetryCarriesNoBorrowedTime() throws {
        let node = try decode(MeshpointAPI.Node.self, """
            {"node_id": "!a1b2c3d4", "last_heard": "2026-08-27T18:20:00+00:00",
             "latest_battery": 87.0, "latest_temperature": 21.5}
            """)
        let reading = try #require(node.effectiveTelemetry)
        #expect(reading.timestamp == nil)
        let packets = MeshpointMapping.telemetryPackets(reading, from: 0xA1B2_C3D4)
        #expect(packets.count == 2)
        #expect(packets.allSatisfy { $0.rxTime == 0 })
        #expect(try kinds(packets).allSatisfy { $0.time == 0 })
    }

    @Test func aMovedNodeBecomesAPositionPacket() throws {
        let node = try decode(MeshpointAPI.Node.self,
                              #"{"node_id": "!a1b2c3d4", "latitude": 37.7749, "longitude": -122.4194, "altitude": 120}"#)
        let position = try #require(MeshpointMapping.position(from: node, time: 1_787_854_800))
        let packet = MeshpointMapping.positionPacket(position, from: 0xA1B2_C3D4)
        #expect(packet.decoded.portnum == .positionApp)
        #expect(packet.from == 0xA1B2_C3D4)
        #expect(packet.rxTime == 1_787_854_800)
        let decoded = try Position(serializedBytes: packet.decoded.payload)
        #expect(decoded.latitudeI == 377_749_000)
        #expect(decoded.longitudeI == -1_224_194_000)
        #expect(decoded.altitude == 120)
    }

    // MARK: - Lenient decoding

    @Test func oneBadRowDoesNotDiscardTheList() throws {
        let json = """
        [{"node_id": "!a1b2c3d4", "long_name": "Good"},
         {"node_id": null, "long_name": "No id"},
         "not even an object",
         {"long_name": "Missing id"},
         {"node_id": 305419896, "long_name": "Numeric id", "packet_count": "12", "latest_hops": 2.0}]
        """
        let list = try decode(MeshpointAPI.LossyArray<MeshpointAPI.Node>.self, json)
        #expect(list.elements.map(\.long_name) == ["Good", "Numeric id"])
        #expect(list.skipped == 3)
        #expect(list.elements.last?.node_id == "305419896")
        #expect(list.elements.last?.packet_count == 12)
        #expect(list.elements.last?.latest_hops == 2)
    }

    @Test func configurationToleratesLooseFields() throws {
        let json = """
        {"radio": {"region": "EU_868", "current_preset": "LONG_FAST"},
         "transmit": {"enabled": true, "node_id": null, "node_id_hex": "!4358aef0",
                      "tx_power_dbm": 21.5, "hop_limit": "4", "long_name": "Meshpoint"},
         "channels": [{"index": 0, "name": "LongFast"}, {"index": "zero"}],
         "regions": [{"id": "US", "name": "United States"}, {"name": "No id"}, {"id": "EU_868"}],
         "duty_cycle": "unexpected"}
        """
        let configuration = try decode(MeshpointAPI.Configuration.self, json)
        #expect(configuration.transmit?.enabled == true)
        #expect(configuration.transmit?.tx_power_dbm == 22)
        #expect(configuration.transmit?.hop_limit == 4)
        #expect(MeshpointMapping.gatewayNodeNum(from: configuration.transmit) == 0x4358_AEF0)
        #expect(configuration.regions?.map(\.id) == ["US", "EU_868"])
        #expect(configuration.channels?.count == 1)
        #expect(configuration.duty_cycle == nil)
        #expect(configuration.radio?.region == "EU_868")
    }

    /// A 2xx reply means the gateway took the message. Reading a missing
    /// `success` as failure made people resend, and the message went out twice.
    @Test func aSendIsOnlyAFailureWhenTheGatewaySaysSo() throws {
        #expect(try decode(MeshpointAPI.SendResult.self, #"{"packet_id": "0x1a2b3c4d"}"#).success)
        #expect(try decode(MeshpointAPI.SendResult.self, #"{"success": null, "packet_id": 439041101}"#).success)
        #expect(try decode(MeshpointAPI.SendResult.self, #"{"success": "queued"}"#).success)
        #expect(try decode(MeshpointAPI.SendResult.self, #"{"success": true}"#).success)
        #expect(try decode(MeshpointAPI.SendResult.self, #"{"packet_id": 439041101}"#).packet_id == "439041101")

        let refused = try decode(MeshpointAPI.SendResult.self, #"{"success": false, "error": "duty cycle"}"#)
        #expect(!refused.success)
        #expect(refused.error == "duty cycle")
    }

    // MARK: - Addresses

    @Test func httpsIsUsedWhenAskedForOrImplied() {
        typealias Endpoint = MeshpointClient.Endpoint
        // A bare LAN host stays on plain HTTP, which is all a stock gateway serves.
        #expect(Endpoint(host: "192.0.2.62", port: 8080).url(webSocket: false, port: 8080)?.absoluteString == "http://192.0.2.62:8080")
        #expect(Endpoint(host: "192.0.2.62", port: 8080).url(webSocket: true, port: 8080, path: "/ws")?.absoluteString == "ws://192.0.2.62:8080/ws")
        // A typed scheme wins.
        #expect(Endpoint(host: "https://gw.example.net", port: 8080).url(webSocket: false, port: 8080)?.absoluteString == "https://gw.example.net:8080")
        #expect(Endpoint(host: "HTTPS://gw.example.net/", port: 8080).url(webSocket: true, port: 8080, path: "/ws")?.absoluteString == "wss://gw.example.net:8080/ws")
        #expect(Endpoint(host: "http://gw.example.net", port: 443).url(webSocket: false, port: 443)?.absoluteString == "http://gw.example.net:443")
        // The TLS ports imply it.
        #expect(Endpoint(host: "gw.example.net", port: 443).isSecure)
        #expect(Endpoint(host: "gw.example.net", port: 8443).url(webSocket: true, port: 8443, path: "/ws")?.absoluteString == "wss://gw.example.net:8443/ws")
        #expect(!Endpoint(host: " gw.example.net ", port: 8080).isSecure)
        #expect(Endpoint(host: " gw.example.net ", port: 8080).hostName == "gw.example.net")

        #expect(MeshpointClient(host: "https://gw.example.net", port: 8080).isSecure)
        #expect(MeshpointClient(host: "gw.example.net", port: 8080).socketRequest(token: "t").url?.scheme == "ws")
        #expect(MeshpointClient(host: "gw.example.net", port: 443).socketRequest(token: "t").url?.absoluteString == "wss://gw.example.net:443/ws")
    }

    @Test func conversationsAreNamedTheGatewaysWay() {
        #expect(MeshpointClient.conversationID(for: .channel(0)) == "broadcast:meshtastic:0")
        #expect(MeshpointClient.conversationID(for: .channel(3)) == "broadcast:meshtastic:3")
        #expect(MeshpointClient.conversationID(for: .direct(0xA1B2_C3D4)) == "!a1b2c3d4")
        #expect(MeshpointClient.conversationID(for: .direct(0x0000_00FF)) == "!000000ff")
    }
}
