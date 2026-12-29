import CryptoKit
import Foundation

// The MeshCore companion-radio wire format, as written down in
// docs/meshcore-companion-protocol.md. Everything in this file is pure: it
// turns values into frames and frames into values, and touches no link.
//
// All integers are little-endian. Offsets count from byte 0 of a frame, which
// is the code byte. A "prefix" is the first 6 bytes of a 32-byte public key.

// MARK: - Limits and constants

public enum MeshCoreProtocol {
    /// Largest frame this app sends. Unverified in the notes (`MAX_FRAME_SIZE`).
    public static let maxSendFrame = 172
    /// Largest frame accepted from the radio.
    public static let maxReceiveFrame = 300
    /// Longest text this app lets the user type, in UTF-8 bytes. The notes
    /// give "about 160" on air, unverified, so this stays well inside it.
    public static let maxTextBytes = 140
    /// The on-air text budget the notes give (unverified `MAX_TEXT_LEN`). A
    /// channel message spends part of it on the `name: ` the radio adds.
    public static let airTextBytes = 160
    public static let keyLength = 32
    public static let prefixLength = 6
    /// Longest contact or node name: a 32-byte field with a terminator.
    public static let maxNameBytes = 31
    public static let secretLength = 16
    /// Longest login password, in bytes.
    public static let maxPasswordBytes = 15
    /// The protocol version asked for in DEVICE_QUERY; 3 selects V3 message frames.
    public static let targetVersion: UInt8 = 3
    public static let appName = "MeshDash"
    /// Prefix people see on an exported contact.
    public static let contactURIScheme = "meshcore://"
    /// An imported advert must make a frame longer than this.
    public static let minimumImportFrame = 98

    /// The longest text that fits a channel message once the radio has put
    /// `name: ` in front of it.
    public static func maxChannelTextBytes(senderName: String) -> Int {
        max(0, min(maxTextBytes, airTextBytes - senderName.utf8.count - 2))
    }
}

/// Commands, app to radio.
public enum MeshCoreCommand: UInt8, Sendable {
    case appStart = 1
    case sendTextMessage = 2
    case sendChannelTextMessage = 3
    case getContacts = 4
    case getDeviceTime = 5
    case setDeviceTime = 6
    case sendSelfAdvert = 7
    case setAdvertName = 8
    case addUpdateContact = 9
    case syncNextMessage = 10
    case setRadioParams = 11
    case setRadioTxPower = 12
    case resetPath = 13
    case setAdvertLatLon = 14
    case removeContact = 15
    case shareContact = 16
    case exportContact = 17
    case importContact = 18
    case reboot = 19
    case getBatteryAndStorage = 20
    case setTuningParams = 21
    case deviceQuery = 22
    case sendLogin = 26
    case sendStatusRequest = 27
    case logout = 29
    case getContactByKey = 30
    case getChannel = 31
    case setChannel = 32
    case sendTracePath = 36
    case setDevicePIN = 37
    case setOtherParams = 38
    case sendTelemetryRequest = 39
    case getTuningParams = 43
    case factoryReset = 51
    case sendPathDiscoveryRequest = 52
    case getStats = 56
    case setAutoAddConfig = 58
    case getAutoAddConfig = 59
}

/// Replies, radio to app. These answer the one request in flight.
public enum MeshCoreReply: UInt8, Sendable {
    case ok = 0
    case error = 1
    case contactsStart = 2
    case contact = 3
    case endOfContacts = 4
    case selfInfo = 5
    case sent = 6
    case contactMessage = 7
    case channelMessage = 8
    case currentTime = 9
    case noMoreMessages = 10
    case exportContact = 11
    case batteryAndStorage = 12
    case deviceInfo = 13
    case contactMessageV3 = 16
    case channelMessageV3 = 17
    case channelInfo = 18
    case tuningParams = 23
    case stats = 24
    case autoAddConfig = 25
}

/// Pushes: frames the radio sends on its own. Every code is 0x80 or above.
public enum MeshCorePush: UInt8, Sendable {
    case advert = 0x80
    case pathUpdated = 0x81
    case sendConfirmed = 0x82
    case messageWaiting = 0x83
    case rawData = 0x84
    case loginSuccess = 0x85
    case loginFail = 0x86
    case statusResponse = 0x87
    case logRxData = 0x88
    case traceData = 0x89
    case newAdvert = 0x8A
    case telemetryResponse = 0x8B
    case pathDiscoveryResponse = 0x8D
    case contactDeleted = 0x8F
    case contactsFull = 0x90

    /// The first code that is a push rather than a reply.
    public static let firstCode: UInt8 = 0x80
}

/// The code carried by an ERR reply.
public enum MeshCoreErrorCode: UInt8, Sendable {
    case unsupported = 1
    case notFound = 2
    case tableFull = 3
    case badState = 4
    case fileError = 5
    case illegalArgument = 6

    public var plainDescription: String {
        switch self {
        case .unsupported: "the radio does not support that"
        case .notFound: "the radio could not find it"
        case .tableFull: "the radio's table is full"
        case .badState: "the radio is busy with something else"
        case .fileError: "the radio could not save it"
        case .illegalArgument: "the radio rejected the value"
        }
    }
}

public enum MeshCoreTextType: UInt8, Sendable {
    case plain = 0
    case cliData = 1
    case signed = 2
    case cliCommand = 3
}

public enum MeshCoreContactType: UInt8, Sendable {
    case chat = 1
    case repeater = 2
    case roomServer = 3
    case sensor = 4

    public var displayName: String {
        switch self {
        case .chat: "Chat"
        case .repeater: "Repeater"
        case .roomServer: "Room Server"
        case .sensor: "Sensor"
        }
    }
}

public enum MeshCoreStatsType: UInt8, Sendable {
    case core = 0
    case radio = 1
    case packets = 2
}

// MARK: - Bounds-checked reading and writing

/// Reads little-endian fields out of a frame. Every accessor returns nil
/// rather than reading past the end.
struct MeshCoreReader {
    let bytes: [UInt8]

    init(_ data: Data) { bytes = [UInt8](data) }

    var count: Int { bytes.count }

    func u8(_ offset: Int) -> UInt8? {
        offset >= 0 && offset < bytes.count ? bytes[offset] : nil
    }

    func i8(_ offset: Int) -> Int8? { u8(offset).map { Int8(bitPattern: $0) } }

