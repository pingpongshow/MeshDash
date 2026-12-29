import Foundation
import Testing
@testable import MeshtasticCore
import MeshtasticProtobufs

// Frames here are written out by hand from docs/meshcore-companion-protocol.md,
// not produced by the code under test.

/// A 32-byte key that starts a1 b2 c3 d4 and then counts up.
func meshCoreTestKey(_ first: [UInt8] = [0xA1, 0xB2, 0xC3, 0xD4]) -> Data {
    Data(first + (0..<(32 - first.count)).map { UInt8($0 + 5) })
}

func meshCoreLE32(_ value: UInt32) -> [UInt8] {
    [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)]
}

func meshCoreLE16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }

/// `text` in a field of `length` bytes, padded with NULs.
func meshCorePadded(_ text: String, _ length: Int) -> [UInt8] {
    let bytes = Array(text.utf8)
    return bytes + [UInt8](repeating: 0, count: length - bytes.count)
}

/// A contact record laid out by offset: [1-32] key, [33] type, [34] flags,
/// [35] path byte, [36-99] path, [100-131] name, [132] last advert, [136] lat,
/// [140] lon, [144] lastmod.
func meshCoreContactFrame(code: UInt8 = 3, key: Data, type: UInt8 = 1, flags: UInt8 = 0, pathByte: UInt8 = 0xFF,
                          path: [UInt8] = [], name: String, lastAdvert: UInt32 = 1_800_000_000,
                          latitude: Int32 = 0, longitude: Int32 = 0, lastModified: UInt32 = 1_800_000_100) -> Data {
    var frame: [UInt8] = [code]
    frame += key
    frame += [type, flags, pathByte]
    frame += path + [UInt8](repeating: 0, count: 64 - path.count)
    frame += meshCorePadded(name, 32)
    frame += meshCoreLE32(lastAdvert)
    frame += meshCoreLE32(UInt32(bitPattern: latitude))
    frame += meshCoreLE32(UInt32(bitPattern: longitude))
    frame += meshCoreLE32(lastModified)
    return Data(frame)
}

@Suite struct MeshCoreCommandTests {
    let key = meshCoreTestKey()

    @Test func appStartAndDeviceQuery() {
        #expect(MeshCoreCommands.appStart() == Data([0x01, 0x03, 0x20, 0x20, 0x20, 0x20, 0x20, 0x20] + Array("MeshDash".utf8)))
        #expect(MeshCoreCommands.deviceQuery() == Data([22, 3]))
    }

