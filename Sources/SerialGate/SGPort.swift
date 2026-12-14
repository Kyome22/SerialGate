import Combine
import Foundation
import os

public final class SGPort: Hashable, Identifiable, Sendable {
    private let protectedFileDescriptor = OSAllocatedUnfairLock<Int32>(initialState: .zero)
    private let protectedReadTimer = OSAllocatedUnfairLock<(any DispatchSourceTimer)?>(uncheckedState: nil)
    private let protectedName: OSAllocatedUnfairLock<String>
    private let protectedPortState = OSAllocatedUnfairLock<SGPortState>(initialState: .closed)
    private let protectedBaudRate = OSAllocatedUnfairLock<Int32>(initialState: B9600)
    private let protectedParity = OSAllocatedUnfairLock<SGParity>(initialState: .none)
    private let protectedStopBits = OSAllocatedUnfairLock<UInt32>(initialState: 1)
    // The port's settings before open() changed them; restored by close().
    private let protectedOriginalOptions = OSAllocatedUnfairLock<termios?>(uncheckedState: nil)
    // Requested states of the RTS and DTR modem control lines.
    // nil = leave the line as the system sets it on open (macOS asserts both).
    private let protectedRTS = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    private let protectedDTR = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    private let portStateSubject = PassthroughSubject<SGPortState, Never>()
    private let dataSubject = PassthroughSubject<Result<Data, SGError>, Never>()
    private let textSubject = PassthroughSubject<Result<String, SGError>, Never>()
    // Reads run on this serial queue so close() can wait for a read in progress to finish.
    private let readQueue = DispatchQueue(label: "SerialGate.SGPort.read")

    public var id: String { name }
    public var name: String { protectedName.withLock(\.self) }
    public var portState: SGPortState { protectedPortState.withLock(\.self) }
    public var baudRate: Int32 { protectedBaudRate.withLock(\.self) }
    public var parity: SGParity { protectedParity.withLock(\.self) }
    public var stopBits: UInt32 { protectedStopBits.withLock(\.self) }
    /// Requested RTS state: true = asserted, false = cleared,
    /// nil = not set by this port (left as the system set it on open).
    public var rts: Bool? { protectedRTS.withLock(\.self) }
    /// Requested DTR state: true = asserted, false = cleared,
    /// nil = not set by this port (left as the system set it on open).
    public var dtr: Bool? { protectedDTR.withLock(\.self) }

    public var portStateStream: AsyncStream<SGPortState> {
        AsyncStream { continuation in
            let cancellable = portStateSubject.sink { value in
                continuation.yield(value)
            }
            continuation.onTermination = { _ in
                cancellable.cancel()
            }
        }
    }

    public var dataStream: AsyncStream<Result<Data, SGError>> {
        AsyncStream { continuation in
            let cancellable = dataSubject.sink { value in
                continuation.yield(value)
            }
            continuation.onTermination = { _ in
                cancellable.cancel()
            }
        }
    }

    public var textStream: AsyncStream<Result<String, SGError>> {
        AsyncStream { continuation in
            let cancellable = textSubject.sink { value in
                continuation.yield(value)
            }
            continuation.onTermination = { _ in
                cancellable.cancel()
            }
        }
    }

    init(_ portName: String) {
        protectedName = .init(initialState: portName)
    }

    deinit {
        // A read in progress holds a strong reference to self, so none can be running here.
        // Don't wait for the read queue: the last reference may be released on it.
        try? close(waitForReader: false)
    }