    func u16(_ offset: Int) -> UInt16? {
        guard offset >= 0, offset <= bytes.count - 2 else { return nil }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    func i16(_ offset: Int) -> Int16? { u16(offset).map { Int16(bitPattern: $0) } }

    func u32(_ offset: Int) -> UInt32? {
        guard offset >= 0, offset <= bytes.count - 4 else { return nil }
        return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }

    func i32(_ offset: Int) -> Int32? { u32(offset).map { Int32(bitPattern: $0) } }

    func data(_ offset: Int, _ length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset <= bytes.count - length else { return nil }
        return Data(bytes[offset..<(offset + length)])
    }

    /// Everything from `offset` to the end; empty when the frame stops there.
    func rest(_ offset: Int) -> Data? {
        guard offset >= 0, offset <= bytes.count else { return nil }
        return Data(bytes[offset...])
    }

    /// A fixed-width text field that stops at the first NUL.
    func text(_ offset: Int, _ length: Int) -> String? {
        guard let field = data(offset, length) else { return nil }
        return String(decoding: field.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// Text that runs to the end of the frame, without any trailing NULs.
    func trailingText(_ offset: Int) -> String? {
        guard let field = rest(offset) else { return nil }
        return String(decoding: field.prefix { $0 != 0 }, as: UTF8.self)
    }
}

extension Data {
    mutating func appendLE(_ value: UInt16) {
        append(UInt8(value & 0xFF)); append(UInt8(value >> 8))
    }

    mutating func appendLE(_ value: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { append(UInt8((value >> UInt32(shift)) & 0xFF)) }
    }

    mutating func appendLE(_ value: Int32) { appendLE(UInt32(bitPattern: value)) }

    /// Appends `text` as a field of exactly `length` bytes, cut on a character
    /// boundary and padded with NULs. The last byte is always a NUL.
    mutating func appendPadded(_ text: String, length: Int) {
        let cut = MeshCoreProtocol.truncate(text, toBytes: length - 1)
        append(Data(cut.utf8))
        append(Data(count: length - cut.utf8.count))
    }

    /// Lower-case hex, as contacts are shown in `meshcore://` links.
    var meshCoreHex: String { map { String(format: "%02x", $0) }.joined() }

    init?(meshCoreHex text: String) {
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        func value(_ digit: UInt8) -> UInt8? {
            switch digit {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
            default: nil
            }
        }
        var out = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = value(digits[index]), let low = value(digits[index + 1]) else { return nil }
            out.append(high << 4 | low)
        }
        self = out
    }
}

extension MeshCoreProtocol {
    /// Cuts text to at most `limit` UTF-8 bytes without splitting a character.
    static func truncate(_ text: String, toBytes limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        var used = 0
        for character in text {
            let size = String(character).utf8.count
            if used + size > limit { break }
            result.append(character)
            used += size
        }
        return result
    }

    /// The code byte of a frame, or nil for an empty one.
    public static func code(of frame: Data) -> UInt8? { frame.first }

    /// True for a frame the radio sent on its own.
    public static func isPush(_ frame: Data) -> Bool {
        (frame.first ?? 0) >= MeshCorePush.firstCode
    }

    /// The error code of an ERR reply. Nil when the frame is not ERR, or
    /// carries a code this app does not know.
    public static func errorCode(of frame: Data) -> MeshCoreErrorCode? {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.error.rawValue, let raw = reader.u8(1) else { return nil }
        return MeshCoreErrorCode(rawValue: raw)
    }

    /// CONTACTS_START: how many contacts will follow.
    public static func contactsCount(_ frame: Data) -> UInt32? {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.contactsStart.rawValue else { return nil }
        return reader.u32(1)
    }

    /// END_OF_CONTACTS: the newest `lastmod` among the contacts sent.
    public static func contactsEnd(_ frame: Data) -> UInt32? {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.endOfContacts.rawValue else { return nil }
        return reader.u32(1)
    }

    /// CURR_TIME: the radio's clock, seconds since 1970.
    public static func currentTime(_ frame: Data) -> UInt32? {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.currentTime.rawValue else { return nil }
        return reader.u32(1)
    }

    /// EXPORT_CONTACT: the advert blob.
    public static func exportedContact(_ frame: Data) -> Data? {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.exportContact.rawValue,
              let blob = reader.rest(1), !blob.isEmpty else { return nil }
        return blob
    }

    /// The 32-byte key carried by ADVERT, PATH_UPDATED and CONTACT_DELETED.
    public static func pushedKey(_ frame: Data) -> Data? {
        let reader = MeshCoreReader(frame)
        guard let code = reader.u8(0),
              [MeshCorePush.advert.rawValue, MeshCorePush.pathUpdated.rawValue,
               MeshCorePush.contactDeleted.rawValue].contains(code) else { return nil }
        return reader.data(1, keyLength)
    }

    /// Turns a `meshcore://<hex>` link, or bare hex, into the advert blob.
    public static func contactBlob(fromURI uri: String) -> Data? {
        var text = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix(contactURIScheme) { text.removeFirst(contactURIScheme.count) }
        guard !text.isEmpty else { return nil }
        return Data(meshCoreHex: text)
    }

    public static func contactURI(for blob: Data) -> String {
        contactURIScheme + blob.meshCoreHex
    }
}

// MARK: - Path byte

/// The route described by a path byte: how many hops, and how many bytes of
/// each repeater's key identify it.
public struct MeshCorePath: Sendable, Hashable {
    public static let noPath: UInt8 = 0xFF

    public var hops: Int
    public var hashSize: Int
    public var byteLength: Int { hops * hashSize }

    /// Nil for `0xFF`: no path. In a contact record that means the route is
    /// unknown and messages flood; in a received message, that it came direct.
    public init?(byte: UInt8) {
        guard byte != Self.noPath else { return nil }
        hops = Int(byte & 0x3F)
        hashSize = Int(byte >> 6) + 1
    }

    /// Splits path bytes into one hash per hop. Stops early if the bytes run out.
    public func hashes(in bytes: Data) -> [Data] {
        let raw = [UInt8](bytes)
        var result: [Data] = []
        for hop in 0..<hops {
            let start = hop * hashSize
            guard start + hashSize <= raw.count else { break }
            result.append(Data(raw[start..<(start + hashSize)]))
        }
        return result
    }
}

// MARK: - Replies

public struct MeshCoreSelfInfo: Sendable, Hashable {
    public var advertType: UInt8
    public var txPower: Int
    public var maxTxPower: Int
    public var publicKey: Data
    /// Degrees × 1e6.
    public var latitudeE6: Int32
    public var longitudeE6: Int32
    public var multiAcks: UInt8
    public var advertLocationPolicy: UInt8
    /// Base bits 0-1, location 2-3, environment 4-5.
    public var telemetryBits: UInt8
    public var manualAddContacts: Bool
    public var frequencyKHz: UInt32
    public var bandwidthHz: UInt32
    public var spreadingFactor: UInt8
    public var codingRate: UInt8
    public var name: String

    public var latitude: Double { Double(latitudeE6) / 1e6 }
    public var longitude: Double { Double(longitudeE6) / 1e6 }
    public var hasPosition: Bool { latitudeE6 != 0 || longitudeE6 != 0 }
    public var prefix: Data { publicKey.prefix(MeshCoreProtocol.prefixLength) }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.selfInfo.rawValue,
              let advertType = reader.u8(1), let txPower = reader.i8(2), let maxTxPower = reader.u8(3),
              let key = reader.data(4, MeshCoreProtocol.keyLength),
              let latitude = reader.i32(36), let longitude = reader.i32(40),
              let multiAcks = reader.u8(44), let policy = reader.u8(45),
              let telemetry = reader.u8(46), let manualAdd = reader.u8(47),
              let frequency = reader.u32(48), let bandwidth = reader.u32(52),
              let spreadingFactor = reader.u8(56), let codingRate = reader.u8(57),
              let name = reader.trailingText(58) else { return nil }
        self.advertType = advertType
        self.txPower = Int(txPower)
        self.maxTxPower = Int(maxTxPower)
        self.publicKey = key
        self.latitudeE6 = latitude
        self.longitudeE6 = longitude
        self.multiAcks = multiAcks
        self.advertLocationPolicy = policy
        self.telemetryBits = telemetry
        self.manualAddContacts = manualAdd != 0
        self.frequencyKHz = frequency
        self.bandwidthHz = bandwidth
        self.spreadingFactor = spreadingFactor
        self.codingRate = codingRate
        self.name = name
    }
}

public struct MeshCoreDeviceInfo: Sendable, Hashable {
    public var firmwareCode: UInt8
    /// Nil when the firmware is too old to say.
    public var maxContacts: Int?
    public var maxChannels: Int?
    public var blePIN: UInt32?
    public var buildDate: String
    public var model: String
    public var version: String
    public var isRepeatOn: Bool?
    public var pathHashMode: UInt8?

