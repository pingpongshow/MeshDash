import Foundation
import MeshtasticProtobufs
import Testing
@testable import MeshtasticCore

struct ChannelSharingTests {

    private func sampleSet(name: String = "Ops") -> ChannelSet {
        var primary = ChannelSettings()
        primary.psk = Data([1])
        var secondary = ChannelSettings()
        secondary.name = name
        // All-ones bytes encode to `/`, which base64url writes as `_`.
        secondary.psk = Data(repeating: 0xFF, count: 32)

        var lora = Config.LoRaConfig()
        lora.usePreset = true
        lora.modemPreset = .mediumFast
        lora.region = .eu868
        lora.hopLimit = 5

        var set = ChannelSet()
        set.settings = [primary, secondary]
        set.loraConfig = lora
        return set
    }

    @Test func replaceLinkRoundTrips() throws {
        let set = sampleSet()
        let url = try ChannelSharing.url(for: set)
        #expect(url.absoluteString.hasPrefix("https://meshtastic.org/e/#"))
        #expect(!url.absoluteString.contains("add=true"))

        let result = try ChannelSharing.parse(url.absoluteString)
        #expect(result.channelSet == set)
        #expect(!result.addOnly)
    }

    /// The official apps put the query before the fragment; anything after `#`
    /// is fragment, so a link written the other way round loses its meaning in
    /// every other client.
    @Test func addLinkIsWrittenInTheOfficialForm() throws {
        let set = sampleSet()
        let url = try ChannelSharing.url(for: set, addOnly: true)
        #expect(url.absoluteString.hasPrefix("https://meshtastic.org/e/?add=true#"))
        #expect(url.query == "add=true")
        #expect(url.fragment?.contains("?") == false)

        let result = try ChannelSharing.parse(url.absoluteString)
        #expect(result.channelSet == set)
        #expect(result.addOnly)
    }

    @Test func bothAddPlacementsParse() throws {
        let set = sampleSet()
        let data = ChannelSharing.base64URLEncode(try set.serializedData())

        let official = try ChannelSharing.parse("https://meshtastic.org/e/?add=true#\(data)")
        #expect(official.addOnly)
        #expect(official.channelSet == set)

        // What earlier builds of this app wrote.
        let legacy = try ChannelSharing.parse("https://meshtastic.org/e/#\(data)?add=true")
        #expect(legacy.addOnly)
        #expect(legacy.channelSet == set)

        #expect(try ChannelSharing.parse("meshtastic://e/?add=true#\(data)").addOnly)
        #expect(try !ChannelSharing.parse("https://meshtastic.org/e/?add=false#\(data)").addOnly)
        #expect(try !ChannelSharing.parse("https://meshtastic.org/e/?address=true#\(data)").addOnly)
        #expect(try !ChannelSharing.parse(data).addOnly)
    }

    /// The stock "LongFast, default key" link the official apps generate.
    @Test func realLinkParses() throws {
        let replace = try ChannelSharing.parse("https://meshtastic.org/e/#CgMSAQESBggBQANIAQ")
        #expect(replace.channelSet.settings.count == 1)
        #expect(replace.channelSet.settings.first?.psk == Data([1]))
        #expect(replace.channelSet.loraConfig.usePreset)
        #expect(replace.channelSet.loraConfig.hopLimit == 3)
        #expect(replace.channelSet.loraConfig.txEnabled)
        #expect(!replace.addOnly)

        let add = try ChannelSharing.parse("https://meshtastic.org/e/?add=true#CgMSAQESBggBQANIAQ")
        #expect(add.addOnly)
        #expect(add.channelSet == replace.channelSet)
    }

    @Test func paddingAndWhitespaceAreTolerated() throws {
        // A name length whose encoding needs padding, so stripping it is exercised.
        let set = try #require(try ["Ops", "Ops1", "Ops12"].map { sampleSet(name: $0) }
            .first { try $0.serializedData().count % 3 != 0 })
        let bytes = try set.serializedData()
        let unpadded = ChannelSharing.base64URLEncode(bytes)
        #expect(!unpadded.contains("="))
        #expect(unpadded.contains("_"))
        #expect(!unpadded.contains("/") && !unpadded.contains("+"))

        let urlSafePadded = bytes.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        #expect(urlSafePadded.hasSuffix("="), "the fixture should exercise padding")

        #expect(try ChannelSharing.parse("https://meshtastic.org/e/#\(urlSafePadded)").channelSet == set)
        #expect(try ChannelSharing.parse("  https://meshtastic.org/e/#\(unpadded) \n").channelSet == set)
        #expect(try ChannelSharing.parse("https://meshtastic.org/e/#\(unpadded)\n?add=true").addOnly)
        // Wrapped across lines, as a mail client would.
        let half = unpadded.index(unpadded.startIndex, offsetBy: unpadded.count / 2)
        let wrapped = "https://meshtastic.org/e/#\(unpadded[..<half])\n\(unpadded[half...])"
        #expect(try ChannelSharing.parse(wrapped).channelSet == set)
    }

    @Test func rubbishIsRejected() {
        #expect(throws: ChannelSharingError.self) { try ChannelSharing.parse("") }
        #expect(throws: ChannelSharingError.self) { try ChannelSharing.parse("https://meshtastic.org/e/#") }
        #expect(throws: ChannelSharingError.self) { try ChannelSharing.parse("https://meshtastic.org/e/?add=true") }
        #expect(throws: ChannelSharingError.self) { try ChannelSharing.parse("https://meshtastic.org/e/#!!!not base64!!!") }
    }
}