    @Test func textMessages() {
        // 1,800,000,000 is 0x6B49D200.
        #expect(MeshCoreCommands.sendText(attempt: 0, timestamp: 1_800_000_000,
                                          recipientPrefix: key.prefix(6), text: "hi")
                == Data([2, 0, 0, 0x00, 0xD2, 0x49, 0x6B, 0xA1, 0xB2, 0xC3, 0xD4, 0x05, 0x06, 0x68, 0x69]))
        #expect(MeshCoreCommands.sendText(type: .cliCommand, attempt: 2, timestamp: 1,
                                          recipientPrefix: key.prefix(6), text: "ver")
                == Data([2, 3, 2, 1, 0, 0, 0, 0xA1, 0xB2, 0xC3, 0xD4, 0x05, 0x06, 0x76, 0x65, 0x72]))
        #expect(MeshCoreCommands.sendChannelText(channel: 1, timestamp: 1_800_000_000, text: "yo")
                == Data([3, 0, 1, 0x00, 0xD2, 0x49, 0x6B, 0x79, 0x6F]))
    }

    @Test func contactsAndTime() {
        #expect(MeshCoreCommands.getContacts() == Data([4]))
        #expect(MeshCoreCommands.getContacts(since: 0x0102_0304) == Data([4, 4, 3, 2, 1]))
        #expect(MeshCoreCommands.getDeviceTime() == Data([5]))
        #expect(MeshCoreCommands.setDeviceTime(1_800_000_000) == Data([6, 0x00, 0xD2, 0x49, 0x6B]))
        #expect(MeshCoreCommands.syncNextMessage() == Data([10]))
        #expect(MeshCoreCommands.getContactByKey(key) == Data([30] + key))
    }

    @Test func advertAndName() {
        #expect(MeshCoreCommands.sendSelfAdvert(flood: true) == Data([7, 1]))
        #expect(MeshCoreCommands.sendSelfAdvert(flood: false) == Data([7, 0]))
        #expect(MeshCoreCommands.setAdvertName("Base") == Data([8, 0x42, 0x61, 0x73, 0x65]))
        // A name is cut to 31 bytes without splitting a character.
        let long = String(repeating: "é", count: 20)
        #expect(MeshCoreCommands.setAdvertName(long) == Data([8] + Array(String(repeating: "é", count: 15).utf8)))
    }

    @Test func addUpdateContactSendsTheFullLayout() throws {
        let contact = try #require(MeshCoreContact(frame: meshCoreContactFrame(
            key: key, type: 2, flags: 1, pathByte: 2, path: [0x11, 0x22], name: "Ridge",
            lastAdvert: 1_800_000_000, latitude: 37_774_900, longitude: -122_419_400)))
        var expected: [UInt8] = [9]
        expected += key
        expected += [2, 1, 2]
        expected += [0x11, 0x22] + [UInt8](repeating: 0, count: 62)
        expected += meshCorePadded("Ridge", 32)
        expected += [0x00, 0xD2, 0x49, 0x6B]
        expected += meshCoreLE32(UInt32(bitPattern: 37_774_900))
        expected += meshCoreLE32(UInt32(bitPattern: -122_419_400))
        let frame = MeshCoreCommands.addUpdateContact(contact)
        #expect(frame == Data(expected))
        #expect(frame.count == 144)
    }

    @Test func radioSettings() {
        // 910,525 kHz is 0x0DE4BD; 62,500 Hz is 0xF424.
        #expect(MeshCoreCommands.setRadioParams(frequencyKHz: 910_525, bandwidthHz: 62_500,
                                                spreadingFactor: 7, codingRate: 5)
                == Data([11, 0xBD, 0xE4, 0x0D, 0x00, 0x24, 0xF4, 0x00, 0x00, 7, 5]))
        #expect(MeshCoreCommands.setRadioTxPower(20) == Data([12, 20]))
        #expect(MeshCoreCommands.setRadioTxPower(-9) == Data([12, 0xF7]))
        // 37.5 and -122.25 degrees × 1e6, then a zero altitude.
        #expect(MeshCoreCommands.setAdvertLatLon(latitudeE6: 37_500_000, longitudeE6: -122_250_000)
                == Data([14] + meshCoreLE32(37_500_000) + meshCoreLE32(UInt32(bitPattern: -122_250_000)) + [0, 0, 0, 0]))
        #expect(MeshCoreCommands.setTuningParams(MeshCoreTuning(rxDelayThousandths: 1500, airtimeFactorThousandths: 2000))
                == Data([21, 0xDC, 0x05, 0, 0, 0xD0, 0x07, 0, 0, 0, 0]))
        #expect(MeshCoreCommands.getTuningParams() == Data([43]))
    }

    @Test func commandsThatCarryAKey() {
        #expect(MeshCoreCommands.resetPath(key: key) == Data([13] + key))
        #expect(MeshCoreCommands.removeContact(key: key) == Data([15] + key))
        #expect(MeshCoreCommands.shareContact(key: key) == Data([16] + key))
        #expect(MeshCoreCommands.exportContact() == Data([17]))
        #expect(MeshCoreCommands.exportContact(key: key) == Data([17] + key))
        #expect(MeshCoreCommands.sendLogin(key: key, password: "secret") == Data([26] + key + Array("secret".utf8)))
        #expect(MeshCoreCommands.sendStatusRequest(key: key) == Data([27] + key))
        #expect(MeshCoreCommands.logout(key: key) == Data([29] + key))
        #expect(MeshCoreCommands.sendTelemetryRequest(key: key) == Data([39, 0, 0, 0] + key))
        #expect(MeshCoreCommands.sendTelemetryRequest() == Data([39, 0, 0, 0]))
        #expect(MeshCoreCommands.sendPathDiscoveryRequest(key: key) == Data([52, 0] + key))
        // A short key is padded so nothing after it moves.
        #expect(MeshCoreCommands.resetPath(key: Data([1, 2])).count == 33)
    }

    @Test func deviceCommands() {
        #expect(MeshCoreCommands.importContact(blob: Data([9, 8, 7])) == Data([18, 9, 8, 7]))
        #expect(MeshCoreCommands.reboot() == Data([19, 0x72, 0x65, 0x62, 0x6F, 0x6F, 0x74]))
        #expect(MeshCoreCommands.getBatteryAndStorage() == Data([20]))
        #expect(MeshCoreCommands.factoryReset() == Data([51, 0x72, 0x65, 0x73, 0x65, 0x74]))
        // 123456 is 0x01E240.
        #expect(MeshCoreCommands.setDevicePIN(123_456) == Data([37, 0x40, 0xE2, 0x01, 0x00]))
        #expect(MeshCoreCommands.setOtherParams(manualAddContacts: true, telemetryBits: 0x15,
                                                advertLocationPolicy: 1, multiAcks: 2)
                == Data([38, 1, 0x15, 1, 2]))
        #expect(MeshCoreCommands.getStats(.core) == Data([56, 0]))
        #expect(MeshCoreCommands.getStats(.radio) == Data([56, 1]))
        #expect(MeshCoreCommands.getStats(.packets) == Data([56, 2]))
        #expect(MeshCoreCommands.setAutoAddConfig(MeshCoreAutoAddConfig(bitmask: 0x06)) == Data([58, 0x06]))
        #expect(MeshCoreCommands.setAutoAddConfig(MeshCoreAutoAddConfig(bitmask: 0x1F, maxHops: 3)) == Data([58, 0x1F, 3]))
        #expect(MeshCoreCommands.getAutoAddConfig() == Data([59]))
    }

    @Test func channels() {
        #expect(MeshCoreCommands.getChannel(index: 2) == Data([31, 2]))
        let secret = Data((0..<16).map { UInt8($0 + 0x10) })
        let frame = MeshCoreCommands.setChannel(MeshCoreChannel(index: 1, name: "#test", secret: secret))
        #expect(frame == Data([32, 1] + meshCorePadded("#test", 32) + secret))
        #expect(frame.count == 50)
        // Clearing a slot: no name and an all-zero secret, still 50 bytes.
        #expect(MeshCoreCommands.setChannel(MeshCoreChannel(index: 3, name: "", secret: Data(count: 16)))
                == Data([32, 3] + [UInt8](repeating: 0, count: 48)))
    }

    @Test func tracePath() {
        #expect(MeshCoreCommands.sendTracePath(tag: 0x1122_3344, auth: 0, flags: 0, path: Data([0xA1, 0xB2]))
                == Data([36, 0x44, 0x33, 0x22, 0x11, 0, 0, 0, 0, 0, 0xA1, 0xB2]))
        // With no hops the frame would be ten bytes, so one zero is added.
        #expect(MeshCoreCommands.sendTracePath(tag: 1, auth: 2, flags: 0, path: Data())
                == Data([36, 1, 0, 0, 0, 2, 0, 0, 0, 0, 0]))
    }
}

@Suite struct MeshCoreReplyTests {
    let key = meshCoreTestKey()

    static func selfInfoFrame(key: Data, name: String = "Base Camp") -> Data {
        var frame: [UInt8] = [5, 1, 20, 22]
        frame += key
        frame += meshCoreLE32(37_500_000)                           // latitude
        frame += meshCoreLE32(UInt32(bitPattern: -122_250_000))     // longitude
        frame += [1, 2, 0x15, 1]                                    // multi acks, loc policy, telemetry, manual add
        frame += [0xBD, 0xE4, 0x0D, 0x00]                           // 910,525 kHz
        frame += [0x24, 0xF4, 0x00, 0x00]                           // 62,500 Hz
        frame += [7, 5]
        frame += Array(name.utf8)
        return Data(frame)
    }

    static func deviceInfoFrame(maxChannels: UInt8 = 4) -> Data {
        var frame: [UInt8] = [13, 8, 50, maxChannels]
        frame += [0x40, 0xE2, 0x01, 0x00]                           // PIN 123456
        frame += meshCorePadded("01 Dec 2026", 12)
        frame += meshCorePadded("Heltec V3", 40)
        frame += meshCorePadded("v1.9.0", 20)
        frame += [1, 0]
        return Data(frame)
    }

    @Test func selfInfo() throws {
        let info = try #require(MeshCoreSelfInfo(frame: Self.selfInfoFrame(key: key)))
        #expect(info.advertType == 1)
        #expect(info.txPower == 20)
        #expect(info.maxTxPower == 22)
        #expect(info.publicKey == key)
        #expect(info.latitudeE6 == 37_500_000)
        #expect(info.longitudeE6 == -122_250_000)
        #expect(info.multiAcks == 1)
        #expect(info.advertLocationPolicy == 2)
        #expect(info.telemetryBits == 0x15)
        #expect(info.manualAddContacts)
        #expect(info.frequencyKHz == 910_525)
        #expect(info.bandwidthHz == 62_500)
        #expect(info.spreadingFactor == 7)
        #expect(info.codingRate == 5)
        #expect(info.name == "Base Camp")
        #expect(MeshCoreProtocol.nodeNum(forKey: info.publicKey) == 0xA1B2_C3D4)
    }