    /// Older firmware sends fewer bytes, so everything after the firmware
    /// code is optional.
    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.deviceInfo.rawValue, let code = reader.u8(1) else { return nil }
        firmwareCode = code
        maxContacts = reader.u8(2).map { Int($0) * 2 }
        maxChannels = reader.u8(3).map { Int($0) }
        blePIN = reader.u32(4)
        buildDate = reader.text(8, 12) ?? ""
        model = reader.text(20, 40) ?? ""
        version = reader.text(60, 20) ?? ""
        isRepeatOn = reader.u8(80).map { $0 != 0 }
        pathHashMode = reader.u8(81)
    }
}

/// One entry of the radio's contact table (codes 3 and 0x8A).
public struct MeshCoreContact: Sendable, Hashable, Identifiable {
    public static let favouriteFlag: UInt8 = 0x01
    public static let pathFieldLength = 64
    public static let nameFieldLength = 32

    public var publicKey: Data
    /// The raw type byte; `type` reads it as a known kind.
    public var typeCode: UInt8
    public var flags: UInt8
    public var pathByte: UInt8
    /// The 64-byte path field as the radio sent it.
    public var pathBytes: Data
    public var name: String
    /// Seconds since 1970.
    public var lastAdvert: UInt32
    public var latitudeE6: Int32
    public var longitudeE6: Int32
    public var lastModified: UInt32

    public var id: Data { publicKey }
    public var type: MeshCoreContactType? { MeshCoreContactType(rawValue: typeCode) }
    public var prefix: Data { publicKey.prefix(MeshCoreProtocol.prefixLength) }
    public var isFavourite: Bool { flags & Self.favouriteFlag != 0 }
    /// Nil when the route is unknown and messages to this contact flood.
    public var route: MeshCorePath? { MeshCorePath(byte: pathByte) }
    /// The bytes of the path that are in use.
    public var outPath: Data { pathBytes.prefix(min(route?.byteLength ?? 0, pathBytes.count)) }
    public var hasPosition: Bool { latitudeE6 != 0 || longitudeE6 != 0 }
    public var latitude: Double { Double(latitudeE6) / 1e6 }
    public var longitude: Double { Double(longitudeE6) / 1e6 }
    /// The node number MeshDash files this contact under: the first four
    /// bytes of its key, big-endian, so `!a1b2c3d4` matches the key prefix.
    public var nodeNum: UInt32 { MeshCoreProtocol.nodeNum(forKey: publicKey) }

    public init(publicKey: Data, typeCode: UInt8, flags: UInt8, pathByte: UInt8, pathBytes: Data,
                name: String, lastAdvert: UInt32, latitudeE6: Int32, longitudeE6: Int32, lastModified: UInt32) {
        self.publicKey = publicKey
        self.typeCode = typeCode
        self.flags = flags
        self.pathByte = pathByte
        self.pathBytes = pathBytes
        self.name = name
        self.lastAdvert = lastAdvert
        self.latitudeE6 = latitudeE6
        self.longitudeE6 = longitudeE6
        self.lastModified = lastModified
    }

    /// Parses a CONTACT reply or a NEW_ADVERT push. `lastmod`, the final
    /// field, may be missing.
    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard let code = reader.u8(0),
              code == MeshCoreReply.contact.rawValue || code == MeshCorePush.newAdvert.rawValue,
              let key = reader.data(1, MeshCoreProtocol.keyLength),
              let type = reader.u8(33), let flags = reader.u8(34), let pathByte = reader.u8(35),
              let path = reader.data(36, Self.pathFieldLength),
              let name = reader.text(100, Self.nameFieldLength),
              let lastAdvert = reader.u32(132),
              let latitude = reader.i32(136), let longitude = reader.i32(140) else { return nil }
        self.init(publicKey: key, typeCode: type, flags: flags, pathByte: pathByte, pathBytes: path,
                  name: name, lastAdvert: lastAdvert, latitudeE6: latitude, longitudeE6: longitude,
                  lastModified: reader.u32(144) ?? 0)
    }
}

