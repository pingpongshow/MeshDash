import Foundation

/// How long the MeshCore transport waits for things. The defaults suit a real
/// radio; tests shorten them.
public struct MeshCoreTimings: Sendable {
    /// How long a request may wait for its reply.
    public var requestTimeout: Duration = .seconds(5)
    /// How long the contact list may go quiet between two of its frames.
    public var contactsTimeout: Duration = .seconds(20)
    /// How long the radio has to answer each of the two opening requests.
    public var handshakeTimeout: Duration = .seconds(6)
    /// A confirmation is waited for this many times the timeout the radio suggests.
    public var acknowledgementScale: Double = 1.2
    /// Used when the radio suggests no timeout at all.
    public var fallbackAcknowledgementTimeout: Duration = .seconds(15)
    /// How many times a direct message is sent before it is called failed.
    public var sendAttempts = 3
    /// How often the radio's battery is read while connected.
    public var batteryInterval: Duration = .seconds(300)
    /// How many queued messages are collected in one go before yielding.
    /// The radio holds 16; the margin covers ones that arrive meanwhile.
    public var drainLimit = 64
    /// After a setting the radio refused, how long until the radio's real
    /// value is shown again. The session applies the value it sent once the
    /// save call returns, so the correction has to come after that.
    public var settingsEchoDelay: Duration = .milliseconds(300)
    /// How long a push that nobody was waiting for yet is kept, in case the
    /// request that expects it is only a moment behind.
    public var unclaimedPushLifetime: Duration = .seconds(2)

    public init() {}
}

/// What can go wrong with a MeshCore-only operation, in plain words.
public enum MeshCoreError: Error, LocalizedError, Sendable, Equatable {
    case notConnected
    /// The radio did not answer. The text says what was being done.
    case timedOut(String)
    /// The radio answered ERR. The text says what was being done.
    case refused(MeshCoreErrorCode?, String)
    case unknownContact
    case invalid(String)
    case loginRefused
    case unexpectedReply(String)

    public var errorDescription: String? {
        switch self {
        case .notConnected:
            "Not connected to a MeshCore radio."
        case .timedOut(let doing):
            "Could not \(doing): there was no answer in time."
        case .refused(let code, let doing):
            "Could not \(doing): \(code?.plainDescription ?? "the radio reported an error")."
        case .unknownContact:
            "That node is not in this radio's contacts."
        case .invalid(let detail):
            detail
        case .loginRefused:
            "The node refused the login. Check the password."
        case .unexpectedReply(let doing):
            "Could not \(doing): the radio's answer made no sense."
        }
    }
}

/// Sends requests to the radio strictly one after another.
///
/// The radio answers in order and its replies carry no request id, so the
/// only way to know which request a reply belongs to is to have exactly one
/// outstanding. Pushes can arrive in between; they never come through here.
/// A reply of a kind the waiting request did not ask for is refused too, so a
/// late answer to a request that already timed out is not taken for the
/// answer to the next one.
actor MeshCoreCommandQueue {
    /// What a waiting request makes of a frame.
    enum Step: Sendable {
        /// Not part of this request's answer.
        case unrelated
        /// Part of the answer, with more to come.
        case more
        /// The last frame of the answer.
        case done
    }

    enum Failure: Error {
        case timedOut
        case closed
    }

    private struct InFlight {
        let id: UInt64
        var frames: [Data] = []
        let accept: @Sendable (Data) -> Step
        let continuation: CheckedContinuation<[Data], Error>
        let timeout: Duration
        var deadline: ContinuousClock.Instant
    }

    private let write: @Sendable (Data) async throws -> Void
    private var inFlight: InFlight?
    /// True while a request holds the turn, from before it is written until
    /// its answer, error or timeout.
    private var isBusy = false
    private var waitingForTurn: [CheckedContinuation<Void, Never>] = []
    private var isClosed = false
    private var nextID: UInt64 = 0

    init(write: @escaping @Sendable (Data) async throws -> Void) {
        self.write = write
    }

    /// Sends `frame` and returns the frames of its answer.
    ///
    /// `accept` is shown every reply that arrives while this request waits and
    /// says whether it belongs. `timeout` is how long the radio may stay
    /// silent; it starts again with each frame taken.
    func request(_ frame: Data, timeout: Duration,
                 accept: @escaping @Sendable (Data) -> Step) async throws -> [Data] {
        await takeTurn()
        defer { passTurn() }
        guard !isClosed else { throw Failure.closed }

        nextID += 1
        let id = nextID
        return try await withCheckedThrowingContinuation { continuation in
            // Registered before the write, so a fast reply finds it waiting.
            inFlight = InFlight(id: id, accept: accept, continuation: continuation,
                                timeout: timeout, deadline: .now + timeout)
            Task { await self.transmit(frame, for: id) }
            Task { await self.watch(id) }
        }
    }

    /// Sends a frame the radio does not answer, in its turn like any other.
    func post(_ frame: Data) async throws {
        await takeTurn()
        defer { passTurn() }
        guard !isClosed else { throw Failure.closed }
        try await write(frame)
    }

    /// Offers a reply to the waiting request. False when nobody wanted it.
    func deliver(_ frame: Data) -> Bool {
        guard var request = inFlight else { return false }
        switch request.accept(frame) {
        case .unrelated:
            return false
        case .more:
            request.frames.append(frame)
            request.deadline = .now + request.timeout
            inFlight = request
            return true
        case .done:
            request.frames.append(frame)
            inFlight = nil
            request.continuation.resume(returning: request.frames)
            return true
        }
    }

    /// Fails the waiting request and every one behind it. Used when the link ends.
    func close() {
        isClosed = true
        if let request = inFlight {
            inFlight = nil
            request.continuation.resume(throwing: Failure.closed)
        }
    }

    // MARK: - Turn taking

    private func takeTurn() async {
        if !isBusy {
            isBusy = true
            return
        }
        // The turn is handed over directly, so `isBusy` stays true.
        await withCheckedContinuation { waitingForTurn.append($0) }
    }

    private func passTurn() {
        if waitingForTurn.isEmpty {
            isBusy = false
        } else {
            waitingForTurn.removeFirst().resume()
        }
    }

    // MARK: - The request in flight

    private func transmit(_ frame: Data, for id: UInt64) async {
        do {
            try await write(frame)
        } catch {
            fail(id, with: error)
        }
    }

    /// Fails the request when its deadline passes without a frame.
    private func watch(_ id: UInt64) async {
        while let request = inFlight, request.id == id {
            if ContinuousClock.now >= request.deadline {
                fail(id, with: Failure.timedOut)
                return
            }
            try? await Task.sleep(until: request.deadline, clock: .continuous)
        }
    }

    private func fail(_ id: UInt64, with error: Error) {
        guard let request = inFlight, request.id == id else { return }
        inFlight = nil
        request.continuation.resume(throwing: error)
    }
}
