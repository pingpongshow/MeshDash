import MeshtasticCore
import MeshtasticProtobufs
import SwiftUI

/// What the channel list checks before it lets MeshCore channels be saved.
enum MeshCoreChannelRules {
    /// A channel name must be shorter than this many bytes.
    static let nameByteLimit = MeshCoreChannel.nameFieldLength

    /// Why a slot cannot be saved as it stands, or nil when it can.
    static func problem(in channel: Channel) -> String? {
        guard channel.role != .disabled else { return nil }
        let name = channel.settings.name
        if name.trimmingCharacters(in: .whitespaces).isEmpty {
            return "Give the channel a name, or turn the slot off."
        }
        if channel.settings.psk.count != MeshCoreProtocol.secretLength {
            return "Enter a 16-byte key, or start the name with # to have the key made from the name."
        }
        return nil
    }

    /// One line about a channel, for the list.
    static func summary(of channel: Channel) -> String {
        if channel.role == .disabled { return "Empty slot" }
        let key = channel.settings.psk
        if key == MeshCoreChannelSecret.publicKey { return "Public key, known to everyone" }
        if key.count == MeshCoreProtocol.secretLength, key == MeshCoreChannelSecret.derive(fromName: channel.settings.name) {
            return "Key made from the name"
        }
        return key.count == MeshCoreProtocol.secretLength ? "Private 16-byte key" : "No key yet"
    }
}

/// Editor for one channel slot of a MeshCore radio. A MeshCore channel is a
/// name and a 16-byte key and nothing else.
struct MeshCoreChannelEditor: View {
    @Environment(MeshSession.self) private var session
    @Binding var channel: Channel
    /// What is wrong with the key as typed, if anything. Owned by the list,
    /// which refuses to save while it is set.
    @Binding var keyError: String?
    let index: Int

    /// The key as typed. Empty while the key is the one made from the name.
    @State private var keyText = ""

    private var isInUse: Bool { channel.role != .disabled }
    private var isPublicSlot: Bool { index == 0 }
    private var key: Data { channel.settings.psk }
    private var hasKey: Bool { key.count == MeshCoreProtocol.secretLength }
    private var nameIsTooLong: Bool { channel.settings.name.utf8.count >= MeshCoreChannelRules.nameByteLimit }

    /// Slots the radio does not have cannot be saved to.
    private var radioSlotCount: Int? { session.meshCore?.deviceInfo?.maxChannels }
    private var isBeyondRadio: Bool { radioSlotCount.map { index >= $0 } ?? false }