extension MeshCoreProtocol {
    /// First four bytes of a key (or of a prefix), big-endian. Zero when
    /// there are fewer than four bytes.
    public static func nodeNum(forKey key: Data) -> UInt32 {
        let bytes = [UInt8](key.prefix(4))
        guard bytes.count == 4 else { return 0 }
        return UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
    }
}

/// A text message the radio received, from a contact or on a channel.
public struct MeshCoreIncomingMessage: Sendable, Hashable {
    public enum Origin: Sendable, Hashable {
        /// A direct message; the sender's 6-byte key prefix.
        case contact(prefix: Data)
        case channel(index: UInt8)
    }

    public var origin: Origin
    /// Nil on legacy frames, which do not carry it.
    public var snr: Float?
    public var pathByte: UInt8
    /// The raw text type; `textType` reads it as a known kind.
    public var typeCode: UInt8
    /// The sender's clock, seconds since 1970.
    public var timestamp: UInt32
    /// The four extra bytes a signed message carries before its text.
    public var signature: Data?
    /// On a channel this is `name: text`, as the sender's radio wrote it.
    public var text: String

    public var textType: MeshCoreTextType? { MeshCoreTextType(rawValue: typeCode) }
    /// Hops the message took, when the path byte says.
    public var hops: Int? { MeshCorePath(byte: pathByte)?.hops }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard let code = reader.u8(0), let reply = MeshCoreReply(rawValue: code) else { return nil }
        // Where the fields after the SNR start: V3 frames have three more bytes.
        let base: Int
        switch reply {
        case .contactMessage, .channelMessage: base = 1; snr = nil
        case .contactMessageV3, .channelMessageV3:
            guard let raw = reader.i8(1), reader.u8(3) != nil else { return nil }
            base = 4; snr = Float(raw) / 4
        default: return nil
        }

        var textOffset: Int
        switch reply {
        case .contactMessage, .contactMessageV3:
            guard let prefix = reader.data(base, MeshCoreProtocol.prefixLength),
                  let pathByte = reader.u8(base + 6), let type = reader.u8(base + 7),
                  let timestamp = reader.u32(base + 8) else { return nil }
            origin = .contact(prefix: prefix)
            self.pathByte = pathByte
            typeCode = type
            self.timestamp = timestamp
            textOffset = base + 12
        default:
            guard let channel = reader.u8(base), let pathByte = reader.u8(base + 1),
                  let type = reader.u8(base + 2), let timestamp = reader.u32(base + 3) else { return nil }
            origin = .channel(index: channel)
            self.pathByte = pathByte
            typeCode = type
            self.timestamp = timestamp
            textOffset = base + 7
        }

        if case .contact = origin, typeCode == MeshCoreTextType.signed.rawValue {
            guard let extra = reader.data(textOffset, 4) else { return nil }
            signature = extra
            textOffset += 4
        } else {
            signature = nil
        }
        guard let text = reader.trailingText(textOffset) else { return nil }
        self.text = text
    }
}

/// SENT: the radio accepted something for transmission.
public struct MeshCoreSent: Sendable, Hashable {
    public var isFlood: Bool
    /// The four bytes SEND_CONFIRMED will carry, exactly as sent.
    public var expectedAck: Data
    public var suggestedTimeoutMilliseconds: UInt32

    /// The same four bytes read as a number, for requests that use a tag.
    public var tag: UInt32 { MeshCoreReader(expectedAck).u32(0) ?? 0 }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.sent.rawValue, let flood = reader.u8(1),
              let ack = reader.data(2, 4), let timeout = reader.u32(6) else { return nil }
        isFlood = flood == 1
        expectedAck = ack
        suggestedTimeoutMilliseconds = timeout
    }
}

public struct MeshCoreBattery: Sendable, Hashable {
    public var millivolts: UInt16
    /// Storage figures are missing on older firmware.
    public var usedKB: UInt32?
    public var totalKB: UInt32?

    public var volts: Double { Double(millivolts) / 1000 }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.batteryAndStorage.rawValue,
              let millivolts = reader.u16(1) else { return nil }
        self.millivolts = millivolts
        usedKB = reader.u32(3)
        totalKB = reader.u32(7)
    }
}

public struct MeshCoreChannel: Sendable, Hashable {
    public static let nameFieldLength = 32

    public var index: UInt8
    public var name: String
    public var secret: Data

    /// A slot nobody has set: no name and an all-zero secret.
    public var isEmpty: Bool { name.isEmpty && secret.allSatisfy { $0 == 0 } }

    public init(index: UInt8, name: String, secret: Data) {
        self.index = index
        self.name = name
        self.secret = secret
    }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.channelInfo.rawValue, let index = reader.u8(1),
              let name = reader.text(2, Self.nameFieldLength),
              let secret = reader.data(34, MeshCoreProtocol.secretLength) else { return nil }
        self.init(index: index, name: name, secret: secret)
    }
}

public struct MeshCoreTuning: Sendable, Hashable {
    /// Both values are carried multiplied by 1000.
    public var rxDelayThousandths: UInt32
    public var airtimeFactorThousandths: UInt32

    public var rxDelay: Double { Double(rxDelayThousandths) / 1000 }
    public var airtimeFactor: Double { Double(airtimeFactorThousandths) / 1000 }

    public init(rxDelayThousandths: UInt32, airtimeFactorThousandths: UInt32) {
        self.rxDelayThousandths = rxDelayThousandths
        self.airtimeFactorThousandths = airtimeFactorThousandths
    }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.tuningParams.rawValue,
              let delay = reader.u32(1), let factor = reader.u32(5) else { return nil }
        self.init(rxDelayThousandths: delay, airtimeFactorThousandths: factor)
    }
}

/// The radio's counters. Each part is filled by its own GET_STATS request.
public struct MeshCoreStats: Sendable, Hashable {
    public struct Core: Sendable, Hashable {
        public var batteryMillivolts: UInt16
        public var uptimeSeconds: UInt32
        public var errorFlags: UInt16
        public var queueLength: UInt8
    }