    @Test func deviceInfoFullAndFromOlderFirmware() throws {
        let info = try #require(MeshCoreDeviceInfo(frame: Self.deviceInfoFrame()))
        #expect(info.firmwareCode == 8)
        #expect(info.maxContacts == 100)
        #expect(info.maxChannels == 4)
        #expect(info.blePIN == 123_456)
        #expect(info.buildDate == "01 Dec 2026")
        #expect(info.model == "Heltec V3")
        #expect(info.version == "v1.9.0")
        #expect(info.isRepeatOn == true)
        #expect(info.pathHashMode == 0)

        let old = try #require(MeshCoreDeviceInfo(frame: Data([13, 2])))
        #expect(old.firmwareCode == 2)
        #expect(old.maxChannels == nil)
        #expect(old.blePIN == nil)
        #expect(old.version == "")
        #expect(old.isRepeatOn == nil)
    }

    @Test func contactRecord() throws {
        let frame = meshCoreContactFrame(key: key, type: 2, flags: 1, pathByte: 0x02, path: [0x11, 0x22],
                                         name: "Ridge Repeater", latitude: 37_774_900, longitude: -122_419_400)
        #expect(frame.count == 148)
        let contact = try #require(MeshCoreContact(frame: frame))
        #expect(contact.publicKey == key)
        #expect(contact.type == .repeater)
        #expect(contact.isFavourite)
        #expect(contact.route?.hops == 2)
        #expect(contact.outPath == Data([0x11, 0x22]))
        #expect(contact.name == "Ridge Repeater")
        #expect(contact.lastAdvert == 1_800_000_000)
        #expect(contact.latitudeE6 == 37_774_900)
        #expect(contact.longitudeE6 == -122_419_400)
        #expect(contact.lastModified == 1_800_000_100)
        #expect(contact.nodeNum == 0xA1B2_C3D4)
        #expect(contact.prefix == key.prefix(6))

        // The same record as a NEW_ADVERT push, with no stored route.
        let pushed = try #require(MeshCoreContact(frame: meshCoreContactFrame(code: 0x8A, key: key, name: "New")))
        #expect(pushed.route == nil)
        #expect(pushed.outPath.isEmpty)
        #expect(MeshCoreContact(frame: meshCoreContactFrame(code: 5, key: key, name: "x")) == nil)
    }

    @Test func contactListMarkersAndSmallReplies() {
        #expect(MeshCoreProtocol.contactsCount(Data([2, 7, 0, 0, 0])) == 7)
        #expect(MeshCoreProtocol.contactsEnd(Data([4, 0x00, 0xD2, 0x49, 0x6B])) == 1_800_000_000)
        #expect(MeshCoreProtocol.currentTime(Data([9, 0x00, 0xD2, 0x49, 0x6B])) == 1_800_000_000)
        #expect(MeshCoreProtocol.errorCode(of: Data([1, 2])) == .notFound)
        #expect(MeshCoreProtocol.errorCode(of: Data([1, 6])) == .illegalArgument)
        #expect(MeshCoreProtocol.errorCode(of: Data([1, 99])) == nil)
        #expect(MeshCoreProtocol.errorCode(of: Data([0])) == nil)
        #expect(MeshCoreProtocol.exportedContact(Data([11, 0xDE, 0xAD])) == Data([0xDE, 0xAD]))
        #expect(MeshCoreProtocol.contactURI(for: Data([0xDE, 0xAD, 0x01])) == "meshcore://dead01")
        #expect(MeshCoreProtocol.contactBlob(fromURI: " meshcore://DEAD01\n") == Data([0xDE, 0xAD, 0x01]))
        #expect(MeshCoreProtocol.contactBlob(fromURI: "meshcore://xyz") == nil)
        #expect(MeshCoreProtocol.contactBlob(fromURI: "meshcore://abc") == nil)
    }

    @Test func sentAndConfirmed() throws {
        // 12,000 ms is 0x2EE0.
        let sent = try #require(MeshCoreSent(frame: Data([6, 1, 0xDE, 0xAD, 0xBE, 0xEF, 0xE0, 0x2E, 0, 0])))
        #expect(sent.isFlood)
        #expect(sent.expectedAck == Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(sent.tag == 0xEFBE_ADDE)
        #expect(sent.suggestedTimeoutMilliseconds == 12_000)

        let confirmed = try #require(MeshCoreSendConfirmed(frame: Data([0x82, 0xDE, 0xAD, 0xBE, 0xEF, 0x10, 0x27, 0, 0])))
        #expect(confirmed.ack == sent.expectedAck)
        #expect(confirmed.roundTripMilliseconds == 10_000)
    }