    var body: some View {
        Form {
            Section {
                if isBeyondRadio, let radioSlotCount {
                    FieldNote("This radio has \(radioSlotCount) channel slot\(radioSlotCount == 1 ? "" : "s"), numbered from 0. Slot \(index) does not exist on it.",
                              isWarning: true)
                }
                Toggle("Use this slot", isOn: inUseBinding)
                    .disabled(isPublicSlot)
                TextField("Name", text: nameBinding, prompt: Text(isPublicSlot ? "Public" : "#example"))
                    .disabled(!isInUse)
                if nameIsTooLong {
                    FieldNote("This name is \(channel.settings.name.utf8.count) bytes. A channel name can be at most \(MeshCoreChannelRules.nameByteLimit - 1) bytes; accented letters and emoji take more than one each.",
                              isWarning: true)
                }
            } header: {
                Text("Channel \(index)")
            } footer: {
                Text(isPublicSlot
                    ? "Slot 0 is the Public channel, which every MeshCore radio has. Change it only if you mean to leave the public channel."
                    : "A MeshCore channel is a name and a key. Everyone with the same key reads the channel; the name is only a label, except for a name that starts with #.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(isBeyondRadio)

            Section("Key") {
                LabeledContent("Key") {
                    VStack(alignment: .trailing, spacing: 4) {
                        TextField("", text: $keyText, prompt: Text("32 hex digits or base64"))
                            .font(.system(.body, design: .monospaced))
                            .textFieldStyle(.roundedBorder)
                            .onChange(of: keyText) { _, _ in applyKey() }
                        if let keyError {
                            Text(keyError).font(.caption).foregroundStyle(.red)
                        }
                    }
                }
                HStack {
                    Button("Random Key") { setKey(Channel.randomKey(bytes: MeshCoreProtocol.secretLength)) }
                    Button("Public Key") { setKey(MeshCoreChannelSecret.publicKey) }
                    Button("Key from Name") { keyText = "" ; applyKey() }
                        .disabled(!channel.settings.name.hasPrefix("#"))
                }
                .controlSize(.small)
                FieldNote("The key is 16 bytes, typed as 32 hexadecimal digits or as base64. Leave it empty for a name that starts with #, such as #hiking: the key is then made from the name, so everyone who types the same name is on the same channel.")
            }
            .disabled(!isInUse || isBeyondRadio)

            if isInUse, hasKey {
                Section {
                    keyRow("Hexadecimal", MeshCoreFormat.hex(key))
                    keyRow("Base64", key.base64EncodedString())
                } header: {
                    Text("Share this channel")
                } footer: {
                    Text(keyAdvice).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(channel.settings.name.isEmpty ? "Channel \(index)" : channel.settings.name)
        .onAppear {
            // A key that is the one the name makes is shown as an empty field.
            // Nothing is checked until something is typed, so a slot that is
            // only being looked at never shows as edited.
            keyText = keyIsFromName || !hasKey ? "" : MeshCoreFormat.hex(key)
        }
    }

    private func keyRow(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                Text(value)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("Copy") { MeshCoreFormat.copy(value) }
                    .controlSize(.small)
            }
        }
    }

    private var keyIsFromName: Bool {
        hasKey && key == MeshCoreChannelSecret.derive(fromName: channel.settings.name)
    }

    private var keyAdvice: String {
        if key == MeshCoreChannelSecret.publicKey {
            return "This is the public key that every MeshCore radio knows. Anyone can read this channel."
        }
        if keyIsFromName {
            return "The key is made from the name, so anyone who knows the name can join. To invite someone, give them the name."
        }
        return "To invite someone, give them the name and this key. Anyone who has the key can read the channel."
    }

    private func setKey(_ data: Data) {
        keyText = MeshCoreFormat.hex(data)
        applyKey()
    }

    /// Works out the key from what is typed and the name, and says what is
    /// wrong when there is no usable key.
    private func applyKey() {
        guard isInUse else {
            keyError = nil
            return
        }
        let typed = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.isEmpty {
            if let derived = MeshCoreChannelSecret.derive(fromName: channel.settings.name) {
                channel.settings.psk = derived
                keyError = nil
            } else {
                channel.settings.psk = Data()
                keyError = "Enter a key, or start the name with # to have the key made from the name."
            }
            return
        }
        guard let data = MeshCoreFormat.data(fromHex: typed) ?? Data(base64Encoded: typed) else {
            keyError = "That is neither hexadecimal nor base64."
            return
        }
        guard data.count == MeshCoreProtocol.secretLength else {
            keyError = "A key must be 16 bytes. This one is \(data.count)."
            return
        }
        keyError = nil
        channel.settings.psk = data
    }

    private var inUseBinding: Binding<Bool> {
        Binding { isInUse } set: { inUse in
            if inUse {
                channel.role = isPublicSlot ? .primary : .secondary
                applyKey()
            } else {
                // An empty slot has no name and no key.
                channel.role = .disabled
                channel.settings.name = ""
                channel.settings.psk = Data()
                keyText = ""
                keyError = nil
            }
        }
    }

    private var nameBinding: Binding<String> {
        Binding { channel.settings.name } set: { name in
            channel.settings.name = name
            // A key that comes from the name follows the name.
            if keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { applyKey() }
        }
    }
}