    public struct Radio: Sendable, Hashable {
        public var noiseFloor: Int16
        public var lastRSSI: Int8
        public var lastSNR: Float
        public var txAirSeconds: UInt32
        public var rxAirSeconds: UInt32
    }

    public struct Packets: Sendable, Hashable {
        public var received: UInt32
        public var sent: UInt32
        public var sentFlood: UInt32
        public var sentDirect: UInt32
        public var receivedFlood: UInt32
        public var receivedDirect: UInt32
        /// Missing on older firmware.
        public var receiveErrors: UInt32?
    }

    public var core: Core?
    public var radio: Radio?
    public var packets: Packets?

    public init(core: Core? = nil, radio: Radio? = nil, packets: Packets? = nil) {
        self.core = core
        self.radio = radio
        self.packets = packets
    }

    /// Parses one STATS reply; only the part it carries is set.
    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.stats.rawValue, let raw = reader.u8(1),
              let type = MeshCoreStatsType(rawValue: raw) else { return nil }
        switch type {
        case .core:
            guard let battery = reader.u16(2), let uptime = reader.u32(4),
                  let errors = reader.u16(8), let queue = reader.u8(10) else { return nil }
            core = Core(batteryMillivolts: battery, uptimeSeconds: uptime, errorFlags: errors, queueLength: queue)
        case .radio:
            guard let noise = reader.i16(2), let rssi = reader.i8(4), let snr = reader.i8(5),
                  let tx = reader.u32(6), let rx = reader.u32(10) else { return nil }
            radio = Radio(noiseFloor: noise, lastRSSI: rssi, lastSNR: Float(snr) / 4,
                          txAirSeconds: tx, rxAirSeconds: rx)
        case .packets:
            guard let received = reader.u32(2), let sent = reader.u32(6), let sentFlood = reader.u32(10),
                  let sentDirect = reader.u32(14), let receivedFlood = reader.u32(18),
                  let receivedDirect = reader.u32(22) else { return nil }
            packets = Packets(received: received, sent: sent, sentFlood: sentFlood, sentDirect: sentDirect,
                              receivedFlood: receivedFlood, receivedDirect: receivedDirect,
                              receiveErrors: reader.u32(26))
        }
    }
}

public struct MeshCoreAutoAddConfig: Sendable, Hashable {
    public static let overwriteOldest: UInt8 = 0x01
    public static let chat: UInt8 = 0x02
    public static let repeater: UInt8 = 0x04
    public static let roomServer: UInt8 = 0x08
    public static let sensor: UInt8 = 0x10

    public var bitmask: UInt8
    /// Nil when the radio did not say.
    public var maxHops: UInt8?

    public init(bitmask: UInt8, maxHops: UInt8? = nil) {
        self.bitmask = bitmask
        self.maxHops = maxHops
    }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCoreReply.autoAddConfig.rawValue, let bitmask = reader.u8(1) else { return nil }
        self.init(bitmask: bitmask, maxHops: reader.u8(2))
    }
}

// MARK: - Pushes

/// SEND_CONFIRMED: the recipient acknowledged a direct message.
public struct MeshCoreSendConfirmed: Sendable, Hashable {
    /// Matches `MeshCoreSent.expectedAck`.
    public var ack: Data
    public var roundTripMilliseconds: UInt32

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCorePush.sendConfirmed.rawValue,
              let ack = reader.data(1, 4), let roundTrip = reader.u32(5) else { return nil }
        self.ack = ack
        roundTripMilliseconds = roundTrip
    }
}

/// The answer to a login: LOGIN_SUCCESS or LOGIN_FAIL.
public struct MeshCoreLoginResult: Sendable, Hashable {
    public var succeeded: Bool
    public var prefix: Data
    public var permissions: UInt8
    public var tag: UInt32?
    public var acl: UInt8?
    public var firmwareLevel: UInt8?

    public var isAdmin: Bool { succeeded && permissions & 0x01 != 0 }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard let code = reader.u8(0), let first = reader.u8(1),
              let prefix = reader.data(2, MeshCoreProtocol.prefixLength) else { return nil }
        switch code {
        case MeshCorePush.loginSuccess.rawValue:
            succeeded = true
            permissions = first
            tag = reader.u32(8)
            acl = reader.u8(12)
            firmwareLevel = reader.u8(13)
        case MeshCorePush.loginFail.rawValue:
            succeeded = false
            permissions = 0
            tag = nil; acl = nil; firmwareLevel = nil
        default:
            return nil
        }
        self.prefix = prefix
    }
}

/// STATUS_RESPONSE: a repeater's or room server's counters.
public struct MeshCoreStatus: Sendable, Hashable {
    public var prefix: Data
    public var batteryMillivolts: UInt16
    public var txQueueLength: UInt16
    public var noiseFloor: Int16
    public var lastRSSI: Int16
    public var received: UInt32
    public var sent: UInt32
    public var airtimeSeconds: UInt32
    public var uptimeSeconds: UInt32
    public var sentFlood: UInt32
    public var sentDirect: UInt32
    public var receivedFlood: UInt32
    public var receivedDirect: UInt32
    public var fullEvents: UInt16
    public var lastSNR: Float
    public var directDuplicates: UInt16
    public var floodDuplicates: UInt16
    public var rxAirtimeSeconds: UInt32
    /// Missing on older firmware.
    public var receiveErrors: UInt32?

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCorePush.statusResponse.rawValue,
              let prefix = reader.data(2, MeshCoreProtocol.prefixLength),
              let battery = reader.u16(8), let queue = reader.u16(10),
              let noise = reader.i16(12), let rssi = reader.i16(14),
              let received = reader.u32(16), let sent = reader.u32(20),
              let airtime = reader.u32(24), let uptime = reader.u32(28),
              let sentFlood = reader.u32(32), let sentDirect = reader.u32(36),
              let receivedFlood = reader.u32(40), let receivedDirect = reader.u32(44),
              let fullEvents = reader.u16(48), let snr = reader.i16(50),
              let directDuplicates = reader.u16(52), let floodDuplicates = reader.u16(54),
              let rxAirtime = reader.u32(56) else { return nil }
        self.prefix = prefix
        batteryMillivolts = battery
        txQueueLength = queue
        noiseFloor = noise
        lastRSSI = rssi
        self.received = received
        self.sent = sent
        airtimeSeconds = airtime
        uptimeSeconds = uptime
        self.sentFlood = sentFlood
        self.sentDirect = sentDirect
        self.receivedFlood = receivedFlood
        self.receivedDirect = receivedDirect
        self.fullEvents = fullEvents
        lastSNR = Float(snr) / 4
        self.directDuplicates = directDuplicates
        self.floodDuplicates = floodDuplicates
        rxAirtimeSeconds = rxAirtime
        receiveErrors = reader.u32(60)
    }
}

