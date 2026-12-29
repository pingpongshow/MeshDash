import Foundation
import MeshtasticCore
import Observation

/// A sheet the MeshCore page is showing.
enum MeshCoreSheet: Identifiable {
    case login(MeshCoreContact)
    case command(MeshCoreContact)
    case status(name: String, status: MeshCoreStatus)
    case telemetry(name: String, readings: [MeshCoreLPPReading])

    var id: String {
        switch self {
        case .login(let contact): "login-\(contact.nodeNum)"
        case .command(let contact): "command-\(contact.nodeNum)"
        case .status(let name, _): "status-\(name)"
        case .telemetry(let name, _): "telemetry-\(name)"
        }
    }
}

/// How a login attempt ended.
enum MeshCoreLoginOutcome: Equatable {
    case loggedIn(isAdmin: Bool)
    case failed(String)
}

/// State of the MeshCore page: copies of the transport's snapshots, kept
/// current, and the one radio operation that may be running at a time.
@MainActor
@Observable
final class MeshCoreViewModel {
    private(set) var deviceInfo: MeshCoreDeviceInfo?
    private(set) var selfInfo: MeshCoreSelfInfo?
    private(set) var contacts: [MeshCoreContact] = []
    private(set) var discovered: [MeshCoreContact] = []

    private(set) var battery: MeshCoreBattery?
    private(set) var stats: MeshCoreStats?
    private(set) var isLoadingStats = false
    /// Why the battery and statistics could not be read, when they could not.
    private(set) var statsError: String?

    /// What is being done right now, worded for the progress line. Nil when
    /// nothing is running; only one operation runs at a time.
    private(set) var runningAction: String?
    var isBusy: Bool { runningAction != nil }

    /// Nodes logged in to since connecting, and whether as admin.
    private(set) var logins: [UInt32: Bool] = [:]

    var sheet: MeshCoreSheet?

    @ObservationIgnored private var transport: MeshCoreTransport?
    @ObservationIgnored private var session: MeshSession?

    // MARK: - Following the radio

    /// Shows one transport's snapshots and keeps them current until its link
    /// closes or the calling task is cancelled. With `readStats` the battery
    /// and counters are read once as well, which needs the radio to be ready.
    func follow(_ transport: MeshCoreTransport?, session: MeshSession, readStats: Bool) async {
        if self.transport !== transport {
            // What was read from, or done on, another connection does not carry over.
            battery = nil
            stats = nil
            statsError = nil
            logins = [:]
            sheet = nil
        }
        self.transport = transport
        self.session = session
        guard let transport else {
            reload()
            return
        }
        // Listen first, so a change made while reading is not missed.
        let changes = transport.snapshotChanges()
        reload()
        if readStats {
            // Beside the loop below, so the page keeps up while the radio answers.
            Task { await refreshStats() }
        }
        for await _ in changes { reload() }
    }

    private func reload() {
        deviceInfo = transport?.deviceInfo
        selfInfo = transport?.selfInfo
        contacts = transport?.contacts ?? []
        discovered = transport?.discovered ?? []
        // A contact that is gone is no longer logged in to.
        let known = Set(contacts.map(\.nodeNum))
        logins = logins.filter { known.contains($0.key) }
    }

    /// Reads the battery, storage and counters. Runs beside other operations;
    /// the transport sends its requests one after another either way.
    func refreshStats() async {
        guard let transport, !isLoadingStats else { return }
        isLoadingStats = true
        defer { isLoadingStats = false }
        var problem: String?
        var newBattery: MeshCoreBattery?
        var newStats: MeshCoreStats?
        do {
            newBattery = try await transport.batteryAndStorage()
        } catch {
            problem = error.localizedDescription
        }
        do {
            newStats = try await transport.stats()
        } catch {
            problem = problem ?? error.localizedDescription
        }
        // An answer from a connection that has since been replaced is not shown.
        guard transport === self.transport else { return }
        if let newBattery { battery = newBattery }
        if let newStats { stats = newStats }
        statsError = problem
    }

