import Foundation
import MeshtasticCore
import MeshtasticProtobufs
import Observation
import SwiftUI
import UserNotifications

/// What is on the other end of the connection, as far as the choice of
/// screens goes. With nothing connected it counts as a Meshtastic radio.
enum BackendFlavor: Equatable {
    case meshtastic, meshpoint, meshCore
}

/// Top-level sections in the sidebar.
enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case messages, nodes, map, telemetry, channels, gateway, meshCore, configuration, diagnostics

    var id: String { rawValue }

    /// The Gateway page only makes sense for a Meshpoint connection, the
    /// MeshCore page only for a MeshCore radio, and the Channels editor only
    /// for a radio of either kind.
    func isAvailable(on backend: BackendFlavor) -> Bool {
        switch self {
        case .gateway: backend == .meshpoint
        case .meshCore: backend == .meshCore
        case .channels: backend != .meshpoint
        default: true
        }
    }

    /// The sections the sidebar and the Go menu offer for a connection.
    static func available(on backend: BackendFlavor) -> [SidebarSection] {
        allCases.filter { $0.isAvailable(on: backend) }
    }

    var title: String {
        switch self {
        case .messages: "Messages"
        case .nodes: "Nodes"
        case .map: "Map"
        case .telemetry: "Telemetry"
        case .channels: "Channels"
        case .gateway: "Gateway"
        case .meshCore: "MeshCore"
        case .configuration: "Configuration"
        case .diagnostics: "Diagnostics"
        }
    }

    var symbolName: String {
        switch self {
        case .messages: "bubble.left.and.bubble.right"
        case .nodes: "point.3.filled.connected.trianglepath.dotted"
        case .map: "map"
        case .telemetry: "chart.xyaxis.line"
        case .channels: "number"
        case .gateway: "server.rack"
        case .meshCore: "dot.radiowaves.left.and.right"
        case .configuration: "slider.horizontal.3"
        case .diagnostics: "stethoscope"
        }
    }
}

/// An action that destroys something or interrupts the radio, waiting for the
/// user to confirm it. Raised from menus, which cannot present an alert
/// themselves, and shown by the main window.
enum PendingConfirmation: Identifiable, Equatable {
    case rebootRadio
    case removeNode(UInt32)
    case deleteConversation(ConversationKey)
    case deleteMessage(UInt32)

    var id: String {
        switch self {
        case .rebootRadio: "reboot"
        case .removeNode(let num): "node-\(num)"
        case .deleteConversation(let key): "conversation-\(key)"
        case .deleteMessage(let id): "message-\(id)"
        }
    }

    var confirmTitle: String {
        switch self {
        case .rebootRadio: "Reboot"
        case .removeNode: "Remove"
        case .deleteConversation, .deleteMessage: "Delete"
        }
    }

    var isDestructive: Bool { self != .rebootRadio }
}

/// App-wide state: the live session plus everything the UI needs that is not
/// part of the mesh itself (discovery, selection, preferences).
@MainActor
@Observable
final class AppModel {
    let session: MeshSession
    let bluetoothScanner = BluetoothScanner()
    let networkScanner = NetworkScanner()

    var sidebarSelection: SidebarSection? = .messages
    var selectedConversation: ConversationKey?
    var selectedNode: UInt32?
    var isShowingConnectSheet = false
    /// The action the main window is asking the user to confirm, if any.
    var pendingConfirmation: PendingConfirmation?
    /// Set when the store could not be opened; the app still runs, without history.
    var storeFailure: String?