    @Test func contactMessages() throws {
        let prefix: [UInt8] = [0xA1, 0xB2, 0xC3, 0xD4, 0x05, 0x06]
        let time: [UInt8] = [0x00, 0xD2, 0x49, 0x6B]

        // V3: SNR 7.5 dB as 30, two reserved bytes, two hops of one byte.
        let v3 = try #require(MeshCoreIncomingMessage(
            frame: Data([16, 30, 0, 0] + prefix + [0x02, 0] + time + Array("hello".utf8))))
        #expect(v3.origin == .contact(prefix: Data(prefix)))
        #expect(v3.snr == 7.5)
        #expect(v3.hops == 2)
        #expect(v3.textType == .plain)
        #expect(v3.timestamp == 1_800_000_000)
        #expect(v3.text == "hello")
        #expect(v3.signature == nil)

        // Legacy: no SNR; 0xFF means it came direct.
        let legacy = try #require(MeshCoreIncomingMessage(
            frame: Data([7] + prefix + [0xFF, 1] + time + Array("ok".utf8))))
        #expect(legacy.snr == nil)
        #expect(legacy.hops == nil)
        #expect(legacy.textType == .cliData)
        #expect(legacy.text == "ok")

        // Signed: four extra bytes before the text. A negative SNR too.
        let signed = try #require(MeshCoreIncomingMessage(
            frame: Data([16, 0xF4, 0, 0] + prefix + [0xFF, 2] + time + [9, 8, 7, 6] + Array("room".utf8))))
        #expect(signed.snr == -3)
        #expect(signed.signature == Data([9, 8, 7, 6]))
        #expect(signed.text == "room")
    }

    @Test func channelMessages() throws {
        let time: [UInt8] = [0x00, 0xD2, 0x49, 0x6B]
        let v3 = try #require(MeshCoreIncomingMessage(
            frame: Data([17, 20, 0, 0, 1, 0x01, 0] + time + Array("Ann: hi all".utf8))))
        #expect(v3.origin == .channel(index: 1))
        #expect(v3.snr == 5)
        #expect(v3.hops == 1)
        #expect(v3.timestamp == 1_800_000_000)
        #expect(v3.text == "Ann: hi all")

        let legacy = try #require(MeshCoreIncomingMessage(
            frame: Data([8, 0, 0xFF, 0] + time + Array("Bo: yo".utf8))))
        #expect(legacy.origin == .channel(index: 0))
        #expect(legacy.snr == nil)
        #expect(legacy.text == "Bo: yo")
    }

    @Test func batteryChannelTuningAutoAdd() throws {
        // 4,100 mV is 0x1004.
        let battery = try #require(MeshCoreBattery(frame: Data([12, 0x04, 0x10, 100, 0, 0, 0, 0xE8, 0x03, 0, 0])))
        #expect(battery.millivolts == 4100)
        #expect(battery.usedKB == 100)
        #expect(battery.totalKB == 1000)
        #expect(MeshCoreBattery(frame: Data([12, 0x04, 0x10]))?.usedKB == nil)

        let secret = Data((0..<16).map { UInt8($0 + 0x10) })
        let channel = try #require(MeshCoreChannel(frame: Data([18, 2] + meshCorePadded("#test", 32) + secret)))
        #expect(channel.index == 2)
        #expect(channel.name == "#test")
        #expect(channel.secret == secret)
        #expect(!channel.isEmpty)
        #expect(MeshCoreChannel(frame: Data([18, 3] + [UInt8](repeating: 0, count: 48)))?.isEmpty == true)

        let tuning = try #require(MeshCoreTuning(frame: Data([23, 0xDC, 0x05, 0, 0, 0xD0, 0x07, 0, 0])))
        #expect(tuning.rxDelay == 1.5)
        #expect(tuning.airtimeFactor == 2)

        #expect(MeshCoreAutoAddConfig(frame: Data([25, 0x06, 3])) == MeshCoreAutoAddConfig(bitmask: 0x06, maxHops: 3))
        #expect(MeshCoreAutoAddConfig(frame: Data([25, 0x06]))?.maxHops == nil)
    }

    @Test func stats() throws {
        // Core: 4,100 mV, 3,600 s up, error flags 5, queue 2.
        let core = try #require(MeshCoreStats(frame: Data([24, 0, 0x04, 0x10, 0x10, 0x0E, 0, 0, 5, 0, 2])))
        #expect(core.core == MeshCoreStats.Core(batteryMillivolts: 4100, uptimeSeconds: 3600, errorFlags: 5, queueLength: 2))
        #expect(core.radio == nil && core.packets == nil)

        // Radio: noise floor -110 (0xFF92), RSSI -90 (0xA6), SNR 7.5 (30), air 100 s and 200 s.
        let radio = try #require(MeshCoreStats(frame: Data([24, 1, 0x92, 0xFF, 0xA6, 30, 100, 0, 0, 0, 200, 0, 0, 0])))
        #expect(radio.radio == MeshCoreStats.Radio(noiseFloor: -110, lastRSSI: -90, lastSNR: 7.5,
                                                   txAirSeconds: 100, rxAirSeconds: 200))

        var packetBytes: [UInt8] = [24, 2]
        for value in [UInt32(10), 20, 30, 40, 50, 60] { packetBytes += meshCoreLE32(value) }
        let sixCounters = try #require(MeshCoreStats(frame: Data(packetBytes)))
        #expect(sixCounters.packets == MeshCoreStats.Packets(received: 10, sent: 20, sentFlood: 30, sentDirect: 40,
                                                             receivedFlood: 50, receivedDirect: 60, receiveErrors: nil))
        let sevenCounters = try #require(MeshCoreStats(frame: Data(packetBytes + meshCoreLE32(7))))
        #expect(sevenCounters.packets?.receiveErrors == 7)
        #expect(MeshCoreStats(frame: Data([24, 9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])) == nil)
    }
}

@Suite struct MeshCorePushTests {
    let key = meshCoreTestKey()
    let prefix: [UInt8] = [0xA1, 0xB2, 0xC3, 0xD4, 0x05, 0x06]

    @Test func pushesThatCarryAKey() {
        #expect(MeshCoreProtocol.pushedKey(Data([0x80] + key)) == key)
        #expect(MeshCoreProtocol.pushedKey(Data([0x81] + key)) == key)
        #expect(MeshCoreProtocol.pushedKey(Data([0x8F] + key)) == key)
        #expect(MeshCoreProtocol.pushedKey(Data([0x83] + key)) == nil)
        #expect(MeshCoreProtocol.pushedKey(Data([0x80] + key.prefix(31))) == nil)
        #expect(MeshCoreProtocol.isPush(Data([0x80])))
        #expect(!MeshCoreProtocol.isPush(Data([0x18])))
        #expect(!MeshCoreProtocol.isPush(Data()))
    }

