import Foundation
import Synchronization

/// USB serial link to a MeshCore companion radio: 115200 baud, 8N1, with
/// each frame wrapped in a marker byte and a 16-bit length.
public final class MeshCoreSerialLink: MeshCoreLink, @unchecked Sendable {
    private let path: String
    private let baudRate: speed_t

    private struct State {
        var fileDescriptor: Int32 = -1
        var continuation: AsyncStream<MeshCoreLinkEvent>.Continuation?
        var decoder = MeshCoreFrameDecoder()
        var isClosing = false
    }

    private let state = Mutex(State())

    public init(path: String, baudRate: Int = 115_200) {
        self.path = path
        self.baudRate = speed_t(baudRate)
    }

    public func frames() -> AsyncStream<MeshCoreLinkEvent> {
        AsyncStream { continuation in
            state.withLock { $0.continuation = continuation }
            continuation.onTermination = { [weak self] _ in
                Task { await self?.disconnect() }
            }
        }
    }

    public func connect() async throws {
        // Non-blocking, so a port whose carrier line is down cannot hang the open.
        let descriptor = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw TransportError.openFailed("\(path): \(String(cString: strerror(errno)))")
        }

        // Claim the port so another program cannot take bytes meant for us.
        if ioctl(descriptor, TIOCEXCL) == -1 {
            close(descriptor)
            throw TransportError.openFailed("\(path) is already in use by another program.")
        }
        // Back to blocking reads now that the port is ours.
        if fcntl(descriptor, F_SETFL, 0) == -1 {
            close(descriptor)
            throw TransportError.openFailed("Could not configure \(path): \(String(cString: strerror(errno)))")
        }

        var settings = termios()
        guard tcgetattr(descriptor, &settings) == 0 else {
            close(descriptor)
            throw TransportError.openFailed("Could not read terminal settings for \(path).")
        }
        cfmakeraw(&settings)
        cfsetispeed(&settings, baudRate)
        cfsetospeed(&settings, baudRate)
        settings.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD)
        settings.c_cflag &= ~tcflag_t(PARENB | CSTOPB | CRTSCTS)
        settings.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        // A read returns after 0.5 s with nothing, so the reader thread can
        // notice that the link is being closed.
        withUnsafeMutablePointer(to: &settings.c_cc) { pointer in
            pointer.withMemoryRebound(to: cc_t.self, capacity: Int(NCCS)) { cc in
                cc[Int(VMIN)] = 0
                cc[Int(VTIME)] = 5
            }
        }
        guard tcsetattr(descriptor, TCSANOW, &settings) == 0 else {
            close(descriptor)
            throw TransportError.openFailed("Could not apply terminal settings for \(path).")
        }

        // Raise DTR and RTS together. On an ESP32 auto-reset circuit driving
        // both at once does nothing, whereas changing one alone reboots the board.
        var modemBits: Int32 = 0
        if ioctl(descriptor, TIOCMGET, &modemBits) == 0 {
            modemBits |= (TIOCM_DTR | TIOCM_RTS)
            _ = ioctl(descriptor, TIOCMSET, &modemBits)
        }
        tcflush(descriptor, TCIOFLUSH)

        state.withLock {
            $0.fileDescriptor = descriptor
            $0.isClosing = false
            $0.decoder.reset()
        }
        startReader()
    }

    public func send(_ frame: Data) async throws {
        let framed = MeshCoreFraming.encode(frame)
        let descriptor = state.withLock { $0.fileDescriptor }
        guard descriptor >= 0 else { throw TransportError.writeFailed("Serial port is closed.") }

        try framed.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(descriptor, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR || errno == EAGAIN { continue }
                    throw TransportError.writeFailed(String(cString: strerror(errno)))
                }
                offset += written
            }
        }
    }

    public func disconnect() async {
        let teardown: (Int32, AsyncStream<MeshCoreLinkEvent>.Continuation?)? = state.withLock {
            guard !$0.isClosing else { return nil }
            $0.isClosing = true
            let descriptor = $0.fileDescriptor
            $0.fileDescriptor = -1
            let stream = $0.continuation
            $0.continuation = nil
            return (descriptor, stream)
        }
        guard let (descriptor, stream) = teardown else { return }
        if descriptor >= 0 { close(descriptor) }
        stream?.yield(.closed(nil))
        stream?.finish()
    }

    // MARK: - Reader

    private func startReader() {
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "MeshDash.MeshCoreSerial"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func readLoop() {
        var scratch = [UInt8](repeating: 0, count: 4096)
        while true {
            let (descriptor, closing) = state.withLock { ($0.fileDescriptor, $0.isClosing) }
            guard descriptor >= 0, !closing else { return }

            let count = read(descriptor, &scratch, scratch.count)
            if count > 0 {
                let frames = state.withLock { $0.decoder.consume(Data(scratch[0..<count])) }
                for frame in frames { emit(.frame(frame)) }
            } else if count == 0 {
                // Either the 0.5 s idle timeout, or the port has gone: after a
                // cable is pulled the read can return nothing, at once, for
                // ever. Asking for the modem lines tells the two apart.
                var bits: Int32 = 0
                if ioctl(descriptor, TIOCMGET, &bits) == -1, errno != EINTR {
                    endAfterReadFailure("The radio was unplugged.")
                    return
                }
            } else {
                if errno == EINTR || errno == EAGAIN { continue }
                endAfterReadFailure(String(cString: strerror(errno)))
                return
            }
        }
    }

    private func endAfterReadFailure(_ message: String) {
        let (wasClosing, stream) = state.withLock { s -> (Bool, AsyncStream<MeshCoreLinkEvent>.Continuation?) in
            let wasClosing = s.isClosing
            s.isClosing = true
            let stream = s.continuation
            s.continuation = nil
            if s.fileDescriptor >= 0 { close(s.fileDescriptor); s.fileDescriptor = -1 }
            return (wasClosing, stream)
        }
        if !wasClosing {
            stream?.yield(.closed(.readFailed(message)))
            stream?.finish()
        }
    }

    private func emit(_ event: MeshCoreLinkEvent) {
        state.withLock { $0.continuation }?.yield(event)
    }
}