    // Preferences, mirrored into UserDefaults.
    var notificationsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(notificationsEnabled, forKey: "notificationsEnabled")
            // Permission may never have been asked for if the preference was
            // off at launch.
            if notificationsEnabled, !oldValue {
                Task { await requestNotificationAuthorization() }
            }
        }
    }
    var reconnectOnLaunch: Bool {
        didSet { UserDefaults.standard.set(reconnectOnLaunch, forKey: "reconnectOnLaunch") }
    }
    var useMetricUnits: Bool {
        didSet { UserDefaults.standard.set(useMetricUnits, forKey: "useMetricUnits") }
    }
    var historyRetentionDays: Int {
        didSet {
            UserDefaults.standard.set(historyRetentionDays, forKey: "historyRetentionDays")
            session.historyRetentionDays = historyRetentionDays
        }
    }

    private var notificationsAuthorized = false
    private var hasStarted = false

    /// The kind of device the session is connected to, which decides which
    /// sections are offered.
    var backend: BackendFlavor {
        if session.isMeshpointBackend { return .meshpoint }
        if session.isMeshCoreBackend { return .meshCore }
        return .meshtastic
    }

    init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            "notificationsEnabled": true,
            "reconnectOnLaunch": true,
            "useMetricUnits": true,
            "historyRetentionDays": 90,
        ])
        notificationsEnabled = defaults.bool(forKey: "notificationsEnabled")
        reconnectOnLaunch = defaults.bool(forKey: "reconnectOnLaunch")
        useMetricUnits = defaults.bool(forKey: "useMetricUnits")
        historyRetentionDays = defaults.integer(forKey: "historyRetentionDays")

        // A broken database must not stop the app from talking to a radio, so
        // fall back to an in-memory store and tell the user.
        var failure: String?
        var store: MeshStore?
        do {
            store = try MeshStore(fileURL: try MeshStore.defaultURL())
        } catch {
            failure = error.localizedDescription
        }
        if store == nil {
            // Fall back to a scratch database so the app still runs, then to an
            // unlinked temporary file if even that location is unwritable.
            let scratch = FileManager.default.temporaryDirectory
                .appending(path: "MeshDash-\(ProcessInfo.processInfo.processIdentifier).sqlite")
            store = try? MeshStore(fileURL: scratch)
        }
        guard let store else {
            // SQLite cannot open anything at all on this system; there is no
            // sensible way to continue.
            fatalError("MeshDash could not open a database: \(failure ?? "unknown error")")
        }
        self.session = MeshSession(store: store)
        self.storeFailure = failure
        self.session.historyRetentionDays = historyRetentionDays

        session.onIncomingMessage = { [weak self] message, sender in
            self?.postNotification(for: message, from: sender)
        }
    }

    // MARK: - Startup

    /// Starts discovery and reconnects to the last radio. Every window calls
    /// this when it opens, so only the first call of a launch does anything;
    /// the work is not tied to that window, which may close before it ends.
    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        Task { await performStartup() }
    }

    private func performStartup() async {
        bluetoothScanner.start()
        networkScanner.start()
        await requestNotificationAuthorization()

        if reconnectOnLaunch {
            let known = await session.knownDevices()
            if let last = known.first {
                await session.connect(to: last)
            } else {
                isShowingConnectSheet = true
            }
        } else {
            isShowingConnectSheet = true
        }
    }

    /// Everything discovery has turned up, deduplicated and grouped.
    func discoveredDevices(for kind: TransportKind) -> [DiscoveredDevice] {
        switch kind {
        case .bluetooth: bluetoothScanner.devices
        case .tcp: networkScanner.devices
        case .serial: SerialPortScanner.discoveredDevices()
        // Meshpoint gateways do not advertise themselves, so they are only ever
        // the ones the user has added by address.
        case .meshpoint: []
        }
    }

    func connect(to device: DiscoveredDevice) async {
        isShowingConnectSheet = false
        await session.connect(to: device)
    }

    // MARK: - Confirmations

    func confirmationTitle(for confirmation: PendingConfirmation) -> String {
        switch confirmation {
        case .rebootRadio:
            "Reboot \(session.myNode?.longName ?? "the radio")?"
        case .removeNode(let num):
            if !session.isMeshCoreBackend {
                "Remove \(session.name(of: num)) from the node database?"
            } else if session.meshCore?.contact(for: num) != nil {
                "Remove \(session.name(of: num)) from the radio's contacts?"
            } else {
                "Remove \(session.name(of: num)) from the node list?"
            }
        case .deleteConversation(.channel(let index)):
            "Delete every message in \(session.channelName(index))?"
        case .deleteConversation(.direct(let num)):
            "Delete the conversation with \(session.name(of: num))?"
        case .deleteMessage:
            "Delete this message?"
        }
    }

    func confirmationMessage(for confirmation: PendingConfirmation) -> String {
        switch confirmation {
        case .rebootRadio:
            return session.isMeshCoreBackend
                ? "The radio restarts straight away and MeshDash reconnects on its own."
                : "The radio restarts in five seconds and MeshDash reconnects on its own."
        case .removeNode(let num) where session.isMeshCoreBackend:
            return session.meshCore?.contact(for: num) != nil
                ? "The radio forgets this contact and its route, and MeshDash removes it from the node list. You cannot message it until it is added again."
                : "This node is not one of the radio's contacts. MeshDash removes it from the node list."
        case .removeNode:
            return "The radio forgets this node, and MeshDash removes it from the node list. It reappears if the radio hears from it again."
        case .deleteConversation:
            return "Every message in this conversation is removed from MeshDash. This cannot be undone."
        case .deleteMessage(let id):
            let text = session.message(id)?.text ?? ""
            let quoted = text.count > 80 ? "\(text.prefix(80))…" : text
            return "“\(quoted)” is removed from MeshDash only; nodes that already received it keep it. This cannot be undone."
        }
    }

    func perform(_ confirmation: PendingConfirmation) async {
        switch confirmation {
        case .rebootRadio:
            if session.isMeshCoreBackend { await rebootMeshCoreRadio() } else { await session.reboot() }
        case .removeNode(let num):
            if session.isMeshCoreBackend { await removeMeshCoreContact(num) } else { await session.removeNode(num) }
        case .deleteConversation(let key): await session.deleteConversation(key)
        case .deleteMessage(let id): await session.deleteMessage(id)
        }
    }

    // MARK: - Notifications

    private func requestNotificationAuthorization() async {
        guard notificationsEnabled, Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        notificationsAuthorized = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    private func postNotification(for message: MeshMessage, from sender: MeshNode?) {
        guard notificationsEnabled, notificationsAuthorized else { return }
        // Muted nodes and muted channels should stay quiet.
        if sender?.isMuted == true { return }
        if case .channel(let index) = message.conversation,
           index < session.channels.count,
           session.channels[index].settings.hasModuleSettings,
           session.channels[index].settings.moduleSettings.isMuted {
            return
        }

        let content = UNMutableNotificationContent()
        switch message.conversation {
        case .channel(let index):
            content.title = session.channelName(index)
            content.subtitle = sender?.longName ?? session.name(of: message.fromNode)
        case .direct:
            content.title = sender?.longName ?? session.name(of: message.fromNode)
        }
        content.body = message.text
        content.sound = .default

        let request = UNNotificationRequest(identifier: String(message.id), content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