    @Test func login() throws {
        let success = try #require(MeshCoreLoginResult(
            frame: Data([0x85, 1] + prefix + [0x44, 0x33, 0x22, 0x11, 2, 9])))
        #expect(success.succeeded)
        #expect(success.isAdmin)
        #expect(success.prefix == Data(prefix))
        #expect(success.tag == 0x1122_3344)
        #expect(success.acl == 2)
        #expect(success.firmwareLevel == 9)

        // Older firmware stops after the prefix.
        let short = try #require(MeshCoreLoginResult(frame: Data([0x85, 0] + prefix)))
        #expect(short.succeeded && !short.isAdmin)
        #expect(short.tag == nil)

        let fail = try #require(MeshCoreLoginResult(frame: Data([0x86, 0] + prefix)))
        #expect(!fail.succeeded)
        #expect(!fail.isAdmin)
        #expect(fail.prefix == Data(prefix))
    }

    static func statusFrame(prefix: [UInt8], withErrors: Bool) -> Data {
        var frame: [UInt8] = [0x87, 0] + prefix
        frame += meshCoreLE16(4100)                          // battery mV
        frame += meshCoreLE16(3)                             // tx queue
        frame += meshCoreLE16(UInt16(bitPattern: -110))      // noise floor
        frame += meshCoreLE16(UInt16(bitPattern: -90))       // last RSSI
        for value in [UInt32(1000), 900, 120, 86_400, 500, 400, 700, 300] { frame += meshCoreLE32(value) }
        frame += meshCoreLE16(2)                             // full events
        frame += meshCoreLE16(UInt16(bitPattern: -22))       // last SNR × 4
        frame += meshCoreLE16(11)                            // direct dups
        frame += meshCoreLE16(12)                            // flood dups
        frame += meshCoreLE32(240)                           // rx airtime
        if withErrors { frame += meshCoreLE32(5) }
        return Data(frame)
    }

    @Test func statusResponse() throws {
        let status = try #require(MeshCoreStatus(frame: Self.statusFrame(prefix: prefix, withErrors: true)))
        #expect(status.prefix == Data(prefix))
        #expect(status.batteryMillivolts == 4100)
        #expect(status.txQueueLength == 3)
        #expect(status.noiseFloor == -110)
        #expect(status.lastRSSI == -90)
        #expect(status.received == 1000)
        #expect(status.sent == 900)
        #expect(status.airtimeSeconds == 120)
        #expect(status.uptimeSeconds == 86_400)
        #expect(status.sentFlood == 500)
        #expect(status.sentDirect == 400)
        #expect(status.receivedFlood == 700)
        #expect(status.receivedDirect == 300)
        #expect(status.fullEvents == 2)
        #expect(status.lastSNR == -5.5)
        #expect(status.directDuplicates == 11)
        #expect(status.floodDuplicates == 12)
        #expect(status.rxAirtimeSeconds == 240)
        #expect(status.receiveErrors == 5)
        #expect(MeshCoreStatus(frame: Self.statusFrame(prefix: prefix, withErrors: false))?.receiveErrors == nil)
    }

    @Test func receivedPackets() throws {
        let log = try #require(MeshCoreReceivedPacket(frame: Data([0x88, 30, 0xA6, 1, 2, 3])))
        #expect(log.snr == 7.5)
        #expect(log.rssi == -90)
        #expect(log.payload == Data([1, 2, 3]))
        // RAW_DATA has a reserved byte before the payload.
        let raw = try #require(MeshCoreReceivedPacket(frame: Data([0x84, 0xF4, 0xA6, 0, 1, 2])))
        #expect(raw.snr == -3)
        #expect(raw.payload == Data([1, 2]))
    }

    @Test func traceData() throws {
        // Two one-byte hops heard at 10 dB and -3 dB, and 5 dB on the way back.
        let trace = try #require(MeshCoreTrace(
            frame: Data([0x89, 0, 2, 0, 0x44, 0x33, 0x22, 0x11, 7, 0, 0, 0, 0xA1, 0xB2, 40, 0xF4, 20])))
        #expect(trace.tag == 0x1122_3344)
        #expect(trace.auth == 7)
        #expect(trace.hashes == [Data([0xA1]), Data([0xB2])])
        #expect(trace.hopSNRs == [10, -3])
        #expect(trace.finalSNR == 5)

        // Two-byte hashes: flags say exponent 1, so four path bytes are two hops.
        let wide = try #require(MeshCoreTrace(
            frame: Data([0x89, 0, 4, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0xA1, 0xB2, 0xC3, 0xD4, 8, 12, 16])))
        #expect(wide.hashes == [Data([0xA1, 0xB2]), Data([0xC3, 0xD4])])
        #expect(wide.hopSNRs == [2, 3])
        #expect(wide.finalSNR == 4)

        // No hops at all: only the final figure.
        let direct = try #require(MeshCoreTrace(frame: Data([0x89, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 24])))
        #expect(direct.hashes.isEmpty)
        #expect(direct.finalSNR == 6)
    }

    @Test func telemetryAndPathDiscovery() throws {
        let telemetry = try #require(MeshCoreTelemetryResponse(
            frame: Data([0x8B, 0] + prefix + [1, 0x74, 0x01, 0x9B, 2, 0x67, 0x00, 0xEB])))
        #expect(telemetry.prefix == Data(prefix))
        #expect(telemetry.readings == [
            MeshCoreLPPReading(channel: 1, value: .voltage(volts: 4.11)),
            MeshCoreLPPReading(channel: 2, value: .temperature(celsius: 23.5)),
        ])

        // Out: two one-byte hops. In: one two-byte hop (0x41 = size 2, one hop).
        let discovery = try #require(MeshCorePathDiscovery(
            frame: Data([0x8D, 0] + prefix + [0x02, 0x11, 0x22, 0x41, 0x33, 0x44])))
        #expect(discovery.outPath == [Data([0x11]), Data([0x22])])
        #expect(discovery.inPath == [Data([0x33, 0x44])])
        // A path byte of 0xFF is an empty path, not an error.
        let none = try #require(MeshCorePathDiscovery(frame: Data([0x8D, 0] + prefix + [0xFF, 0xFF])))
        #expect(none.outPath.isEmpty && none.inPath.isEmpty)
    }
}

@Suite struct MeshCoreRobustnessTests {

    /// Every parser, given one frame.
    static func parseEverything(_ frame: Data) {
        _ = MeshCoreSelfInfo(frame: frame)
        _ = MeshCoreDeviceInfo(frame: frame)
        _ = MeshCoreContact(frame: frame)
        _ = MeshCoreIncomingMessage(frame: frame)
        _ = MeshCoreSent(frame: frame)
        _ = MeshCoreBattery(frame: frame)
        _ = MeshCoreChannel(frame: frame)
        _ = MeshCoreTuning(frame: frame)
        _ = MeshCoreStats(frame: frame)
        _ = MeshCoreAutoAddConfig(frame: frame)
        _ = MeshCoreSendConfirmed(frame: frame)
        _ = MeshCoreLoginResult(frame: frame)
        _ = MeshCoreStatus(frame: frame)
        _ = MeshCoreReceivedPacket(frame: frame)
        _ = MeshCoreTrace(frame: frame)
        _ = MeshCoreTelemetryResponse(frame: frame)
        _ = MeshCorePathDiscovery(frame: frame)
        _ = MeshCoreProtocol.errorCode(of: frame)
        _ = MeshCoreProtocol.contactsCount(frame)
        _ = MeshCoreProtocol.contactsEnd(frame)
        _ = MeshCoreProtocol.currentTime(frame)
        _ = MeshCoreProtocol.exportedContact(frame)
        _ = MeshCoreProtocol.pushedKey(frame)
        _ = MeshCoreLPP.readings(from: frame)
    }