    // MARK: - Running operations

    /// Runs one radio operation with the progress line showing. Returns its
    /// result, or nil after posting the error as a notice.
    private func run<T: Sendable>(_ progress: String, failure: String,
                                  _ work: @MainActor (MeshCoreTransport) async throws -> T) async -> T? {
        guard runningAction == nil else { return nil }
        guard let transport else {
            session?.post(title: failure, detail: "Not connected to a MeshCore radio.", isError: true)
            return nil
        }
        runningAction = progress
        defer { runningAction = nil }
        do {
            return try await work(transport)
        } catch {
            session?.post(title: failure, detail: error.localizedDescription, isError: true)
            return nil
        }
    }

    private func succeeded(_ title: String, _ detail: String = "") {
        session?.post(title: title, detail: detail, isError: false)
    }

    // MARK: - Adverts

    func sendAdvert(flood: Bool) async {
        let done: Void? = await run(flood ? "Sending an advert to the whole mesh…" : "Sending an advert to nearby nodes…",
                                    failure: "Could not send the advert") { try await $0.sendAdvert(flood: flood) }
        guard done != nil else { return }
        succeeded("Advert sent", flood ? "Repeaters pass it on across the mesh." : "Nodes in direct radio range can hear it.")
    }

    // MARK: - Contacts

    func setFavourite(_ contact: MeshCoreContact, isFavourite: Bool) async {
        // The star changes as soon as the radio accepts it, so no notice is needed.
        let _: Void? = await run(isFavourite ? "Adding \(contact.name) to favorites…" : "Removing \(contact.name) from favorites…",
                                 failure: "Could not update \(contact.name)") {
            try await $0.setFavourite(contact.nodeNum, isFavourite: isFavourite)
        }
    }

    func resetRoute(_ contact: MeshCoreContact) async {
        let done: Void? = await run("Resetting the route to \(contact.name)…",
                                    failure: "Could not reset the route") { try await $0.resetPath(for: contact.nodeNum) }
        guard done != nil else { return }
        succeeded("Route reset", "The next message to \(contact.name) floods the mesh and a new route is learned from the answer.")
    }

    func findRoute(_ contact: MeshCoreContact) async {
        let found = await run("Looking for a route to \(contact.name)…",
                              failure: "Could not find a route to \(contact.name)") {
            try await $0.discoverPath(to: contact.nodeNum)
        }
        guard let found else { return }
        succeeded("Route to \(contact.name) found",
                  "There: \(MeshCoreFormat.path(found.outPath)). Back: \(MeshCoreFormat.path(found.inPath)).")
    }

    func share(_ contact: MeshCoreContact) async {
        let done: Void? = await run("Sharing \(contact.name)…",
                                    failure: "Could not share \(contact.name)") { try await $0.shareContact(contact.nodeNum) }
        guard done != nil else { return }
        succeeded("Contact shared", "\(contact.name) was sent out as an advert for nearby nodes to add.")
    }

    /// Copies a contact's link, or this radio's own with nil.
    func copyLink(for contact: MeshCoreContact?) async {
        let link = await run("Reading the contact link…", failure: "Could not read the contact link") {
            try await $0.exportContact(contact?.nodeNum)
        }
        guard let link else { return }
        MeshCoreFormat.copy(link)
        succeeded("Contact link copied",
                  contact.map { "The link for \($0.name) is on the clipboard." } ?? "This radio's own link is on the clipboard.")
    }

    /// Adds the contact in a pasted link. True when the radio took it.
    func importLink(_ link: String) async -> Bool {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        let done: Void? = await run("Adding the contact…", failure: "Could not add the contact") {
            try await $0.importContact(text)
        }
        guard done != nil else { return false }
        succeeded("Contact added", "It appears under Contacts once the radio has listed it.")
        return true
    }

