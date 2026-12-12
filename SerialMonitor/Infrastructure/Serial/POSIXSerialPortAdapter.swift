import Darwin
import Foundation
import os
import SerialCore

typealias CustomBaudRateSetter = @Sendable (Int32, UInt64) -> Int32
typealias POSIXReadOperation = @Sendable (Int32, UnsafeMutableRawPointer, Int) -> Int

@_silgen_name("serial_monitor_set_custom_baud_rate")
private func serialMonitorSetCustomBaudRate(_ fileDescriptor: Int32, _ baudRate: UInt64) -> Int32

enum POSIXBaudRatePlan: Equatable {
    case standard
    case custom(UInt64)

    static func make(for baudRate: Int) -> Self? {
        guard baudRate > 0 else { return nil }
        if BaudRateCatalog.isStandard(baudRate) {
            return .standard
        }
        return .custom(UInt64(baudRate))
    }
}

/// 基于 POSIX/termios 的 P0 实现。它不依赖第三方库，生产采用与否由 P0 实机矩阵决定。
public actor POSIXSerialPortAdapter: SerialPorting {
    private let clock = ContinuousClock()
    private var fileDescriptor: Int32 = -1
    private var activePath: String?
    private var incomingContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var incomingStream: AsyncThrowingStream<Data, Error>?
    private var eventContinuation: AsyncStream<SerialConnectionEvent>.Continuation?
    private var eventStream: AsyncStream<SerialConnectionEvent>?
    private var reader: POSIXSerialReader?
    private var pendingCloseTask: Task<Void, Never>?
    private let setCustomBaudRate: CustomBaudRateSetter
    private let readOperation: POSIXReadOperation

    public init() {
        setCustomBaudRate = serialMonitorSetCustomBaudRate
        readOperation = { Darwin.read($0, $1, $2) }
    }

    init(
        setCustomBaudRate: @escaping CustomBaudRateSetter = serialMonitorSetCustomBaudRate,
        readOperation: @escaping POSIXReadOperation = { Darwin.read($0, $1, $2) }
    ) {
        self.setCustomBaudRate = setCustomBaudRate
        self.readOperation = readOperation
    }

    func activeFileDescriptorForTesting() -> Int32 {
        fileDescriptor
    }

    deinit {
        if let reader {
            reader.stopNonBlocking()
        } else if fileDescriptor >= 0 {
            _ = tcflush(fileDescriptor, TCIOFLUSH)
            Darwin.close(fileDescriptor)
        }
    }

    public func availablePorts() async -> [SerialPortDescriptor] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: "/dev") else { return [] }
        return names
            .filter { $0.hasPrefix("cu.") }
            .sorted()
            .map { SerialPortDescriptor(path: "/dev/\($0)") }
    }

    public func open(configuration: SerialConfiguration) async throws {
        if let pendingCloseTask {
            await pendingCloseTask.value
            self.pendingCloseTask = nil
        }

        guard fileDescriptor < 0 else {
            throw SerialError(
                category: .openFailed,
                operation: "open",
                path: configuration.path,
                message: "A serial port is already open"
            )
        }

        let descriptor = Darwin.open(configuration.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw SerialError.fromErrno(errno, operation: "open", path: configuration.path)
        }

        do {
            try configure(descriptor, with: configuration)
            // 端口关闭期间驱动仍会累积接收字节，且按当时的线路参数采样。open 后第一次
            // read 会把这些过期字节原样交上来，表现为会话首行乱码；这里直接丢弃。
            _ = tcflush(descriptor, TCIFLUSH)
        } catch {
            Darwin.close(descriptor)
            throw error
        }

        fileDescriptor = descriptor
        activePath = configuration.path
        makeStreams()
        startReader(descriptor: descriptor, path: configuration.path)
    }

    public func close() async {
        let activeReader = reader
        reader = nil
        let orphanDescriptor = activeReader == nil ? fileDescriptor : -1
        fileDescriptor = -1
        activePath = nil

        incomingContinuation?.finish()
        eventContinuation?.finish()
        incomingContinuation = nil
        eventContinuation = nil
        incomingStream = nil
        eventStream = nil

        if let activeReader {
            let closeTask = Task {
                await activeReader.stopAndClose()
            }
            pendingCloseTask = closeTask
            await closeTask.value
            if pendingCloseTask == closeTask {
                pendingCloseTask = nil
            }
        } else if orphanDescriptor >= 0 {
            _ = tcflush(orphanDescriptor, TCIOFLUSH)
            Darwin.close(orphanDescriptor)
        } else if let pendingCloseTask {
            await pendingCloseTask.value
        }
    }

    public func write(_ data: Data, deadline: ContinuousClock.Instant) async throws {
        guard fileDescriptor >= 0, let activeReader = reader, !activeReader.isStopped else {
            throw SerialError(category: .writeFailed, operation: "write", path: activePath, message: "Port is not open")
        }

        let expectedDescriptor = fileDescriptor
        var offset = 0
        while offset < data.count {
            try Task.checkCancellation()
            guard fileDescriptor == expectedDescriptor,
                  let currentReader = reader,
                  currentReader === activeReader,
                  !currentReader.isStopped else {
                throw SerialError(category: .writeFailed, operation: "write", path: activePath, message: "Port is not open")
            }
            guard clock.now < deadline else {
                throw SerialError(category: .timeout, operation: "write", path: activePath, message: "Write deadline expired")
            }

            let written = data.withUnsafeBytes { buffer in
                Darwin.write(expectedDescriptor, buffer.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }

            if written == -1, errno == EAGAIN || errno == EWOULDBLOCK {
                try await Task.sleep(for: .milliseconds(1))
                continue
            }
            throw SerialError.fromErrno(errno, operation: "write", path: activePath)
        }
    }

    public func incomingBytes() async -> AsyncThrowingStream<Data, Error> {
        incomingStream ?? AsyncThrowingStream { $0.finish() }
    }

    public func connectionEvents() async -> AsyncStream<SerialConnectionEvent> {
        eventStream ?? AsyncStream { $0.finish() }
    }

    private func makeStreams() {
        let incomingPair = AsyncThrowingStream<Data, Error>.makeStream()
        incomingStream = incomingPair.stream
        incomingContinuation = incomingPair.continuation

        let eventPair = AsyncStream<SerialConnectionEvent>.makeStream()
        eventStream = eventPair.stream
        eventContinuation = eventPair.continuation
    }

    private func startReader(descriptor: Int32, path: String) {
        guard let incomingContinuation, let eventContinuation else { return }
        let newReader = POSIXSerialReader(
            fileDescriptor: descriptor,
            path: path,
            incomingContinuation: incomingContinuation,
            eventContinuation: eventContinuation,
            readOperation: readOperation
        )
        reader = newReader
        newReader.start()
    }

    private func configure(_ descriptor: Int32, with configuration: SerialConfiguration) throws {
        guard let baudRatePlan = POSIXBaudRatePlan.make(for: configuration.baudRate),
              let speed = termiosBaudRate(configuration.baudRate, plan: baudRatePlan) else {
            throw SerialError(category: .configurationUnsupported, operation: "configure", path: configuration.path, message: "Unsupported baud rate \(configuration.baudRate)")
        }

        var options = termios()
        guard tcgetattr(descriptor, &options) == 0 else {
            throw SerialError.fromErrno(errno, operation: "configure", path: configuration.path)
        }
        cfmakeraw(&options)
        options.c_cflag &= ~tcflag_t(CSIZE)
        options.c_cflag |= dataBitsFlag(configuration.dataBits)

        switch configuration.parity {
        case .none:
            options.c_cflag &= ~tcflag_t(PARENB)
        case .even:
            options.c_cflag |= tcflag_t(PARENB)
            options.c_cflag &= ~tcflag_t(PARODD)
        case .odd:
            options.c_cflag |= tcflag_t(PARENB | PARODD)
        }

        if configuration.stopBits == .two {
            options.c_cflag |= tcflag_t(CSTOPB)
        } else {
            options.c_cflag &= ~tcflag_t(CSTOPB)
        }

        if configuration.flowControl == .hardware {
            options.c_cflag |= tcflag_t(CRTS_IFLOW | CCTS_OFLOW)
        } else {
            options.c_cflag &= ~tcflag_t(CRTS_IFLOW | CCTS_OFLOW)
        }

        guard cfsetispeed(&options, speed) == 0, cfsetospeed(&options, speed) == 0, tcsetattr(descriptor, TCSANOW, &options) == 0 else {
            throw SerialError.fromErrno(errno, operation: "configure", path: configuration.path)
        }

        if case .custom(let baudRate) = baudRatePlan, setCustomBaudRate(descriptor, baudRate) != 0 {
            throw SerialError(
                category: .configurationUnsupported,
                operation: "configure",
                path: configuration.path,
                message: "当前串口驱动不支持 \(BaudRateCatalog.label(for: configuration.baudRate)) bps"
            )
        }
    }

    private func dataBitsFlag(_ value: SerialConfiguration.DataBits) -> tcflag_t {
        switch value {
        case .five: return tcflag_t(CS5)
        case .six: return tcflag_t(CS6)
        case .seven: return tcflag_t(CS7)
        case .eight: return tcflag_t(CS8)
        }
    }

    private func termiosBaudRate(_ value: Int, plan: POSIXBaudRatePlan) -> speed_t? {
        if case .custom = plan {
            // A baseline speed is required before IOSSIOSPEED applies the final
            // arbitrary rate. Failure is surfaced instead of retaining B9600.
            return speed_t(B9600)
        }

        switch value {
        case 50: return speed_t(B50)
        case 75: return speed_t(B75)
        case 110: return speed_t(B110)
        case 134: return speed_t(B134)
        case 150: return speed_t(B150)
        case 200: return speed_t(B200)
        case 300: return speed_t(B300)
        case 600: return speed_t(B600)
        case 1_200: return speed_t(B1200)
        case 1_800: return speed_t(B1800)
        case 2_400: return speed_t(B2400)
        case 4_800: return speed_t(B4800)
        case 7_200: return speed_t(B7200)
        case 9_600: return speed_t(B9600)
        case 14_400: return speed_t(B14400)
        case 19_200: return speed_t(B19200)
        case 28_800: return speed_t(B28800)
        case 38_400: return speed_t(B38400)
        case 57_600: return speed_t(B57600)
        case 76_800: return speed_t(B76800)
        case 115_200: return speed_t(B115200)
        case 230_400: return speed_t(B230400)
        default: return nil
        }
    }
}