    @Test func shortFramesAreRefused() {
        let key = meshCoreTestKey()
        let prefix: [UInt8] = [0xA1, 0xB2, 0xC3, 0xD4, 0x05, 0x06]
        // Each frame with the shortest length that still parses. One byte
        // less must be refused, and no shorter cut may trap.
        let minimal: [(frame: Data, parses: (Data) -> Bool)] = [
            (MeshCoreReplyTests.selfInfoFrame(key: key, name: ""), { MeshCoreSelfInfo(frame: $0) != nil }),
            (Data([13, 8]), { MeshCoreDeviceInfo(frame: $0) != nil }),
            (meshCoreContactFrame(key: key, name: "x").prefix(144), { MeshCoreContact(frame: $0) != nil }),
            (Data([16, 0, 0, 0] + prefix + [0xFF, 0, 1, 2, 3, 4]), { MeshCoreIncomingMessage(frame: $0) != nil }),
            (Data([7] + prefix + [0xFF, 2, 1, 2, 3, 4, 9, 9, 9, 9]), { MeshCoreIncomingMessage(frame: $0) != nil }),
            (Data([17, 0, 0, 0, 1, 0xFF, 0, 1, 2, 3, 4]), { MeshCoreIncomingMessage(frame: $0) != nil }),
            (Data([8, 1, 0xFF, 0, 1, 2, 3, 4]), { MeshCoreIncomingMessage(frame: $0) != nil }),
            (Data([6, 0, 1, 2, 3, 4, 5, 6, 7, 8]), { MeshCoreSent(frame: $0) != nil }),
            (Data([12, 1, 2]), { MeshCoreBattery(frame: $0) != nil }),
            (Data([18, 0] + [UInt8](repeating: 0, count: 48)), { MeshCoreChannel(frame: $0) != nil }),
            (Data([23, 1, 2, 3, 4, 5, 6, 7, 8]), { MeshCoreTuning(frame: $0) != nil }),
            (Data([24, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9]), { MeshCoreStats(frame: $0) != nil }),
            (Data([24, 1] + [UInt8](repeating: 0, count: 12)), { MeshCoreStats(frame: $0) != nil }),
            (Data([24, 2] + [UInt8](repeating: 0, count: 24)), { MeshCoreStats(frame: $0) != nil }),
            (Data([25, 1]), { MeshCoreAutoAddConfig(frame: $0) != nil }),
            (Data([0x82, 1, 2, 3, 4, 5, 6, 7, 8]), { MeshCoreSendConfirmed(frame: $0) != nil }),
            (Data([0x85, 1] + prefix), { MeshCoreLoginResult(frame: $0) != nil }),
            (Data([0x86, 0] + prefix), { MeshCoreLoginResult(frame: $0) != nil }),
            (MeshCorePushTests.statusFrame(prefix: prefix, withErrors: false), { MeshCoreStatus(frame: $0) != nil }),
            (Data([0x88, 1, 2]), { MeshCoreReceivedPacket(frame: $0) != nil }),
            (Data([0x84, 1, 2, 0]), { MeshCoreReceivedPacket(frame: $0) != nil }),
            (Data([0x89, 0, 2, 0, 1, 2, 3, 4, 5, 6, 7, 8, 0xA1, 0xB2, 1, 2]), { MeshCoreTrace(frame: $0) != nil }),
            (Data([0x8B, 0] + prefix), { MeshCoreTelemetryResponse(frame: $0) != nil }),
            (Data([0x8D, 0] + prefix + [0x01, 0x11, 0xFF]), { MeshCorePathDiscovery(frame: $0) != nil }),
            (Data([2, 1, 2, 3, 4]), { MeshCoreProtocol.contactsCount($0) != nil }),
            (Data([4, 1, 2, 3, 4]), { MeshCoreProtocol.contactsEnd($0) != nil }),
            (Data([9, 1, 2, 3, 4]), { MeshCoreProtocol.currentTime($0) != nil }),
            (Data([11, 1]), { MeshCoreProtocol.exportedContact($0) != nil }),
            (Data([0x80] + key), { MeshCoreProtocol.pushedKey($0) != nil }),
        ]
        for (index, entry) in minimal.enumerated() {
            #expect(entry.parses(entry.frame), "frame \(index) should parse at full length")
            #expect(!entry.parses(entry.frame.dropLast()), "frame \(index) should be refused one byte short")
            for length in 0..<entry.frame.count {
                // A slice with a non-zero start index, as a link might hand over.
                let cut = (Data([0xEE]) + entry.frame.prefix(length)).dropFirst()
                #expect(!entry.parses(cut), "frame \(index) cut to \(length) bytes")
                Self.parseEverything(cut)
            }
        }
    }

    @Test func garbageNeverTraps() {
        var generator = SystemRandomNumberGenerator()
        let codes: [UInt8] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 16, 17, 18, 23, 24, 25,
                              0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A, 0x8B, 0x8D, 0x8F, 0x90, 0xFF]
        for code in codes {
            for _ in 0..<60 {
                let length = Int.random(in: 0...200, using: &generator)
                let body = (0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) }
                Self.parseEverything(Data([code] + body))
            }
            // All 0xFF: the largest lengths and counts a field can claim.
            Self.parseEverything(Data([code] + [UInt8](repeating: 0xFF, count: 40)))
        }
        Self.parseEverything(Data())
    }

    @Test func aTraceThatClaimsMoreThanItHoldsIsRefused() {
        // Path length 200 in a 14-byte frame.
        #expect(MeshCoreTrace(frame: Data([0x89, 0, 200, 0, 1, 2, 3, 4, 5, 6, 7, 8, 1, 2])) == nil)
        // The hops are there but not their SNRs.
        #expect(MeshCoreTrace(frame: Data([0x89, 0, 2, 0, 1, 2, 3, 4, 5, 6, 7, 8, 0xA1, 0xB2, 1])) == nil)
    }
}

@Suite struct MeshCoreFramingTests {

    static func radioFrame(_ payload: [UInt8]) -> Data {
        Data([0x3E] + meshCoreLE16(UInt16(payload.count)) + payload)
    }

    @Test func encodingForTheRadio() {
        #expect(MeshCoreFraming.encode(Data([22, 3])) == Data([0x3C, 2, 0, 22, 3]))
        let long = Data(repeating: 7, count: 300)
        #expect(MeshCoreFraming.encode(long).prefix(3) == Data([0x3C, 0x2C, 0x01]))
    }

    @Test func framesSurviveJunkAndSplitting() {
        let first: [UInt8] = [5, 1, 2, 3]
        let second: [UInt8] = [0x83]
        var stream = Data("boot log line\r\n".utf8)
        stream += Self.radioFrame(first)
        stream += Data([0x00, 0x13, 0x37])
        stream += Self.radioFrame(second)

        // All at once.
        var decoder = MeshCoreFrameDecoder()
        #expect(decoder.consume(stream) == [Data(first), Data(second)])

        // One byte at a time.
        decoder = MeshCoreFrameDecoder()
        var frames: [Data] = []
        for byte in stream { frames += decoder.consume(Data([byte])) }
        #expect(frames == [Data(first), Data(second)])

        // Split in the middle of a header and of a payload.
        decoder = MeshCoreFrameDecoder()
        let framed = Self.radioFrame(first)
        #expect(decoder.consume(framed.prefix(2)).isEmpty)
        #expect(decoder.consume(framed.dropFirst(2).prefix(3)).isEmpty)
        #expect(decoder.consume(framed.dropFirst(5)) == [Data(first)])
    }

