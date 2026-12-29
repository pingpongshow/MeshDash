import Foundation

/// What a link reports to the MeshCore transport.
public enum MeshCoreLinkEvent: Sendable {
    /// One whole frame from the radio, code byte first, with any link framing removed.
    case frame(Data)
    /// Progress worth showing while connecting.
    case status(String)
    /// The link has ended. The error is nil when it was closed on purpose.
    case closed(TransportError?)
}

/// A connection to a MeshCore companion radio that carries whole frames.
///
/// Serial and TCP wrap each frame in a marker and a length; Bluetooth sends
/// one frame per write. That difference stays inside the link, so the
/// transport above deals only in frames.
public protocol MeshCoreLink: AnyObject, Sendable {
    /// The stream of frames and link events. Asked for once, before `connect()`.
    func frames() -> AsyncStream<MeshCoreLinkEvent>
    /// Opens the link. Returns once frames can be sent and received.
    func connect() async throws
    /// Sends one frame, code byte first.
    func send(_ frame: Data) async throws
    /// Closes the link and ends the stream. Safe to call more than once.
    func disconnect() async
}