/// 在独立串行队列上以 `DispatchSourceRead` 事件驱动读取串口，避免阻塞 `POSIXSerialPortAdapter`
/// 的 Actor 执行器。
///
/// 描述符生命周期统一收口：读失败只会停止读取、标记失败（使发送端立即拒绝新写入）并取消读源，
/// **不会**在适配器尚未释放句柄前自行 `Darwin.close(fd)`；只有当 `close()`（或 `deinit`）显式请求
/// 关闭且读源已完全取消后，才执行一次 `tcflush` + `Darwin.close(fd)`，杜绝发送端写到已关闭或被系统
/// 复用的文件描述符。
private final class POSIXSerialReader: @unchecked Sendable {
    private static let maxBytesPerTurn = 32_768

    private let fileDescriptor: Int32
    private let path: String
    private let incomingContinuation: AsyncThrowingStream<Data, Error>.Continuation
    private let eventContinuation: AsyncStream<SerialConnectionEvent>.Continuation
    private let readOperation: POSIXReadOperation
    private let queue = DispatchQueue(label: "com.serialmonitor.posix-reader", qos: .userInitiated)
    private let source: DispatchSourceRead
    private let stopped = OSAllocatedUnfairLock(initialState: false)

    // 以下状态仅在串行 `queue` 上访问。
    private var readBuffer = [UInt8](repeating: 0, count: 4_096)
    private var isSuspended = false
    private var isSourceCancelRequested = false
    private var isSourceCancelled = false
    private var isCloseRequested = false
    private var isClosed = false
    private var keepAliveUntilClosed: POSIXSerialReader?
    private var closeContinuations: [CheckedContinuation<Void, Never>] = []