    // MARK: Public Function
    public func open() throws {
        let name = protectedName.withLock(\.self)
        guard protectedPortState.withLock({ $0 == .closed }) else {
            throw SGError.failedToOpenPort(name)
        }
        // The descriptor stays non-blocking. With O_NONBLOCK cleared, read() (VMIN=1) blocks
        // until data arrives, so an idle device left a read stuck forever and could hang close().
        let fd = Darwin.open(name.cString(using: .ascii)!, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd != -1 else {
            throw SGError.failedToOpenPort(name)
        }

        // Remember the original settings so close() can put them back.
        var originalOptions = termios()
        if tcgetattr(fd, &originalOptions) != -1 {
            protectedOriginalOptions.withLockUnchecked { $0 = originalOptions }
        }

        // ★★★ Start Communication ★★★ //
        protectedFileDescriptor.withLock { [fd] in $0 = fd }
        do {
            try setOptions()
            // Set RTS/DTR as requested, right after configuring the port.
            // open() above may already have asserted them briefly; that can't be avoided.
            try applyModemControlLines()
        } catch {
            // Don't leak the descriptor when the port can't be configured.
            Darwin.close(fd)
            protectedFileDescriptor.withLock { $0 = -1 }
            throw error
        }
        let readTimer = DispatchSource.makeTimerSource(queue: readQueue)
        readTimer.schedule(
            deadline: DispatchTime.now(),
            repeating: DispatchTimeInterval.nanoseconds(Int(10 * NSEC_PER_MSEC)),
            leeway: DispatchTimeInterval.nanoseconds(Int(5 * NSEC_PER_MSEC))
        )
        readTimer.setEventHandler { [weak self] in
            self?.read()
        }
        readTimer.resume()
        protectedReadTimer.withLockUnchecked { $0 = readTimer }
        protectedPortState.withLock { $0 = .open }
        portStateSubject.send(.open)
    }

    /// Closes the port. The port is always closed when this returns, even if it throws:
    /// `failedToClosePort` means pending output couldn't be drained or the original
    /// settings couldn't be restored.
    public func close() throws {
        try close(waitForReader: true)
    }

    private func close(waitForReader: Bool) throws {
        let name = protectedName.withLock(\.self)
        guard protectedPortState.withLock({ [.open, .sleeping].contains($0) }) else {
            throw SGError.portIsNotOpen(name)
        }
        stopReading(waitForReader: waitForReader)
        let fileDescriptor = protectedFileDescriptor.withLock(\.self)
        // Wait for pending output, then put back the settings the port had before open().
        // Previously an all-zero termios was written here, which sets the speed to 0 and fails
        // on some drivers; when either step failed, close() threw with the descriptor still open
        // and the read timer gone, so the port could neither read nor be opened again.
        // HUPCL is kept so the modem control lines still drop when the descriptor is closed.
        var succeeded = tcdrain(fileDescriptor) != -1
        if var options = protectedOriginalOptions.withLockUnchecked({ $0 }) {
            options.c_cflag |= UInt(HUPCL)
            if tcsetattr(fileDescriptor, TCSANOW, &options) == -1 {
                succeeded = false
            }
        }
        if Darwin.close(fileDescriptor) == -1 {
            succeeded = false
        }
        protectedOriginalOptions.withLockUnchecked { $0 = nil }
        protectedFileDescriptor.withLock { $0 = -1 }
        protectedPortState.withLock { $0 = .closed }
        portStateSubject.send(.closed)
        guard succeeded else {
            throw SGError.failedToClosePort(name)
        }
    }

    public func send(data: Data) throws {
        let name = protectedName.withLock(\.self)
        guard protectedPortState.withLock({ $0 == .open }) else {
            throw SGError.portIsNotOpen(name)
        }
        let fileDescriptor = protectedFileDescriptor.withLock(\.self)
        // The descriptor is non-blocking, so write() may accept only part of the data, or fail
        // with EAGAIN while the output buffer is full. Keep writing until everything is sent.
        try data.withUnsafeBytes { bufferPointer in
            guard var pointer = bufferPointer.baseAddress else { return }
            var remaining = bufferPointer.count
            while remaining > 0 {
                let written = Darwin.write(fileDescriptor, pointer, remaining)
                if written > 0 {
                    pointer += written
                    remaining -= written
                } else if written == -1, errno == EAGAIN || errno == EINTR {
                    usleep(1_000)
                } else {
                    throw SGError.failedToWriteData(name)
                }
            }
        }
    }

    public func send(text: String, encoding: String.Encoding = .ascii) throws {
        guard let data = text.data(using: encoding) else {
            let name = protectedName.withLock(\.self)
            throw SGError.failedToEncodeData(name)
        }
        try send(data: data)
    }

    // MARK: Set Options
    private func setOptions() throws {
        let name = protectedName.withLock(\.self)
        let fileDescriptor = protectedFileDescriptor.withLock(\.self)
        guard fileDescriptor > 0 else { return }
        var options = termios()
        guard tcgetattr(fileDescriptor, &options) != -1 else {
            throw SGError.failedToSetOptions(name)
        }
        cfmakeraw(&options)
        options.updateC_CC(VMIN, v: 1)
        options.updateC_CC(VTIME, v: 2)

        // DataBits
        options.c_cflag &= ~UInt(CSIZE)
        options.c_cflag |= UInt(CS8)

        // StopBits
        if protectedStopBits.withLock({ $0 > 1 }) {
            options.c_cflag |= UInt(CSTOPB)
        } else {
            options.c_cflag &= ~UInt(CSTOPB)
        }

        // Parity
        switch protectedParity.withLock(\.self) {
        case .none:
            options.c_cflag &= ~UInt(PARENB)
        case .even:
            options.c_cflag |= UInt(PARENB)
            options.c_cflag &= ~UInt(PARODD)
        case .odd:
            options.c_cflag |= UInt(PARENB)
            options.c_cflag |= UInt(PARODD)
        }

        // EchoReceivedData
        options.c_cflag &= ~UInt(ECHO)
        // RTS CTS FlowControl
        options.c_cflag &= ~UInt(CRTSCTS)
        // DTR DSR FlowControl
        options.c_cflag &= ~UInt(CDTR_IFLOW | CDSR_OFLOW)
        // DCD OutputFlowControl
        options.c_cflag &= ~UInt(CCAR_OFLOW)

        options.c_cflag |= UInt(HUPCL)
        options.c_cflag |= UInt(CLOCAL)
        options.c_cflag |= UInt(CREAD)
        options.c_lflag &= ~UInt(ICANON | ISIG)

        let baudRate = protectedBaudRate.withLock(\.self)
        guard cfsetspeed(&options, speed_t(baudRate)) != -1,
              tcsetattr(fileDescriptor, TCSANOW, &options) != -1 else {
            throw SGError.failedToSetOptions(name)
        }
    }

    public func set(baudRate: Int32) throws {
        let previousBaudRate = protectedBaudRate.withLock(\.self)
        protectedBaudRate.withLock { $0 = baudRate }
        do {
            try setOptions()
        } catch {
            protectedBaudRate.withLock { $0 = previousBaudRate }
            throw error
        }
    }

    public func set(parity: SGParity) throws {
        let previousParity = protectedParity.withLock(\.self)
        protectedParity.withLock { $0 = parity }
        do {
            try setOptions()
        } catch {
            protectedParity.withLock { $0 = previousParity }
            throw error
        }
    }

    public func set(stopBits: UInt32) throws {
        let previousStopBits = protectedStopBits.withLock(\.self)
        protectedStopBits.withLock { $0 = stopBits }
        do {
            try setOptions()
        } catch {
            protectedStopBits.withLock { $0 = previousStopBits }
            throw error
        }
    }

    // MARK: Modem control lines

    /// Sets the RTS (Request To Send) line. May be called before `open()` (applied when the port
    /// opens) or while the port is open (applied at once). Many devices, such as radios, key a
    /// transmitter from RTS, so software talking to them often needs to clear it.
    public func set(rts: Bool) throws {
        let previous = protectedRTS.withLock(\.self)
        protectedRTS.withLock { $0 = rts }
        do {
            try applyModemControlLines()
        } catch {
            protectedRTS.withLock { $0 = previous }
            throw error
        }
    }

    /// Sets the DTR (Data Terminal Ready) line. May be called before `open()` (applied when the
    /// port opens) or while the port is open (applied at once). Many devices, such as radios, key
    /// a transmitter from DTR, so software talking to them often needs to clear it.
    public func set(dtr: Bool) throws {
        let previous = protectedDTR.withLock(\.self)
        protectedDTR.withLock { $0 = dtr }
        do {
            try applyModemControlLines()
        } catch {
            protectedDTR.withLock { $0 = previous }
            throw error
        }
    }

    // TIOCMBIS / TIOCMBIC from <sys/ttycom.h> are function-like macros (_IOW('t', 108/107, int)),
    // which Swift doesn't import, so their values are spelled out here.
    private static let ioctlSetModemBits: UInt = 0x8004_746C   // TIOCMBIS
    private static let ioctlClearModemBits: UInt = 0x8004_746B // TIOCMBIC

    /// Applies the requested RTS/DTR states. Does nothing if the port isn't open.
    private func applyModemControlLines() throws {
        let name = protectedName.withLock(\.self)
        let fileDescriptor = protectedFileDescriptor.withLock(\.self)
        guard fileDescriptor > 0 else { return }
        let lines: [(state: Bool?, bit: Int32)] = [
            (protectedRTS.withLock(\.self), TIOCM_RTS),
            (protectedDTR.withLock(\.self), TIOCM_DTR),
        ]
        for line in lines {
            guard let state = line.state else { continue }
            var bit = line.bit
            let request = state ? Self.ioctlSetModemBits : Self.ioctlClearModemBits
            guard ioctl(fileDescriptor, request, &bit) != -1 else {
                throw SGError.failedToSetModemControlLines(name)
            }
        }
    }

    // MARK: Internal Function
    func removed() {
        protectedReadTimer.withLockUnchecked {
            $0?.cancel()
            $0 = nil
        }
        // The device is gone, so draining or resetting the port usually fails. Close the
        // descriptor regardless so it isn't leaked, and forget it so later calls such as
        // set(baudRate:) or set(rts:) can't act on a closed (or reused) descriptor.
        // Skip all of this if the port was never opened (descriptor still 0 or -1).
        stopReading(waitForReader: true)

        let fileDescriptor = protectedFileDescriptor.withLock(\.self)
        if fileDescriptor > 0 {
            var options = termios()
            if tcdrain(fileDescriptor) != -1 {
                tcsetattr(fileDescriptor, TCSADRAIN, &options)
            }
            Darwin.close(fileDescriptor)
        }
        protectedFileDescriptor.withLock { $0 = -1 }
        protectedPortState.withLock { $0 = .removed }
        portStateSubject.send(.removed)
    }

    func fallSleep() {
        guard protectedPortState.withLock({ $0 == .open }) else { return }
        protectedReadTimer.withLockUnchecked { $0?.suspend() }
        protectedPortState.withLock { $0 = .sleeping }
    }

    func wakeUp() {
        guard protectedPortState.withLock({ $0 == .sleeping }) else { return }
        protectedReadTimer.withLockUnchecked { $0?.resume() }
        protectedPortState.withLock { $0 = .open }
    }

    // MARK: Private Function

    /// Stops the read timer and, if asked, waits for a read already running on `readQueue`
    /// to finish, so the descriptor is never closed while a read is using it.
    private func stopReading(waitForReader: Bool) {
        let isSleeping = protectedPortState.withLock { $0 == .sleeping }
        protectedReadTimer.withLockUnchecked {
            // A suspended dispatch source must be resumed before it is released, or it crashes.
            if isSleeping { $0?.resume() }
            $0?.cancel()
            $0 = nil
        }
        if waitForReader {
            readQueue.sync {}
        }
    }

    private func read(bufferSize: Int = 1024, encoding: String.Encoding = .ascii) {
        let name = protectedName.withLock(\.self)
        guard protectedPortState.withLock({ $0 == .open }) else {
            dataSubject.send(.failure(.portIsNotOpen(name)))
            textSubject.send(.failure(.portIsNotOpen(name)))
            return
        }
        var buffer = [UInt8](repeating: .zero, count: bufferSize)
        let fileDescriptor = protectedFileDescriptor.withLock(\.self)
        let readLength = Darwin.read(fileDescriptor, &buffer, buffer.count)
        guard readLength > 0 else { return }
        let data = Data(bytes: buffer, count: readLength)
        dataSubject.send(.success(data))
        guard let text = String(data: data, encoding: encoding) else {
            textSubject.send(.failure(.failedToEncodeText(name)))
            return
        }
        textSubject.send(.success(text))
    }

    // MARK: Equatable
    public static func == (lhs: SGPort, rhs: SGPort) -> Bool {
        lhs === rhs
    }

    // MARK: Hashable
    public func hash(into hasher: inout Hasher) {
        ObjectIdentifier(self).hash(into: &hasher)
    }
}
