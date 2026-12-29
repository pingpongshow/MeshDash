import AppKit
import Foundation
import MeshtasticCore

// How MeshCore things are worded and drawn, shared by the MeshCore page and
// the ordinary screens when they show a MeshCore radio.

extension DeviceAddress {
    /// "MeshCore" or "Meshtastic" for a radio; nil for a Meshpoint gateway,
    /// which is neither.
    var radioTypeName: String? {
        if isMeshCore { return "MeshCore" }
        return kind == .meshpoint ? nil : "Meshtastic"
    }

    /// The kind of link, saying so when the radio on it speaks MeshCore:
    /// "Bluetooth", "MeshCore Bluetooth".
    var linkDisplayName: String {
        isMeshCore ? "MeshCore \(kind.displayName)" : kind.displayName
    }
}

extension MeshCoreContact {
    var typeName: String { type?.displayName ?? "Unknown type \(typeCode)" }

    var typeSymbol: String {
        switch type {
        case .chat: "person.fill"
        case .repeater: "antenna.radiowaves.left.and.right"
        case .roomServer: "server.rack"
        case .sensor: "sensor"
        case nil: "questionmark.circle"
        }
    }

    /// Repeaters and room servers are the nodes that take a login, a status
    /// request and commands.
    var isManaged: Bool { type == .repeater || type == .roomServer }

    /// How messages reach this contact: by a stored route, or by flooding
    /// until one is learned.
    var routeDescription: String {
        guard let route else { return "Flood (no route yet)" }
        if route.hops == 0 { return "Direct" }
        return "\(route.hops) hop\(route.hops == 1 ? "" : "s")"
    }

    /// When the contact last advertised, by the radio's clock.
    var lastAdvertDate: Date? {
        lastAdvert == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(lastAdvert))
    }
}

enum MeshCoreFormat {
    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Reads hexadecimal typed by a person: spaces and colons between bytes
    /// are allowed. Nil unless it is whole bytes of hex.
    static func data(fromHex text: String) -> Data? {
        let digits = text.filter { !$0.isWhitespace && $0 != ":" }
        guard !digits.isEmpty, digits.count.isMultiple(of: 2), digits.allSatisfy(\.isHexDigit) else { return nil }
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex {
            let next = digits.index(index, offsetBy: 2)
            guard let byte = UInt8(digits[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }

    /// A key shortened for display: its first and last four bytes.
    static func shortKey(_ key: Data) -> String {
        let text = hex(key)
        guard text.count > 20 else { return text }
        return "\(text.prefix(8))…\(text.suffix(8))"
    }

    /// "62.5 kHz" from a bandwidth in hertz.
    static func bandwidth(hz: UInt32) -> String {
        "\((Double(hz) / 1000).formatted(.number.precision(.fractionLength(0...2)).grouping(.never))) kHz"
    }

    /// "910.525 MHz" from a frequency in kilohertz.
    static func frequency(kHz: UInt32) -> String {
        "\((Double(kHz) / 1000).formatted(.number.precision(.fractionLength(0...3)).grouping(.never))) MHz"
    }

    static func voltage(millivolts: UInt16) -> String {
        "\((Double(millivolts) / 1000).formatted(.number.precision(.fractionLength(2)))) V"
    }

    /// One route from a path discovery: "direct", or "2 hops via a1, b2".
    static func path(_ hops: [Data]) -> String {
        if hops.isEmpty { return "direct" }
        return "\(hops.count) hop\(hops.count == 1 ? "" : "s") via \(hops.map(hex).joined(separator: ", "))"
    }

    /// A sensor reading as a label and a value.
    static func reading(_ reading: MeshCoreLPPReading, metric: Bool) -> (label: String, value: String) {
        func number(_ value: Double, _ digits: Int) -> String {
            value.formatted(.number.precision(.fractionLength(0...digits)))
        }
        switch reading.value {
        case .temperature(let celsius):
            return ("Temperature", Format.temperature(celsius: celsius, metric: metric))
        case .humidity(let percent):
            return ("Humidity", "\(number(percent, 1))%")
        case .barometer(let hectopascals):
            return ("Pressure", "\(number(hectopascals, 1)) hPa")
        case .voltage(let volts):
            return ("Voltage", "\(number(volts, 2)) V")
        case .current(let amperes):
            return ("Current", "\(number(amperes, 3)) A")
        case .gps(let latitude, let longitude, let altitudeMeters):
            let altitude = Format.altitude(meters: Int32(clamping: Int(altitudeMeters.rounded())), metric: metric)
            return ("Position", "\(Format.coordinate(latitude, longitude)), \(altitude)")
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Actions that start outside the MeshCore page

extension AppModel {
    /// Removes a contact from a MeshCore radio and from the node list. Used
    /// by the shared "remove node" confirmation, so that a refusal from the
    /// radio is shown and the node is not dropped from the list regardless.
    func removeMeshCoreContact(_ num: UInt32) async {
        guard let radio = session.meshCore else {
            session.post(title: "Could not remove the contact", detail: "Not connected to a MeshCore radio.", isError: true)
            return
        }
        let name = session.name(of: num)
        // A node known only from a channel message, or left over from an
        // earlier connection, is not a contact and has nothing on the radio
        // to remove.
        let isContact = radio.contact(for: num) != nil
        do {
            if isContact { try await radio.removeContact(num) }
        } catch {
            session.post(title: "Could not remove \(name)", detail: error.localizedDescription, isError: true)
            return
        }
        await session.removeNode(num)
        if isContact {
            session.post(title: "Contact removed", detail: "\(name) is no longer in the radio's contacts.", isError: false)
        }
    }

    func rebootMeshCoreRadio() async {
        guard let radio = session.meshCore else {
            session.post(title: "Could not reboot the radio", detail: "Not connected to a MeshCore radio.", isError: true)
            return
        }
        do {
            try await radio.reboot()
            session.post(title: "Rebooting", detail: "The radio is restarting. MeshDash reconnects when it is back.", isError: false)
        } catch {
            session.post(title: "Could not reboot the radio", detail: error.localizedDescription, isError: true)
        }
    }
}
