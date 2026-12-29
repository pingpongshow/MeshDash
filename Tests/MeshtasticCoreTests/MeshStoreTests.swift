import Foundation
import MeshtasticProtobufs
import Testing
@testable import MeshtasticCore

struct MeshStoreTests {
    private let radio = "1129467120"

    private func temporaryURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "meshdash-store-\(UUID().uuidString).sqlite")
    }

    private func remove(_ url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }

    private func node(_ num: UInt32, name: String) -> MeshNode {
        var user = User()
        user.id = String(format: "!%08x", num)
        user.longName = name
        var node = MeshNode(num: num)
        node.user = user
        node.lastHeard = Date(timeIntervalSince1970: 1_787_854_800)
        node.snr = 6.25
        node.hopsAway = 2
        return node
    }

    private func message(_ id: UInt32, _ text: String, conversation: ConversationKey = .channel(0),
                         status: MessageStatus = .received, at time: TimeInterval = 1_787_854_800,
                         isRead: Bool = false) -> MeshMessage {
        MeshMessage(id: id, conversation: conversation, fromNode: 0xA1B2_C3D4, toNode: broadcastNodeNum,
                    text: text, timestamp: Date(timeIntervalSince1970: time), status: status, isRead: isRead)
    }

    // MARK: - Nodes

    @Test func nodesSaveAndLoad() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)

        try await store.saveNode(node(0xA1B2_C3D4, name: "Ridge"), radioID: radio)
        let loaded = try await store.loadNodes(radioID: radio)
        #expect(loaded.count == 1)
        #expect(loaded.first?.num == 0xA1B2_C3D4)
        #expect(loaded.first?.user?.longName == "Ridge")
        #expect(loaded.first?.snr == 6.25)
        #expect(loaded.first?.hopsAway == 2)
        #expect(loaded.first?.lastHeard == Date(timeIntervalSince1970: 1_787_854_800))
        // Scoped per radio.
        #expect(try await store.loadNodes(radioID: "other").isEmpty)
    }

    @Test func saveNodesWritesEveryNodeAndUpdatesExistingOnes() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)

        try await store.saveNode(node(3, name: "Old name"), radioID: radio)
        let batch = (1...250).map { node(UInt32($0), name: "Node \($0)") }
        try await store.saveNodes(batch, radioID: radio)
        try await store.saveNodes([], radioID: radio)

        let loaded = try await store.loadNodes(radioID: radio)
        #expect(loaded.count == 250)
        #expect(Set(loaded.map(\.num)) == Set(1...250))
        #expect(loaded.first { $0.num == 3 }?.user?.longName == "Node 3")
    }

    // MARK: - Messages

    @Test func messagesSaveLoadAndUpdate() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)

        try await store.saveMessage(message(2, "second", at: 2000), radioID: radio)
        try await store.saveMessage(message(1, "first", at: 1000), radioID: radio)
        var sent = message(3, "mine", conversation: .direct(9), status: .queued, at: 3000, isRead: true)
        try await store.saveMessage(sent, radioID: radio)
        sent.status = .sent
        try await store.saveMessage(sent, radioID: radio)

        let loaded = try await store.loadMessages(radioID: radio)
        #expect(loaded.map(\.id) == [1, 2, 3], "oldest first")
        #expect(loaded.map(\.text) == ["first", "second", "mine"])
        #expect(loaded.last?.status == .sent)
        #expect(loaded.last?.conversation == .direct(9))
        #expect(loaded.first?.isRead == false)
        #expect(try await store.messageIDs(radioID: radio) == [1, 2, 3])

        try await store.markConversationRead(.channel(0), radioID: radio)
        #expect(try await store.loadMessages(radioID: radio).allSatisfy(\.isRead))

        try await store.deleteConversation(.channel(0), radioID: radio)
        #expect(try await store.loadMessages(radioID: radio).map(\.id) == [3])
    }

    // MARK: - Telemetry

    @Test func telemetrySavesAndLoads() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)
        let time = Date(timeIntervalSince1970: 1_787_854_800)

        try await store.saveTelemetry(
            TelemetrySample(nodeNum: 7, kind: .device, time: time, metrics: ["batteryLevel": 87, "voltage": 4.02]),
            radioID: radio)
        let loaded = try await store.telemetry(for: 7, kind: .device, radioID: radio)
        #expect(loaded.count == 1)
        #expect(loaded.first?.time == time)
        #expect(loaded.first?.metrics == ["batteryLevel": 87, "voltage": 4.02])
        #expect(try await store.telemetry(for: 7, kind: .environment, radioID: radio).isEmpty)
    }

    /// `JSONSerialization` raises an Objective-C exception on NaN, which would
    /// take the process down; reaching the assertions at all is the test.
    @Test func nonFiniteTelemetryDoesNotCrashAndIsNotStored() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)
        let time = Date(timeIntervalSince1970: 1_787_854_800)

        try await store.saveTelemetry(
            TelemetrySample(nodeNum: 7, kind: .environment, time: time,
                            metrics: ["temperature": .nan, "relativeHumidity": .infinity, "lux": 120]),
            radioID: radio)
        let loaded = try await store.telemetry(for: 7, kind: .environment, radioID: radio)
        #expect(loaded.first?.metrics == ["lux": 120])

        // Nothing usable at all: no row, rather than an empty one.
        try await store.saveTelemetry(
            TelemetrySample(nodeNum: 8, kind: .environment, time: time, metrics: ["temperature": .nan]),
            radioID: radio)
        #expect(try await store.telemetry(for: 8, kind: .environment, radioID: radio).isEmpty)
    }

    @Test func nonFiniteTracerouteSNRDoesNotCrash() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)

        var result = TracerouteResult(id: 1, target: 9, requestedAt: Date(timeIntervalSince1970: 1000))
        result.forwardRoute = [.init(nodeNum: 5, snr: .nan), .init(nodeNum: 6, snr: 4.5)]
        try await store.saveTraceroute(result, radioID: radio)

        let loaded = try await store.loadTraceroutes(radioID: radio)
        #expect(loaded.first?.forwardRoute.map(\.nodeNum) == [5, 6])
        #expect(loaded.first?.forwardRoute.last?.snr == 4.5)
    }

    // MARK: - Migrations

    @Test func aNewDatabaseIsAtTheCurrentSchemaVersion() throws {
        let url = temporaryURL()
        defer { remove(url) }
        _ = try MeshStore(fileURL: url)
        #expect(MeshStore.schemaVersion >= 1)

        let raw = try SQLiteDatabase(path: url.path)
        #expect(try raw.query("PRAGMA user_version;") { Int($0.int(0)) } == [MeshStore.schemaVersion])
        let columns = try raw.query("PRAGMA table_info(waypoints);") { $0.string(1) }
        #expect(columns.contains("expires"))
    }

    /// A database written before versioning existed has `user_version` 0 and
    /// the first-release tables. Opening it must add what later builds need
    /// and carry over what is there.
    @Test func anUnversionedDatabaseIsUpgradedInPlace() async throws {
        let url = temporaryURL()
        defer { remove(url) }

        var expiring = Waypoint()
        expiring.id = 11
        expiring.name = "Checkpoint"
        expiring.expire = 5000
        var permanent = Waypoint()
        permanent.id = 12
        permanent.name = "Base"

        do {
            let raw = try SQLiteDatabase(path: url.path)
            try raw.execute("""
                CREATE TABLE waypoints (
                    radio_id TEXT NOT NULL, id INTEGER NOT NULL, proto BLOB NOT NULL,
                    from_node INTEGER NOT NULL, received REAL NOT NULL,
                    PRIMARY KEY (radio_id, id));
                """)
            for waypoint in [expiring, permanent] {
                try raw.run("INSERT INTO waypoints VALUES (?1,?2,?3,?4,?5)",
                            [.text(radio), SQLValue(waypoint.id), .blob(try waypoint.serializedData()),
                             .integer(7), .real(100)])
            }
        }

        let store = try MeshStore(fileURL: url)
        #expect(try await store.loadWaypoints(radioID: radio).count == 2)

        let raw = try SQLiteDatabase(path: url.path)
        #expect(try raw.query("PRAGMA user_version;") { Int($0.int(0)) } == [MeshStore.schemaVersion])
        let expiries = try raw.query("SELECT id, expires FROM waypoints ORDER BY id") {
            ($0.int(0), $0.doubleOptional(1))
        }
        #expect(expiries.map(\.0) == [11, 12])
        #expect(expiries.first?.1 == 5000)
        #expect(expiries.last?.1 == nil)

        // Opening again is a no-op, not a second migration.
        _ = try MeshStore(fileURL: url)
        #expect(try await store.loadWaypoints(radioID: radio).count == 2)
    }

    /// Legacy known-device rows that cannot be read must not be destroyed by
    /// the rebuild of that table.
    @Test func unreadableLegacyDevicesAreKeptNotDropped() async throws {
        let url = temporaryURL()
        defer { remove(url) }

        do {
            let legacy = try SQLiteDatabase(path: url.path)
            try legacy.execute("""
                CREATE TABLE known_devices (
                    address_json TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    detail TEXT NOT NULL,
                    last_connected REAL NOT NULL
                );
                """)
            let rows = [
                ("{\"meshpoint\":{\"host\":\"192.0.2.62\",\"port\":8080}}", "Gateway"),
                ("{\"somethingNewer\":{\"id\":1}}", "From a later build"),
            ]
            for row in rows {
                try legacy.run("INSERT INTO known_devices VALUES (?1,?2,?3,?4)",
                               [.text(row.0), .text(row.1), .text(""), .real(1000)])
            }
        }

        let store = try MeshStore(fileURL: url)
        #expect(try await store.knownDevices().map(\.name) == ["Gateway"])

        let raw = try SQLiteDatabase(path: url.path)
        let kept = try raw.query("SELECT name FROM known_devices_legacy ORDER BY name") { $0.string(0) }
        #expect(kept == ["From a later build", "Gateway"])
    }

    // MARK: - Pruning

    @Test func pruningRemovesOldHistoryAndExpiredWaypointsButNeverMessages() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)
        let now = Date(timeIntervalSince1970: 1_787_854_800)
        let cutoff = now.addingTimeInterval(-90 * 86_400)
        let old = cutoff.addingTimeInterval(-86_400)

        try await store.saveTelemetry(TelemetrySample(nodeNum: 7, kind: .device, time: old, metrics: ["voltage": 3.9]), radioID: radio)
        try await store.saveTelemetry(TelemetrySample(nodeNum: 7, kind: .device, time: now, metrics: ["voltage": 4.0]), radioID: radio)
        try await store.savePosition(PositionSample(nodeNum: 7, time: old, latitude: 1, longitude: 2), radioID: radio)
        try await store.saveMessage(message(1, "years old", at: 1000), radioID: radio)

        var expired = Waypoint()
        expired.id = 1
        expired.expire = UInt32(now.timeIntervalSince1970) - 60
        var current = Waypoint()
        current.id = 2
        current.expire = UInt32(now.timeIntervalSince1970) + 3600
        var permanent = Waypoint()
        permanent.id = 3
        for waypoint in [expired, current, permanent] {
            try await store.saveWaypoint(waypoint, from: 7, radioID: radio)
        }

        try await store.pruneHistory(olderThan: cutoff, now: now)

        #expect(try await store.telemetry(for: 7, kind: .device, radioID: radio).map(\.time) == [now])
        #expect(try await store.positions(for: 7, radioID: radio).isEmpty)
        #expect(Set(try await store.loadWaypoints(radioID: radio).map(\.waypoint.id)) == [2, 3])
        // Conversations are the user's; no retention setting covers them.
        #expect(try await store.loadMessages(radioID: radio).map(\.id) == [1])
    }

    // MARK: - Meshpoint packet ids

    @Test func gatewayPacketIDsAreRememberedPerRadio() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)

        try await store.recordMeshpointMessages([(gatewayID: 500, localID: 42), (gatewayID: 501, localID: 501)],
                                                radioID: radio)
        try await store.recordMeshpointMessages([], radioID: radio)
        #expect(try await store.meshpointMessageIDs(radioID: radio) == [500: 42, 501: 501])
        #expect(try await store.meshpointMessageIDs(radioID: "other").isEmpty)

        // Survives reopening the database.
        let reopened = try MeshStore(fileURL: url)
        #expect(try await reopened.meshpointMessageIDs(radioID: radio)[500] == 42)

        try await store.eraseAll(radioID: radio)
        #expect(try await store.meshpointMessageIDs(radioID: radio).isEmpty)
    }

    /// The gateway reports a message sent from here under its own id; this
    /// is how that row is tied back to the copy already stored.
    @Test func aSentMessageIsMatchedToTheGatewaysRow() async throws {
        let url = temporaryURL()
        defer { remove(url) }
        let store = try MeshStore(fileURL: url)
        let sentAt = Date(timeIntervalSince1970: 1_787_854_800)

        try await store.saveMessage(message(42, "on my way", conversation: .direct(9), status: .sent,
                                            at: sentAt.timeIntervalSince1970, isRead: true), radioID: radio)
        try await store.saveMessage(message(43, "on my way", conversation: .direct(9), status: .received,
                                            at: sentAt.timeIntervalSince1970), radioID: radio)

        func match(_ text: String, in conversation: ConversationKey, offset: TimeInterval) async throws -> UInt32? {
            try await store.unmatchedOutgoingMessageID(in: conversation, text: text,
                                                       near: sentAt.addingTimeInterval(offset), radioID: radio)
        }
        #expect(try await match("on my way", in: .direct(9), offset: 45) == 42)
        #expect(try await match("on my way", in: .direct(9), offset: 600) == nil, "too far apart in time")
        #expect(try await match("on my way", in: .channel(0), offset: 0) == nil, "another conversation")
        #expect(try await match("something else", in: .direct(9), offset: 0) == nil)

        // Once tied to a gateway id it cannot absorb a second, separate send.
        try await store.recordMeshpointMessages([(gatewayID: 500, localID: 42)], radioID: radio)
        #expect(try await match("on my way", in: .direct(9), offset: 45) == nil)
    }
}