    @Test func aZeroLengthIsNoFrame() {
        var decoder = MeshCoreFrameDecoder()
        let stream = Data([0x3E, 0, 0]) + Self.radioFrame([9, 1, 2, 3, 4])
        #expect(decoder.consume(stream) == [Data([9, 1, 2, 3, 4])])
    }

    @Test func oversizeFramesAreDropped() {
        var decoder = MeshCoreFrameDecoder()
        // A header claiming 301 bytes, then filler that holds no marker.
        var stream = Data([0x3E, 0x2D, 0x01]) + Data(repeating: 0x55, count: 301)
        stream += Self.radioFrame([10])
        #expect(decoder.consume(stream) == [Data([10])])

        // Exactly 300 is still accepted.
        decoder = MeshCoreFrameDecoder()
        let largest = [UInt8](repeating: 0x42, count: 300)
        #expect(decoder.consume(Self.radioFrame(largest)) == [Data(largest)])
    }

    @Test func theMarkerOfTheOtherDirectionIsNotAFrame() {
        var decoder = MeshCoreFrameDecoder()
        // `<` starts frames to the radio; an echo of one must not be read.
        let stream = Data([0x3C, 2, 0, 22, 3]) + Self.radioFrame([0])
        #expect(decoder.consume(stream) == [Data([0])])
    }

    @Test func junkDoesNotPileUp() {
        var decoder = MeshCoreFrameDecoder()
        for _ in 0..<1000 { #expect(decoder.consume(Data(repeating: 0x41, count: 512)).isEmpty) }
        #expect(decoder.consume(Self.radioFrame([10])) == [Data([10])])
    }
}

@Suite struct MeshCoreHelperTests {

    @Test func pathByte() throws {
        #expect(MeshCorePath(byte: 0xFF) == nil)

        let direct = try #require(MeshCorePath(byte: 0x00))
        #expect(direct.hops == 0 && direct.hashSize == 1 && direct.byteLength == 0)

        let three = try #require(MeshCorePath(byte: 0x03))
        #expect(three.hops == 3 && three.hashSize == 1 && three.byteLength == 3)
        #expect(three.hashes(in: Data([1, 2, 3, 9, 9])) == [Data([1]), Data([2]), Data([3])])

        // Top two bits 01: two bytes per hop.
        let wide = try #require(MeshCorePath(byte: 0x42))
        #expect(wide.hops == 2 && wide.hashSize == 2 && wide.byteLength == 4)
        #expect(wide.hashes(in: Data([1, 2, 3, 4])) == [Data([1, 2]), Data([3, 4])])
        // Fewer bytes than the path byte claims: what is there, no trap.
        #expect(wide.hashes(in: Data([1, 2, 3])) == [Data([1, 2])])

        // Top two bits 10: three bytes per hop; low six bits are the hops.
        let widest = try #require(MeshCorePath(byte: 0xBF))
        #expect(widest.hops == 63 && widest.hashSize == 3)
    }

    @Test func cayenneLPP() {
        let payload = Data([
            1, 0x67, 0x00, 0xEB,                                           // 23.5 °C
            1, 0x67, 0xFF, 0xCE,                                           // -5.0 °C
            2, 0x68, 0x64,                                                 // 50 %
            3, 0x73, 0x27, 0x8D,                                           // 1012.5 hPa
            1, 0x74, 0x01, 0x9B,                                           // 4.11 V
            1, 0x75, 0x00, 0xFA,                                           // 0.25 A
            4, 0x88, 0x05, 0xC3, 0x95, 0xED, 0x51, 0xFE, 0x00, 0x04, 0xD2, // 37.7749, -122.4194, 12.34 m
        ])
        let readings = MeshCoreLPP.readings(from: payload)
        #expect(readings.count == 7)
        #expect(readings[0] == MeshCoreLPPReading(channel: 1, value: .temperature(celsius: 23.5)))
        #expect(readings[1] == MeshCoreLPPReading(channel: 1, value: .temperature(celsius: -5)))
        #expect(readings[2] == MeshCoreLPPReading(channel: 2, value: .humidity(percent: 50)))
        #expect(readings[3] == MeshCoreLPPReading(channel: 3, value: .barometer(hectopascals: 1012.5)))
        #expect(readings[4] == MeshCoreLPPReading(channel: 1, value: .voltage(volts: 4.11)))
        #expect(readings[5] == MeshCoreLPPReading(channel: 1, value: .current(amperes: 0.25)))
        #expect(readings[6] == MeshCoreLPPReading(
            channel: 4, value: .gps(latitude: 37.7749, longitude: -122.4194, altitudeMeters: 12.34)))
    }

    @Test func cayenneLPPStopsAtWhatItCannotRead() {
        // An unknown type after one good reading.
        #expect(MeshCoreLPP.readings(from: Data([1, 0x74, 0x01, 0x9B, 2, 0x01, 0xFF, 3, 0x68, 0x64])).count == 1)
        // A reading cut short.
        #expect(MeshCoreLPP.readings(from: Data([1, 0x74, 0x01, 0x9B, 2, 0x88, 0x05, 0xC3])).count == 1)
        // Zero padding is not a reading.
        #expect(MeshCoreLPP.readings(from: Data([0, 0, 0, 0])).isEmpty)
        #expect(MeshCoreLPP.readings(from: Data()).isEmpty)
        #expect(MeshCoreLPP.readings(from: Data([1])).isEmpty)
    }

    @Test func channelSecrets() {
        // izOH6cXN6mrJ5e26oRXNcg== decoded.
        #expect(MeshCoreChannelSecret.publicKey
                == Data([0x8B, 0x33, 0x87, 0xE9, 0xC5, 0xCD, 0xEA, 0x6A, 0xC9, 0xE5, 0xED, 0xBA, 0xA1, 0x15, 0xCD, 0x72]))
        // printf '#test' | shasum -a 256 → 9cd8fcf22a47333b591d96a2b848b73f…
        #expect(MeshCoreChannelSecret.derive(fromName: "#test")
                == Data([0x9C, 0xD8, 0xFC, 0xF2, 0x2A, 0x47, 0x33, 0x3B, 0x59, 0x1D, 0x96, 0xA2, 0xB8, 0x48, 0xB7, 0x3F]))
        // printf '#general' | shasum -a 256 → 4c49f3f24629f5ee4ad5b3965db47985…
        #expect(MeshCoreChannelSecret.derive(fromName: "#general")
                == Data([0x4C, 0x49, 0xF3, 0xF2, 0x46, 0x29, 0xF5, 0xEE, 0x4A, 0xD5, 0xB3, 0x96, 0x5D, 0xB4, 0x79, 0x85]))
        #expect(MeshCoreChannelSecret.derive(fromName: "test") == nil)
        #expect(MeshCoreChannelSecret.derive(fromName: "") == nil)
    }

    @Test func hexAndTruncation() {
        #expect(Data([0x00, 0xAB, 0xFF]).meshCoreHex == "00abff")
        #expect(Data(meshCoreHex: "00ABff") == Data([0x00, 0xAB, 0xFF]))
        #expect(Data(meshCoreHex: "0") == nil)
        #expect(Data(meshCoreHex: "zz") == nil)
        #expect(MeshCoreProtocol.truncate("héllo", toBytes: 2) == "h")
        #expect(MeshCoreProtocol.truncate("héllo", toBytes: 3) == "hé")
        #expect(MeshCoreProtocol.truncate("hi", toBytes: 31) == "hi")
        #expect(MeshCoreProtocol.maxChannelTextBytes(senderName: "Base") == 140)
        #expect(MeshCoreProtocol.maxChannelTextBytes(senderName: String(repeating: "n", count: 31)) == 127)
    }
}