/// RAW_DATA and LOG_RX_DATA: a packet as the radio heard it.
public struct MeshCoreReceivedPacket: Sendable, Hashable {
    public var snr: Float
    public var rssi: Int
    public var payload: Data

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard let code = reader.u8(0), let snr = reader.i8(1), let rssi = reader.i8(2) else { return nil }
        // RAW_DATA has one reserved byte before the payload.
        let payloadOffset: Int
        switch code {
        case MeshCorePush.rawData.rawValue: payloadOffset = 4
        case MeshCorePush.logRxData.rawValue: payloadOffset = 3
        default: return nil
        }
        guard let payload = reader.rest(payloadOffset) else { return nil }
        self.snr = Float(snr) / 4
        self.rssi = Int(rssi)
        self.payload = payload
    }
}

/// TRACE_DATA: what a trace along a path measured.
public struct MeshCoreTrace: Sendable, Hashable {
    public var flags: UInt8
    public var tag: UInt32
    public var auth: UInt32
    /// One hash per hop, in path order.
    public var hashes: [Data]
    /// How well each hop heard the trace, in dB.
    public var hopSNRs: [Float]
    /// How well this radio heard it come back. Nil if the frame stops short.
    public var finalSNR: Float?

    /// Bytes per hash: 2 to the power of the low two flag bits.
    public var hashSize: Int { 1 << Int(flags & 0x03) }

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCorePush.traceData.rawValue,
              let pathLength = reader.u8(2), let flags = reader.u8(3),
              let tag = reader.u32(4), let auth = reader.u32(8),
              let path = reader.data(12, Int(pathLength)) else { return nil }
        self.flags = flags
        self.tag = tag
        self.auth = auth
        let size = 1 << Int(flags & 0x03)
        let hops = Int(pathLength) / size
        let raw = [UInt8](path)
        hashes = (0..<hops).map { Data(raw[($0 * size)..<(($0 + 1) * size)]) }
        let snrOffset = 12 + Int(pathLength)
        var snrs: [Float] = []
        for hop in 0..<hops {
            guard let value = reader.i8(snrOffset + hop) else { return nil }
            snrs.append(Float(value) / 4)
        }
        hopSNRs = snrs
        finalSNR = reader.i8(snrOffset + hops).map { Float($0) / 4 }
    }
}

/// TELEMETRY_RESPONSE: sensor readings from a node.
public struct MeshCoreTelemetryResponse: Sendable, Hashable {
    public var prefix: Data
    public var readings: [MeshCoreLPPReading]

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCorePush.telemetryResponse.rawValue,
              let prefix = reader.data(2, MeshCoreProtocol.prefixLength),
              let payload = reader.rest(8) else { return nil }
        self.prefix = prefix
        readings = MeshCoreLPP.readings(from: payload)
    }
}

/// PATH_DISCOVERY_RESPONSE: the routes to and from a node.
public struct MeshCorePathDiscovery: Sendable, Hashable {
    public var prefix: Data
    public var outPath: [Data]
    public var inPath: [Data]

    public init?(frame: Data) {
        let reader = MeshCoreReader(frame)
        guard reader.u8(0) == MeshCorePush.pathDiscoveryResponse.rawValue,
              let prefix = reader.data(2, MeshCoreProtocol.prefixLength) else { return nil }
        self.prefix = prefix

        /// Reads a path byte and the hops after it; returns where the next field starts.
        func path(at offset: Int) -> (hashes: [Data], next: Int)? {
            guard let byte = reader.u8(offset) else { return nil }
            guard let path = MeshCorePath(byte: byte) else { return ([], offset + 1) }
            guard let bytes = reader.data(offset + 1, path.byteLength) else { return nil }
            return (path.hashes(in: bytes), offset + 1 + path.byteLength)
        }
        guard let out = path(at: 8), let back = path(at: out.next) else { return nil }
        outPath = out.hashes
        inPath = back.hashes
    }
}

// MARK: - Cayenne LPP

/// One sensor reading. The types and scales are the Cayenne LPP convention.
public struct MeshCoreLPPReading: Sendable, Hashable {
    public enum Value: Sendable, Hashable {
        case temperature(celsius: Double)
        case humidity(percent: Double)
        case barometer(hectopascals: Double)
        case voltage(volts: Double)
        case current(amperes: Double)
        case gps(latitude: Double, longitude: Double, altitudeMeters: Double)
    }

    public var channel: UInt8
    public var value: Value
}

public enum MeshCoreLPP {
    static let temperature: UInt8 = 0x67
    static let humidity: UInt8 = 0x68
    static let barometer: UInt8 = 0x73
    static let voltage: UInt8 = 0x74
    static let current: UInt8 = 0x75
    static let gps: UInt8 = 0x88

    /// Reads `channel, type, value` records, with big-endian values. Stops at
    /// the first unknown type or a record that is cut short.
    public static func readings(from payload: Data) -> [MeshCoreLPPReading] {
        let bytes = [UInt8](payload)
        var result: [MeshCoreLPPReading] = []
        var index = 0

        func unsigned(_ offset: Int, _ length: Int) -> UInt32 {
            bytes[offset..<(offset + length)].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func signed16(_ offset: Int) -> Double { Double(Int16(bitPattern: UInt16(unsigned(offset, 2)))) }
        func signed24(_ offset: Int) -> Double {
            let raw = Int32(unsigned(offset, 3))
            return Double(raw >= 0x80_0000 ? raw - 0x100_0000 : raw)
        }

        while index + 2 <= bytes.count {
            let channel = bytes[index], type = bytes[index + 1]
            let start = index + 2
            let value: MeshCoreLPPReading.Value
            let length: Int
            switch type {
            case temperature: length = 2
            case humidity: length = 1
            case barometer, voltage, current: length = 2
            case gps: length = 9
            default: return result
            }
            guard start + length <= bytes.count else { return result }
            switch type {
            case temperature: value = .temperature(celsius: signed16(start) / 10)
            case humidity: value = .humidity(percent: Double(bytes[start]) / 2)
            case barometer: value = .barometer(hectopascals: Double(unsigned(start, 2)) / 10)
            case voltage: value = .voltage(volts: Double(unsigned(start, 2)) / 100)
            case current: value = .current(amperes: Double(unsigned(start, 2)) / 1000)
            default:
                value = .gps(latitude: signed24(start) / 1e4, longitude: signed24(start + 3) / 1e4,
                             altitudeMeters: signed24(start + 6) / 100)
            }
            result.append(MeshCoreLPPReading(channel: channel, value: value))
            index = start + length
        }
        return result
    }
}

// MARK: - Channel secrets

public enum MeshCoreChannelSecret {
    /// The key of channel 0, "Public".
    public static let publicKeyBase64 = "izOH6cXN6mrJ5e26oRXNcg=="
    public static let publicKey = Data(base64Encoded: publicKeyBase64) ?? Data(count: MeshCoreProtocol.secretLength)