    var isStopped: Bool {
        stopped.withLock { $0 }
    }

    init(
        fileDescriptor: Int32,
        path: String,
        incomingContinuation: AsyncThrowingStream<Data, Error>.Continuation,
        eventContinuation: AsyncStream<SerialConnectionEvent>.Continuation,
        readOperation: @escaping POSIXReadOperation
    ) {
        self.fileDescriptor = fileDescriptor
        self.path = path
        self.incomingContinuation = incomingContinuation
        self.eventContinuation = eventContinuation
        self.readOperation = readOperation
        self.source = DispatchSource.makeReadSource(fileDescriptor: fileDescriptor, queue: queue)

        source.setEventHandler { [weak self] in
            self?.handleReadableOnQueue()
        }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            self.isSourceCancelled = true
            self.finalizeDescriptorCloseIfReadyOnQueue()
        }
    }

    func start() {
        source.resume()
    }

    func stopAndClose() async {
        markStopped()
        await withCheckedContinuation { continuation in
            queue.async {
                if self.isClosed {
                    continuation.resume()
                    return
                }
                self.isCloseRequested = true
                self.keepAliveUntilClosed = self
                self.closeContinuations.append(continuation)
                if self.isSourceCancelled {
                    self.finalizeDescriptorCloseIfReadyOnQueue()
                } else {
                    self.cancelSourceOnQueue()
                }
            }
        }
    }

    func stopNonBlocking() {
        markStopped()
        queue.async {
            guard !self.isClosed else { return }
            self.isCloseRequested = true
            self.keepAliveUntilClosed = self
            if self.isSourceCancelled {
                self.finalizeDescriptorCloseIfReadyOnQueue()
            } else {
                self.cancelSourceOnQueue()
            }
        }
    }

    private func markStopped() {
        stopped.withLock { $0 = true }
    }

    private func handleReadableOnQueue() {
        guard !isStopped, !isSourceCancelRequested else { return }

        var chunk = Data()
        var sawEOF = false

        while !isStopped, chunk.count < Self.maxBytesPerTurn {
            let count = readBuffer.withUnsafeMutableBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return 0 }
                return readOperation(fileDescriptor, base, pointer.count)
            }
            if count > 0 {
                chunk.append(contentsOf: readBuffer[0..<count])
                continue
            }
            if count == 0 {
                sawEOF = true
                break
            }
            let code = errno
            if code == EAGAIN || code == EWOULDBLOCK || code == EINTR {
                break
            }

            if !chunk.isEmpty {
                incomingContinuation.yield(chunk)
                chunk.removeAll(keepingCapacity: false)
            }
            if !isStopped {
                // 先标记停止，阻断并发发送端继续写入，再通知上层进入统一关闭路径。
                markStopped()
                let error = SerialError.fromErrno(code, operation: "read", path: path)
                if error.category == .deviceRemoved || error.category == .portNotFound {
                    eventContinuation.yield(.deviceRemoved)
                } else {
                    eventContinuation.yield(.driverError(error.message))
                }
                incomingContinuation.finish(throwing: error)
                cancelSourceOnQueue()
            }
            return
        }

        if !chunk.isEmpty {
            incomingContinuation.yield(chunk)
            return
        }

        if sawEOF, !isStopped {
            backoffOnQueue()
        }
    }

    private func backoffOnQueue() {
        guard !isSourceCancelRequested, !isSuspended else { return }
        isSuspended = true
        source.suspend()
        queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in
            guard let self, !self.isSourceCancelRequested, self.isSuspended else { return }
            self.isSuspended = false
            self.source.resume()
        }
    }

    private func cancelSourceOnQueue() {
        guard !isSourceCancelRequested else { return }
        isSourceCancelRequested = true
        if isSuspended {
            isSuspended = false
            source.resume()
        }
        source.cancel()
    }

    private func finalizeDescriptorCloseIfReadyOnQueue() {
        guard isSourceCancelled, isCloseRequested, !isClosed else { return }
        isClosed = true
        _ = tcflush(fileDescriptor, TCIOFLUSH)
        Darwin.close(fileDescriptor)
        let pending = closeContinuations
        closeContinuations.removeAll()
        keepAliveUntilClosed = nil
        for continuation in pending {
            continuation.resume()
        }
    }
}
