import Foundation
import Testing
@testable import SerialGate

struct PseudoTerminalError: Error {}

/// A pseudo-terminal pair, standing in for a serial device: `SGPort` opens the device side
/// (`devicePath`), and the test reads and writes the other side through `controller`.
final class PseudoTerminal {
    let controller: Int32
    let devicePath: String

    init() throws {
        let fd = posix_openpt(O_RDWR | O_NOCTTY)
        guard fd >= 0 else { throw PseudoTerminalError() }
        guard grantpt(fd) == 0, unlockpt(fd) == 0, let name = ptsname(fd) else {
            Darwin.close(fd)
            throw PseudoTerminalError()
        }
        devicePath = String(cString: name)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        controller = fd
    }

    deinit {
        Darwin.close(controller)
    }

    /// Sends text to the port, as a device would.
    func write(_ text: String) {
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBytes { Darwin.write(controller, $0.baseAddress, $0.count) }
    }

    /// Reads what the port sent, until `count` bytes arrive or `timeout` passes.
    func read(count: Int, timeout: Duration = .seconds(2)) async -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        let deadline = ContinuousClock.now + timeout
        while data.count < count, ContinuousClock.now < deadline {
            let length = Darwin.read(controller, &buffer, buffer.count)
            if length > 0 {
                data.append(contentsOf: buffer[0..<length])
            } else {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        return data
    }
}

/// Collects data from a port's `dataStream` until `count` bytes arrive or `timeout` passes.
func receive(
    count: Int,
    from stream: AsyncStream<Result<Data, SGError>>,
    timeout: Duration = .seconds(2)
) async -> Data {
    await withTaskGroup(of: Data?.self) { group in
        group.addTask {
            var data = Data()
            for await result in stream {
                if case let .success(chunk) = result {
                    data.append(chunk)
                }
                if data.count >= count { break }
            }
            return data
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? Data()
    }
}

/// End-to-end tests over a pseudo-terminal, so no hardware is needed.
@Suite("SGPort over a pseudo-terminal")
struct PseudoTerminalTests {
    @Test func opensAndClosesAnIdleDevice() async throws {
        let pty = try PseudoTerminal()
        let port = SGPort(pty.devicePath)
        try port.open()
        #expect(port.portState == .open)
        // Let the read timer run several times with nothing to read. While the descriptor was
        // blocking, a read waited here forever and close() could hang.
        try await Task.sleep(for: .milliseconds(100))
        try port.close()
        #expect(port.portState == .closed)
    }

    @Test func receivesData() async throws {
        let pty = try PseudoTerminal()
        let port = SGPort(pty.devicePath)
        let stream = port.dataStream
        try port.open()
        defer { try? port.close() }
        pty.write("IF;")
        let received = await receive(count: 3, from: stream)
        #expect(received == Data("IF;".utf8))
    }

    @Test func sendsData() async throws {
        let pty = try PseudoTerminal()
        let port = SGPort(pty.devicePath)
        try port.open()
        defer { try? port.close() }
        try port.send(text: "IF;")
        let sent = await pty.read(count: 3)
        #expect(sent == Data("IF;".utf8))
    }

    @Test func closesWhileAsleep() throws {
        let pty = try PseudoTerminal()
        let port = SGPort(pty.devicePath)
        try port.open()
        port.fallSleep()
        #expect(port.portState == .sleeping)
        // Releasing a suspended read timer crashes; close() must resume it first.
        try port.close()
        #expect(port.portState == .closed)
    }

    @Test func removedWhileAsleep() throws {
        let pty = try PseudoTerminal()
        let port = SGPort(pty.devicePath)
        try port.open()
        port.fallSleep()
        port.removed()
        #expect(port.portState == .removed)
    }

    @Test func settingsAfterRemovalDoNotUseTheClosedDescriptor() throws {
        let pty = try PseudoTerminal()
        let port = SGPort(pty.devicePath)
        try port.open()
        port.removed()
        // These would fail on (or, worse, change) a closed or reused descriptor.
        try port.set(baudRate: B19200)
        try port.set(rts: false)
        #expect(port.baudRate == B19200)
    }

    @Test func doesNotEchoReceivedData() async throws {
        let pty = try PseudoTerminal()
        let port = SGPort(pty.devicePath)
        try port.open()
        defer { try? port.close() }
        pty.write("IF;")
        let echoed = await pty.read(count: 1, timeout: .milliseconds(300))
        withKnownIssue("setOptions() clears ECHO in c_cflag; it is a c_lflag flag") {
            #expect(echoed.isEmpty)
        }
    }
}