    /// The secret of a hashtag channel: the first 16 bytes of SHA-256 of the
    /// name, `#` included. Nil for a name that does not start with `#`.
    public static func derive(fromName name: String) -> Data? {
        guard name.hasPrefix("#") else { return nil }
        return Data(SHA256.hash(data: Data(name.utf8)).prefix(MeshCoreProtocol.secretLength))
    }
}

// MARK: - Commands

/// Builds every command frame, code byte first, without link framing.
public enum MeshCoreCommands {
    private static func frame(_ command: MeshCoreCommand, _ build: (inout Data) -> Void = { _ in }) -> Data {
        var data = Data([command.rawValue])
        build(&data)
        return data
    }

    /// A 32-byte key field. A key of the wrong length is padded or cut so the
    /// layout after it never shifts; the radio then answers "not found".
    private static func keyField(_ key: Data) -> Data {
        var field = Data(key.prefix(MeshCoreProtocol.keyLength))
        field.append(Data(count: MeshCoreProtocol.keyLength - field.count))
        return field
    }

    private static func prefixField(_ prefix: Data) -> Data {
        var field = Data(prefix.prefix(MeshCoreProtocol.prefixLength))
        field.append(Data(count: MeshCoreProtocol.prefixLength - field.count))
        return field
    }

    public static func appStart(appName: String = MeshCoreProtocol.appName) -> Data {
        frame(.appStart) {
            // Seven reserved bytes: the client sends 03 and six spaces.
            $0.append(0x03)
            $0.append(Data(repeating: 0x20, count: 6))
            $0.append(Data(appName.utf8))
        }
    }

    public static func sendText(type: MeshCoreTextType = .plain, attempt: UInt8, timestamp: UInt32,
                                recipientPrefix: Data, text: String) -> Data {
        frame(.sendTextMessage) {
            $0.append(type.rawValue)
            $0.append(min(attempt, 3))
            $0.appendLE(timestamp)
            $0.append(prefixField(recipientPrefix))
            $0.append(Data(text.utf8))
        }
    }

    public static func sendChannelText(channel: UInt8, timestamp: UInt32, text: String) -> Data {
        frame(.sendChannelTextMessage) {
            $0.append(MeshCoreTextType.plain.rawValue)
            $0.append(channel)
            $0.appendLE(timestamp)
            $0.append(Data(text.utf8))
        }
    }

    /// With `since`, only contacts changed after that time are sent.
    public static func getContacts(since: UInt32? = nil) -> Data {
        frame(.getContacts) { if let since { $0.appendLE(since) } }
    }

    public static func getDeviceTime() -> Data { frame(.getDeviceTime) }

    public static func setDeviceTime(_ epoch: UInt32) -> Data {
        frame(.setDeviceTime) { $0.appendLE(epoch) }
    }

    public static func sendSelfAdvert(flood: Bool) -> Data {
        frame(.sendSelfAdvert) { $0.append(flood ? 1 : 0) }
    }

    public static func setAdvertName(_ name: String) -> Data {
        frame(.setAdvertName) {
            $0.append(Data(MeshCoreProtocol.truncate(name, toBytes: MeshCoreProtocol.maxNameBytes).utf8))
        }
    }

    /// Always the full layout up to the longitude; `lastmod` is left to the radio.
    public static func addUpdateContact(_ contact: MeshCoreContact) -> Data {
        frame(.addUpdateContact) {
            $0.append(keyField(contact.publicKey))
            $0.append(contact.typeCode)
            $0.append(contact.flags)
            $0.append(contact.pathByte)
            var path = Data(contact.pathBytes.prefix(MeshCoreContact.pathFieldLength))
            path.append(Data(count: MeshCoreContact.pathFieldLength - path.count))
            $0.append(path)
            $0.appendPadded(contact.name, length: MeshCoreContact.nameFieldLength)
            $0.appendLE(contact.lastAdvert)
            $0.appendLE(contact.latitudeE6)
            $0.appendLE(contact.longitudeE6)
        }
    }

    public static func syncNextMessage() -> Data { frame(.syncNextMessage) }

    public static func setRadioParams(frequencyKHz: UInt32, bandwidthHz: UInt32,
                                      spreadingFactor: UInt8, codingRate: UInt8) -> Data {
        frame(.setRadioParams) {
            $0.appendLE(frequencyKHz)
            $0.appendLE(bandwidthHz)
            $0.append(spreadingFactor)
            $0.append(codingRate)
        }
    }

    public static func setRadioTxPower(_ dBm: Int8) -> Data {
        frame(.setRadioTxPower) { $0.append(UInt8(bitPattern: dBm)) }
    }

    public static func resetPath(key: Data) -> Data { frame(.resetPath) { $0.append(keyField(key)) } }

    /// The altitude field is ignored by the radio and sent as zero.
    public static func setAdvertLatLon(latitudeE6: Int32, longitudeE6: Int32) -> Data {
        frame(.setAdvertLatLon) {
            $0.appendLE(latitudeE6)
            $0.appendLE(longitudeE6)
            $0.appendLE(Int32(0))
        }
    }

    public static func removeContact(key: Data) -> Data { frame(.removeContact) { $0.append(keyField(key)) } }

    public static func shareContact(key: Data) -> Data { frame(.shareContact) { $0.append(keyField(key)) } }

    /// With no key, exports this radio's own contact.
    public static func exportContact(key: Data? = nil) -> Data {
        frame(.exportContact) { if let key { $0.append(keyField(key)) } }
    }