    func addDiscovered(_ contact: MeshCoreContact) async {
        let done: Void? = await run("Adding \(contact.name)…",
                                    failure: "Could not add \(contact.name)") { try await $0.addDiscovered(contact) }
        guard done != nil else { return }
        succeeded("Contact added", "\(contact.name) is now in the radio's contacts.")
    }

    // MARK: - Repeaters and room servers

    /// Logs in and says how it went. The login sheet shows the answer, so a
    /// refusal is returned, not posted.
    func login(to contact: MeshCoreContact, password: String) async -> MeshCoreLoginOutcome {
        guard runningAction == nil else { return .failed("The radio is busy with something else. Try again in a moment.") }
        guard let transport else { return .failed("Not connected to a MeshCore radio.") }
        runningAction = "Logging in to \(contact.name)…"
        defer { runningAction = nil }
        do {
            let result = try await transport.login(to: contact.nodeNum, password: password)
            logins[contact.nodeNum] = result.isAdmin
            succeeded("Logged in to \(contact.name)", result.isAdmin ? "As admin." : "As guest.")
            return .loggedIn(isAdmin: result.isAdmin)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func logout(from contact: MeshCoreContact) async {
        let done: Void? = await run("Logging out of \(contact.name)…",
                                    failure: "Could not log out of \(contact.name)") { try await $0.logout(from: contact.nodeNum) }
        guard done != nil else { return }
        logins[contact.nodeNum] = nil
        succeeded("Logged out of \(contact.name)")
    }

    func requestStatus(of contact: MeshCoreContact) async {
        let status = await run("Asking \(contact.name) for its status…",
                               failure: "Could not read the status of \(contact.name)") {
            try await $0.requestStatus(of: contact.nodeNum)
        }
        guard let status else { return }
        sheet = .status(name: contact.name, status: status)
    }

    func requestTelemetry(of contact: MeshCoreContact) async {
        let readings = await run("Asking \(contact.name) for its sensor readings…",
                                 failure: "Could not read the sensors of \(contact.name)") {
            try await $0.requestTelemetry(of: contact.nodeNum)
        }
        guard let readings else { return }
        sheet = .telemetry(name: contact.name, readings: readings)
    }

    /// Sends a command line. True when the radio accepted it for sending.
    func sendCommand(_ text: String, to contact: MeshCoreContact) async -> Bool {
        let done: Void? = await run("Sending the command to \(contact.name)…",
                                    failure: "Could not send the command") { try await $0.sendCommand(text, to: contact.nodeNum) }
        guard done != nil else { return false }
        succeeded("Command sent", "The reply arrives in the conversation with \(contact.name).")
        return true
    }

    // MARK: - This radio

    func setAddsContactsAutomatically(_ automatic: Bool) async {
        let done: Void? = await run("Saving the contact setting…", failure: "Could not save the contact setting") {
            try await $0.setManualAddContacts(!automatic)
        }
        guard done != nil else { return }
        succeeded(automatic ? "New contacts are added automatically" : "New contacts wait to be added by hand")
    }

    /// Sets the Bluetooth pairing PIN. True when the radio took it.
    func setPIN(_ pin: UInt32) async -> Bool {
        let done: Void? = await run("Setting the pairing PIN…", failure: "Could not set the pairing PIN") {
            try await $0.setDevicePIN(pin)
        }
        guard done != nil else { return false }
        succeeded("Pairing PIN set", pin == 0
            ? "The fixed PIN was removed."
            : "macOS asks for the new PIN the next time it pairs with the radio.")
        return true
    }

    func factoryReset() async {
        let done: Void? = await run("Erasing the radio…", failure: "Could not reset the radio") {
            try await $0.factoryReset()
        }
        guard done != nil else { return }
        succeeded("Radio erased",
                  "Its contacts, channels and identity key are gone. Restart the radio if it does not do so by itself, then connect again.")
    }
}
