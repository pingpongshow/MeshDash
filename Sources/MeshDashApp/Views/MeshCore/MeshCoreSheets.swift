import MeshtasticCore
import SwiftUI

/// Password entry for a repeater or room server. Stays open to show how the
/// login went.
struct MeshCoreLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    let contact: MeshCoreContact
    let viewModel: MeshCoreViewModel

    @State private var password = ""
    @State private var outcome: MeshCoreLoginOutcome?
    @State private var isWorking = false

    private var passwordIsTooLong: Bool { password.utf8.count > MeshCoreProtocol.maxPasswordBytes }

    private var hasLoggedIn: Bool {
        if case .loggedIn = outcome { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Log in to \(contact.name)").font(.title3.weight(.semibold))
            Text("A \(contact.typeName.lowercased()) has an admin password, and may have a guest password that lets you read it without changing anything. Logging in is needed before it answers commands.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder)
                .onSubmit(logIn)
                .disabled(isWorking || hasLoggedIn)
            if passwordIsTooLong {
                FieldNote("A password can be at most \(MeshCoreProtocol.maxPasswordBytes) characters.", isWarning: true)
            }

            switch outcome {
            case .loggedIn(let isAdmin):
                Label(isAdmin
                        ? "Logged in as admin. You can change this node's settings with commands."
                        : "Logged in as guest. You can read from this node but not change it.",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            case .failed(let reason):
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            case nil:
                EmptyView()
            }

            Spacer(minLength: 0)

            HStack {
                if isWorking {
                    ProgressView().controlSize(.small)
                    Text("Waiting for \(contact.name) to answer…").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if hasLoggedIn {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Log In", action: logIn)
                        .buttonStyle(.borderedProminent)
                        .disabled(isWorking || passwordIsTooLong)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .frame(minHeight: 250)
    }

    private func logIn() {
        guard !isWorking, !hasLoggedIn, !passwordIsTooLong else { return }
        isWorking = true
        outcome = nil
        Task {
            outcome = await viewModel.login(to: contact, password: password)
            isWorking = false
        }
    }
}

/// Sends command lines to a repeater or room server.
struct MeshCoreCommandSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let contact: MeshCoreContact
    let viewModel: MeshCoreViewModel

    @State private var command = ""
    @State private var lastSent: String?

    private var trimmed: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isTooLong: Bool { trimmed.utf8.count > MeshCoreProtocol.maxTextBytes }
    private var canSend: Bool { !trimmed.isEmpty && !isTooLong && !viewModel.isBusy }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Send a command to \(contact.name)").font(.title3.weight(.semibold))
            Text("The reply arrives as a message in the conversation with \(contact.name), not here. The node answers only a radio that has logged in to it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField("Command", text: $command, prompt: Text("Command"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .font(.system(.body, design: .monospaced))
                .onSubmit(send)
            if isTooLong {
                FieldNote("A command can be at most \(MeshCoreProtocol.maxTextBytes) bytes.", isWarning: true)
            }
            if viewModel.logins[contact.nodeNum] == nil {
                FieldNote("This radio has not logged in to \(contact.name) since it connected.", isWarning: true)
            }
            if let lastSent {
                Label("Sent “\(lastSent)”. Look for the reply in the conversation.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack {
                Button("Show Conversation") {
                    model.selectedConversation = .direct(contact.nodeNum)
                    model.sidebarSelection = .messages
                    dismiss()
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Send", action: send)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
            }
        }
        .padding(20)
        .frame(width: 480)
        .frame(minHeight: 250)
    }

    private func send() {
        guard canSend else { return }
        let text = trimmed
        Task {
            if await viewModel.sendCommand(text, to: contact) {
                lastSent = text
                command = ""
            }
        }
    }
}

/// The counters a repeater or room server sent back.
struct MeshCoreStatusSheet: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    let status: MeshCoreStatus

    var body: some View {
        VStack(spacing: 0) {
            Text("Status of \(name)").font(.title3.weight(.semibold)).padding(16)
            Divider()
            Form {
                Section("Device") {
                    DetailRow("Battery", MeshCoreFormat.voltage(millivolts: status.batteryMillivolts))
                    DetailRow("Uptime", Format.duration(Double(status.uptimeSeconds)))
                    DetailRow("Packets waiting to be sent", "\(status.txQueueLength)")
                    DetailRow("Times the queue was full", "\(status.fullEvents)")
                }
                Section("Radio") {
                    DetailRow("Noise floor", "\(status.noiseFloor) dBm")
                    DetailRow("Last signal strength", Format.rssi(Int(status.lastRSSI)))
                    DetailRow("Last signal-to-noise ratio", Format.snr(status.lastSNR))
                    DetailRow("Air time transmitting", Format.duration(Double(status.airtimeSeconds)))
                    DetailRow("Air time receiving", Format.duration(Double(status.rxAirtimeSeconds)))
                }
                Section("Packets") {
                    DetailRow("Sent", "\(status.sent) (\(status.sentFlood) flood, \(status.sentDirect) direct)")
                    DetailRow("Received",
                              "\(status.received) (\(status.receivedFlood) flood, \(status.receivedDirect) direct)")
                    DetailRow("Duplicates received",
                              "\(status.floodDuplicates) flood, \(status.directDuplicates) direct")
                    if let errors = status.receiveErrors {
                        DetailRow("Receive errors", "\(errors)")
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 460, height: 540)
    }
}

/// The sensor readings a node sent back.
struct MeshCoreTelemetrySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let name: String
    let readings: [MeshCoreLPPReading]

    var body: some View {
        VStack(spacing: 0) {
            Text("Telemetry from \(name)").font(.title3.weight(.semibold)).padding(16)
            Divider()
            Form {
                if readings.isEmpty {
                    FieldNote("\(name) answered, but with no readings MeshDash can show.")
                } else {
                    Section {
                        ForEach(Array(readings.enumerated()), id: \.offset) { _, reading in
                            let shown = MeshCoreFormat.reading(reading, metric: model.useMetricUnits)
                            DetailRow("\(shown.label) (channel \(reading.channel))", shown.value)
                        }
                    } footer: {
                        Text("These readings are also kept in the Telemetry section, where they can be charted.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 440, height: 380)
    }
}