@Suite struct MeshCoreMappingTests {

    @Test func bandwidthCodes() {
        #expect(MeshCoreMapping.bandwidthCode(forHz: 31_250) == 31)
        #expect(MeshCoreMapping.bandwidthCode(forHz: 62_500) == 62)
        #expect(MeshCoreMapping.bandwidthCode(forHz: 125_000) == 125)
        #expect(MeshCoreMapping.bandwidthCode(forHz: 250_000) == 250)
        #expect(MeshCoreMapping.bandwidthCode(forHz: 500_000) == 500)
        #expect(MeshCoreMapping.bandwidthHz(forCode: 31, current: 250_000) == 31_250)
        #expect(MeshCoreMapping.bandwidthHz(forCode: 62, current: 250_000) == 62_500)
        #expect(MeshCoreMapping.bandwidthHz(forCode: 125, current: 250_000) == 125_000)
        // A narrow bandwidth the code can only round stays exact when untouched.
        #expect(MeshCoreMapping.bandwidthCode(forHz: 41_670) == 42)
        #expect(MeshCoreMapping.bandwidthHz(forCode: 42, current: 41_670) == 41_670)
    }

    @Test func batteryPercentIsALineFromEmptyToFull() {
        #expect(MeshCoreMapping.batteryPercent(millivolts: 3000) == 0)
        #expect(MeshCoreMapping.batteryPercent(millivolts: 3300) == 0)
        #expect(MeshCoreMapping.batteryPercent(millivolts: 3750) == 50)
        #expect(MeshCoreMapping.batteryPercent(millivolts: 4200) == 100)
        #expect(MeshCoreMapping.batteryPercent(millivolts: 5000) == 100)
    }

    @Test func channelTextIsAttributedOnlyToOneContactOfThatName() {
        let names: [String: [UInt32]] = ["Ann": [10], "Twin": [20, 21]]
        #expect(MeshCoreMapping.attributeChannelText("Ann: hi: there", namesToNodes: names) == (10, "hi: there"))
        let twin = MeshCoreMapping.attributeChannelText("Twin: hi", namesToNodes: names)
        #expect(twin == (MeshCoreMapping.unknownChannelSender, "Twin: hi"))
        let stranger = MeshCoreMapping.attributeChannelText("Zed: hi", namesToNodes: names)
        #expect(stranger == (MeshCoreMapping.unknownChannelSender, "Zed: hi"))
        let bare = MeshCoreMapping.attributeChannelText("no separator", namesToNodes: names)
        #expect(bare == (MeshCoreMapping.unknownChannelSender, "no separator"))
    }

    @Test func aReplayedMessageKeepsItsPacketID() throws {
        let prefix: [UInt8] = [0xA1, 0xB2, 0xC3, 0xD4, 0x05, 0x06]
        let frame = Data([16, 30, 0, 0] + prefix + [0xFF, 0, 0x00, 0xD2, 0x49, 0x6B] + Array("hello".utf8))
        let message = try #require(MeshCoreIncomingMessage(frame: frame))
        let first = try #require(MeshCoreMapping.directPacket(message, myNodeNum: 1))
        let second = try #require(MeshCoreMapping.directPacket(message, myNodeNum: 1))
        #expect(first.id == second.id)
        #expect(first.id != 0)
        #expect(first.from == 0xA1B2_C3D4)
        #expect(first.to == 1)
        #expect(first.rxTime == 1_800_000_000)
        #expect(first.rxSnr == 7.5)

        var later = frame
        later[12] = 0x01
        let laterMessage = try #require(MeshCoreIncomingMessage(frame: later))
        let other = try #require(MeshCoreMapping.directPacket(laterMessage, myNodeNum: 1))
        #expect(other.id != first.id)
    }

    @Test func channelsMapBothWays() throws {
        let secret = Data((0..<16).map { UInt8($0) })
        let primary = MeshCoreMapping.channel(from: MeshCoreChannel(index: 0, name: "Public", secret: secret))
        #expect(primary.role == .primary)
        #expect(primary.settings.psk == secret)
        #expect(MeshCoreMapping.channel(from: MeshCoreChannel(index: 1, name: "#a", secret: secret)).role == .secondary)
        #expect(MeshCoreMapping.channel(from: MeshCoreChannel(index: 2, name: "", secret: Data(count: 16))).role == .disabled)

        var cleared = Channel()
        cleared.index = 2
        cleared.role = .disabled
        cleared.settings.name = "old"
        #expect(try MeshCoreMapping.meshCoreChannel(from: cleared).get()
                == MeshCoreChannel(index: 2, name: "", secret: Data(count: 16)))

        var hashtag = Channel()
        hashtag.index = 1
        hashtag.role = .secondary
        hashtag.settings.name = "#test"
        hashtag.settings.psk = Data([1])
        #expect(try MeshCoreMapping.meshCoreChannel(from: hashtag).get().secret
                == MeshCoreChannelSecret.derive(fromName: "#test"))

        var unusable = hashtag
        unusable.settings.name = "Private"
        #expect(MeshCoreMapping.meshCoreChannel(from: unusable)
                == .failure(.unusableKey(name: "Private", keyBytes: 1)))
    }
}