    public static func importContact(blob: Data) -> Data { frame(.importContact) { $0.append(blob) } }

    public static func reboot() -> Data { frame(.reboot) { $0.append(Data("reboot".utf8)) } }

    public static func getBatteryAndStorage() -> Data { frame(.getBatteryAndStorage) }

    public static func setTuningParams(_ tuning: MeshCoreTuning) -> Data {
        frame(.setTuningParams) {
            $0.appendLE(tuning.rxDelayThousandths)
            $0.appendLE(tuning.airtimeFactorThousandths)
            $0.append(Data(count: 2))
        }
    }

    public static func deviceQuery(targetVersion: UInt8 = MeshCoreProtocol.targetVersion) -> Data {
        frame(.deviceQuery) { $0.append(targetVersion) }
    }

    public static func sendLogin(key: Data, password: String) -> Data {
        frame(.sendLogin) {
            $0.append(keyField(key))
            $0.append(Data(MeshCoreProtocol.truncate(password, toBytes: MeshCoreProtocol.maxPasswordBytes).utf8))
        }
    }

    public static func sendStatusRequest(key: Data) -> Data {
        frame(.sendStatusRequest) { $0.append(keyField(key)) }
    }

    public static func logout(key: Data) -> Data { frame(.logout) { $0.append(keyField(key)) } }

    public static func getContactByKey(_ key: Data) -> Data {
        frame(.getContactByKey) { $0.append(keyField(key)) }
    }

    public static func getChannel(index: UInt8) -> Data { frame(.getChannel) { $0.append(index) } }

    /// Exactly 50 bytes: code, index, 32-byte name, 16-byte secret.
    public static func setChannel(_ channel: MeshCoreChannel) -> Data {
        frame(.setChannel) {
            $0.append(channel.index)
            $0.appendPadded(channel.name, length: MeshCoreChannel.nameFieldLength)
            var secret = Data(channel.secret.prefix(MeshCoreProtocol.secretLength))
            secret.append(Data(count: MeshCoreProtocol.secretLength - secret.count))
            $0.append(secret)
        }
    }

    /// `flags` bits 0-1 are the hash size exponent: 0 for 1-byte hashes.
    public static func sendTracePath(tag: UInt32, auth: UInt32, flags: UInt8, path: Data) -> Data {
        frame(.sendTracePath) {
            $0.appendLE(tag)
            $0.appendLE(auth)
            $0.append(flags)
            $0.append(path)
            // The radio wants more than ten bytes, so an empty path gets one zero.
            if $0.count <= 10 { $0.append(0) }
        }
    }

    /// Zero, or six digits.
    public static func setDevicePIN(_ pin: UInt32) -> Data { frame(.setDevicePIN) { $0.appendLE(pin) } }

    public static func setOtherParams(manualAddContacts: Bool, telemetryBits: UInt8,
                                      advertLocationPolicy: UInt8, multiAcks: UInt8) -> Data {
        frame(.setOtherParams) {
            $0.append(manualAddContacts ? 1 : 0)
            $0.append(telemetryBits)
            $0.append(advertLocationPolicy)
            $0.append(multiAcks)
        }
    }

    /// With no key, asks the radio for its own telemetry.
    public static func sendTelemetryRequest(key: Data? = nil) -> Data {
        frame(.sendTelemetryRequest) {
            $0.append(Data(count: 3))
            if let key { $0.append(keyField(key)) }
        }
    }

    public static func getTuningParams() -> Data { frame(.getTuningParams) }

    public static func factoryReset() -> Data { frame(.factoryReset) { $0.append(Data("reset".utf8)) } }

    public static func sendPathDiscoveryRequest(key: Data) -> Data {
        frame(.sendPathDiscoveryRequest) {
            $0.append(0)
            $0.append(keyField(key))
        }
    }

    public static func getStats(_ type: MeshCoreStatsType) -> Data {
        frame(.getStats) { $0.append(type.rawValue) }
    }

    public static func setAutoAddConfig(_ config: MeshCoreAutoAddConfig) -> Data {
        frame(.setAutoAddConfig) {
            $0.append(config.bitmask)
            if let hops = config.maxHops { $0.append(hops) }
        }
    }

    public static func getAutoAddConfig() -> Data { frame(.getAutoAddConfig) }
}

// MARK: - Serial and TCP framing

/// The framing used on USB serial and TCP: a marker byte, a 16-bit length,
/// then the frame. Bluetooth carries frames whole and does not use this.
public enum MeshCoreFraming {
    /// Marker on frames from the app to the radio: `<`.
    public static let toRadioMarker: UInt8 = 0x3C
    /// Marker on frames from the radio to the app: `>`.
    public static let fromRadioMarker: UInt8 = 0x3E
    public static let headerLength = 3

    public static func encode(_ frame: Data) -> Data {
        var out = Data(capacity: frame.count + headerLength)
        out.append(toRadioMarker)
        out.appendLE(UInt16(clamping: frame.count))
        out.append(frame)
        return out
    }
}

/// Incremental de-framer for bytes from the radio. Feed it chunks of any
/// size; it hands back whole frames.
public struct MeshCoreFrameDecoder: Sendable {
    private var buffer: [UInt8] = []

    public init() {}

    public mutating func reset() { buffer.removeAll() }

    public mutating func consume(_ incoming: Data) -> [Data] {
        buffer.append(contentsOf: incoming)
        var frames: [Data] = []
        var position = 0

        while true {
            // Skip anything that is not the start of a frame.
            guard let marker = buffer[position...].firstIndex(of: MeshCoreFraming.fromRadioMarker) else {
                position = buffer.count
                break
            }
            position = marker
            guard buffer.count - position >= MeshCoreFraming.headerLength else { break }

            let length = Int(buffer[position + 1]) | Int(buffer[position + 2]) << 8
            if length == 0 {
                // A zero length is no frame; move past its header.
                position += MeshCoreFraming.headerLength
                continue
            }
            if length > MeshCoreProtocol.maxReceiveFrame {
                // Not a real header. Drop the marker and look for the next one.
                position += 1
                continue
            }
            let start = position + MeshCoreFraming.headerLength
            guard buffer.count - start >= length else { break }
            frames.append(Data(buffer[start..<(start + length)]))
            position = start + length
        }

        buffer.removeFirst(position)
        return frames
    }
}
