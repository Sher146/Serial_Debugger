import Foundation
import SerialCore

actor SessionCoordinator: SessionClient {
    private let serialPort: any SerialPorting
    private let recordStore: RecordStore
    private let logService: any LogServicing
    private let eventHub = SessionEventHub()
    private let txQueue = TXSendQueue()
    private let clock = ContinuousClock()
    private let writeTimeout: Duration
    private let portPollInterval: Duration
    /// 为 `nil` 时不做跨会话登记（单元测试各自持有独立串口）；App 传入共享租约簿，
    /// 保证两个窗口不会同时占用同一个设备。
    private let portLeases: SerialPortLeaseBook?
    private let leaseOwner = UUID()

    private var stateMachine = SessionStateMachine()
    private var leasedPath: String?
    private var ports: [SerialPortDescriptor] = []
    private var latestError: SessionError?
    private var connectionAttemptID = UUID()
    private var connectionIntentID = UUID()
    private var connectionOperationTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var connectionEventTask: Task<Void, Never>?
    private var txPumpTask: Task<Void, Never>?
    private var txPumpID = UUID()
    private var autoSendTask: Task<Void, Never>?
    private var portMonitorTask: Task<Void, Never>?
    private var autoSendID = UUID()
    private var autoSendStatus: AutoSendStatus = .inactive
    private var sendContinuations: [UUID: CheckedContinuation<SendResult, Never>] = [:]
    private var pendingRecordEvents: [CommunicationRecord] = []
    private var recordBatchTask: Task<Void, Never>?
    private var statusFlushTask: Task<Void, Never>?
    private var pendingLogStopTask: Task<Void, Never>?
    private var lastPublishedLogStatus: LogStatus = .inactive
    private let statusFlushInterval: Duration = .milliseconds(100)

    init(
        serialPort: any SerialPorting,
        recordStore: RecordStore = RecordStore(),
        logService: any LogServicing = NullLogService(),
        writeTimeout: Duration = .seconds(2),
        portPollInterval: Duration = .milliseconds(1_200),
        portLeases: SerialPortLeaseBook? = nil
    ) {
        self.serialPort = serialPort
        self.recordStore = recordStore
        self.logService = logService
        self.writeTimeout = writeTimeout
        self.portPollInterval = portPollInterval
        self.portLeases = portLeases
    }

    func subscribe() async -> AsyncStream<SessionEvent> {
        let statistics = await recordStore.statistics()
        let logStatus = await logService.currentStatus()
        return await eventHub.subscribe(initialEvents: [
            .portsChanged(ports),
            .stateChanged(stateMachine.state),
            .statisticsChanged(statistics),
            .logStatusChanged(logStatus),
            .autoSendStatusChanged(autoSendStatus),
            .latestErrorChanged(latestError)
        ])
    }

    func refreshPorts() async {
        ports = await serialPort.availablePorts()
        await eventHub.publish(.portsChanged(ports))
        startPortMonitoringIfNeeded()
    }

    private func startPortMonitoringIfNeeded() {
        guard portMonitorTask == nil else { return }
        portMonitorTask = Task { [weak self, portPollInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: portPollInterval)
                guard !Task.isCancelled else { return }
                await self?.pollPortsOnce()
            }
        }
    }

    private func pollPortsOnce() async {
        let latest = await serialPort.availablePorts()
        guard latest != ports else { return }
        ports = latest
        await eventHub.publish(.portsChanged(latest))
    }

    func connect(configuration: SerialConfiguration) async {
        let intent = invalidateConnectionIntent()
        await runConnectionOperation { coordinator in
            await coordinator.openConnection(configuration: configuration, intent: intent)
        }
    }

    private func invalidateConnectionIntent() -> UUID {
        connectionIntentID = UUID()
        connectionAttemptID = UUID()
        reconnectTask?.cancel()
        reconnectTask = nil
        return connectionIntentID
    }

    /// Lifecycle work is ordered across actor suspension points; cancelling an
    /// intent invalidates queued opens before they can acquire a port or publish.
    private func runConnectionOperation(
        _ operation: @escaping @Sendable (SessionCoordinator) async -> Void
    ) async {
        let previous = connectionOperationTask
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await operation(self)
        }
        connectionOperationTask = task
        await task.value
        if connectionOperationTask == task { connectionOperationTask = nil }
    }

    private func openConnection(configuration: SerialConfiguration, intent: UUID) async {
        guard connectionIntentID == intent else { return }
        await disconnectCurrentSession(publishDisconnected: false)
        await awaitPendingLogStop()
        if case .recording = await logService.currentStatus() {
            await stopLoggingSerialized()
        }
        await publishLogStatus(await logService.currentStatus(), force: false)
        guard connectionIntentID == intent else { return }

        if let portLeases {
            guard await portLeases.acquire(configuration.path, owner: leaseOwner) else {
                latestError = .serial(SerialError(
                    category: .openFailed,
                    operation: "open",
                    path: configuration.path,
                    message: "该端口已在另一个窗口中打开，请先断开那个窗口"
                ))
                await eventHub.publish(.latestErrorChanged(latestError))
                return
            }
            leasedPath = configuration.path
        }
        guard connectionIntentID == intent else {
            await releasePortLease()
            return
        }

        let attempt = UUID()
        connectionAttemptID = attempt
        latestError = nil
        await transition(to: .opening(configuration))
        await eventHub.publish(.latestErrorChanged(nil))
        guard connectionIntentID == intent else { return }

        do {
            try await serialPort.open(configuration: configuration)
            guard connectionIntentID == intent, connectionAttemptID == attempt else {
                await serialPort.close()
                return
            }
            await transition(to: .connected(configuration))
            guard connectionIntentID == intent else { return }
            startReceiveTasks(for: attempt)
        } catch {
            guard connectionAttemptID == attempt else { return }
            await finishFailedConnection(SessionError.map(error), attempt: attempt, intent: intent)
        }
    }

    func disconnect() async {
        _ = invalidateConnectionIntent()
        await runConnectionOperation { coordinator in
            await coordinator.disconnectCurrentSession(publishDisconnected: true)
        }
    }

    private func startReconnecting(configuration: SerialConfiguration, intent: UUID) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self, portPollInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: portPollInterval) } catch { return }
                guard !Task.isCancelled, let self else { return }
                await self.runConnectionOperation { coordinator in
                    await coordinator.reconnectIfAvailable(configuration: configuration, intent: intent)
                }
            }
        }
    }

    private func reconnectIfAvailable(configuration: SerialConfiguration, intent: UUID) async {
        guard connectionIntentID == intent, case .reconnecting = stateMachine.state else { return }
        let available = await serialPort.availablePorts()
        guard connectionIntentID == intent else { return }
        if ports != available {
            ports = available
            await eventHub.publish(.portsChanged(available))
        }
        guard connectionIntentID == intent, available.contains(where: { $0.path == configuration.path }) else { return }
        if let portLeases {
            guard await portLeases.acquire(configuration.path, owner: leaseOwner) else { return }
            leasedPath = configuration.path
        }
        guard connectionIntentID == intent else {
            await releasePortLease()
            return
        }
        let attempt = UUID()
        connectionAttemptID = attempt
        do {
            try await serialPort.open(configuration: configuration)
            guard connectionIntentID == intent, connectionAttemptID == attempt else {
                await serialPort.close()
                await releasePortLease()
                return
            }
            reconnectTask?.cancel()
            reconnectTask = nil
            latestError = nil
            await eventHub.publish(.latestErrorChanged(nil))
            await transition(to: .connected(configuration))
            guard connectionIntentID == intent else { return }
            startReceiveTasks(for: attempt)
        } catch {
            await serialPort.close()
            await releasePortLease()
            guard connectionIntentID == intent else { return }
            let error = SessionError.map(error)
            if case .serial(let serialError) = error,
               [.portNotFound, .deviceRemoved, .portBusy].contains(serialError.category) { return }
            reconnectTask?.cancel()
            reconnectTask = nil
            latestError = error
            await transition(to: .error(error))
            await eventHub.publish(.latestErrorChanged(error))
        }
    }

    func send(_ request: SendRequest) async {
        _ = await enqueueSend(request, waitForCompletion: false)
    }

    func startAutoSend(_ schedule: AutoSendSchedule) async {
        await stopAutoSend()
        guard case .connected = stateMachine.state else {
            latestError = .notConnected
            await eventHub.publish(.latestErrorChanged(latestError))
            return
        }
        let identifier = UUID()
        autoSendID = identifier
        autoSendStatus = .running(source: schedule.request.source, remainingCount: schedule.repetitionCount)
        await eventHub.publish(.autoSendStatusChanged(autoSendStatus))
        autoSendTask = Task { [weak self] in
            await self?.runAutoSend(schedule, identifier: identifier)
        }
    }

    func stopAutoSend() async {
        autoSendID = UUID()
        autoSendTask?.cancel()
        autoSendTask = nil
        guard autoSendStatus != .inactive else { return }
        autoSendStatus = .inactive
        await eventHub.publish(.autoSendStatusChanged(.inactive))
    }

    func startLogging(configuration: LogConfiguration) async {
        await awaitPendingLogStop()
        await logService.setBackgroundFailureHandler { [weak self] in
            await self?.refreshLogStatus()
        }
        await logService.start(configuration: configuration)
        await publishLogStatus(await logService.currentStatus(), force: true)
    }

    func stopLogging() async {
        await stopLoggingSerialized()
        await publishLogStatus(await logService.currentStatus(), force: true)
    }

    private func enqueueSend(_ request: SendRequest, waitForCompletion: Bool) async -> SendResult? {
        guard case .connected = stateMachine.state else {
            latestError = .notConnected
            await eventHub.publish(.latestErrorChanged(latestError))
            return .failed(.notConnected)
        }
        guard !request.payload.isEmpty else {
            latestError = .validation(.emptyPayload)
            await eventHub.publish(.latestErrorChanged(latestError))
            return .failed(.validation(.emptyPayload))
        }

        let record = CommunicationRecord(
            direction: .transmitted,
            rawBytes: request.payload,
            displayFormat: request.displayFormat,
            source: request.source,
            presetSnapshot: request.presetSnapshot,
            sendResult: .pending
        )
        await appendRecord(record)
        await txQueue.enqueue(QueuedSend(recordID: record.id, request: request))
        guard waitForCompletion else {
            startTXPumpIfNeeded()
            return nil
        }
        return await withCheckedContinuation { continuation in
            sendContinuations[record.id] = continuation
            startTXPumpIfNeeded()
        }
    }

    func clearRecords() async {
        await flushPendingRecordEvents()
        await recordStore.clear()
        await eventHub.publish(.statisticsChanged(await recordStore.statistics()))
    }

    func updateRecordLimits(maximumRecords: Int, maximumBytes: Int) async {
        await recordStore.updateLimits(maximumRecords: maximumRecords, maximumBytes: maximumBytes)
        await eventHub.publish(.statisticsChanged(await recordStore.statistics()))
    }

    func shutdown() async {
        statusFlushTask?.cancel()
        statusFlushTask = nil
        portMonitorTask?.cancel()
        portMonitorTask = nil
        await disconnect()
    }

    func currentState() -> SessionState { stateMachine.state }

    func portsSnapshot() -> [SerialPortDescriptor] { ports }

    func recordsSnapshot() async -> [CommunicationRecord] { await recordStore.allRecords() }

    func statisticsSnapshot() async -> RecordStatistics { await recordStore.statistics() }

    func currentAutoSendStatus() -> AutoSendStatus { autoSendStatus }

    func indexedRecords(afterSequence: UInt64? = nil) async -> [IndexedCommunicationRecord] {
        await recordStore.indexedRecords(afterSequence: afterSequence)
    }

    func latestSequence() async -> UInt64 {
        await recordStore.latestSequence()
    }

    func oldestSequence() async -> UInt64? {
        await recordStore.oldestSequence()
    }

    func addMarker(label: String) async -> RecordMarker {
        let marker = await recordStore.addMarker(label: label)
        await logService.appendMarker(marker)
        return marker
    }

    func latestMarker(matching label: String) async -> RecordMarker? {
        await recordStore.latestMarker(matching: label)
    }

    func allMarkers() async -> [RecordMarker] {
        await recordStore.allMarkers()
    }

    func currentLogFileInfo() async -> LogFileInfo? {
        await logService.currentFileInfo()
    }

    func currentLogStatus() async -> LogStatus {
        await logService.currentStatus()
    }

    func activeSubscriberCount() async -> Int {
        await eventHub.activeSubscriberCount()
    }

    func sendForMCP(_ request: SendRequest) async -> SendResult {
        await enqueueSend(request, waitForCompletion: true) ?? .failed(.unexpected("发送未返回结果"))
    }

    private func transition(to state: SessionState) async {
        guard stateMachine.transition(to: state) else { return }
        await eventHub.publish(.stateChanged(state))
    }

    private func startReceiveTasks(for attempt: UUID) {
        receiveTask?.cancel()
        connectionEventTask?.cancel()
        receiveTask = Task { [weak self, serialPort] in
            let stream = await serialPort.incomingBytes()
            do {
                for try await bytes in stream {
                    guard !Task.isCancelled else { return }
                    await self?.receive(bytes, attempt: attempt)
                }
            } catch {
                await self?.receiveFailed(error, attempt: attempt)
            }
        }
        connectionEventTask = Task { [weak self, serialPort] in
            let stream = await serialPort.connectionEvents()
            for await event in stream {
                guard !Task.isCancelled else { return }
                await self?.handleConnectionEvent(event, attempt: attempt)
            }
        }
    }

    private func receive(_ bytes: Data, attempt: UUID) async {
        guard connectionAttemptID == attempt, case .connected = stateMachine.state else { return }
        await appendRecord(CommunicationRecord(
            direction: .received,
            rawBytes: bytes,
            displayFormat: .ascii
        ))
    }

    private func receiveFailed(_ error: Error, attempt: UUID) async {
        guard !Task.isCancelled, connectionAttemptID == attempt else { return }
        await fail(SessionError.map(error), attempt: attempt)
    }

    private func handleConnectionEvent(_ event: SerialConnectionEvent, attempt: UUID) async {
        guard connectionAttemptID == attempt else { return }
        switch event {
        case .deviceRemoved:
            await fail(.serial(SerialError(category: .deviceRemoved, operation: "connection", message: "串口设备已断开")), attempt: attempt)
        case .driverError(let message):
            await fail(.unexpected(message), attempt: attempt)
        }
    }

    private func startTXPumpIfNeeded() {
        guard txPumpTask == nil else { return }
        let identifier = UUID()
        txPumpID = identifier
        txPumpTask = Task { [weak self] in
            await self?.drainTXQueue(identifier: identifier)
        }
    }

    private func drainTXQueue(identifier: UUID) async {
        defer { if txPumpID == identifier { txPumpTask = nil } }
        while !Task.isCancelled, txPumpID == identifier, let queued = await txQueue.dequeue() {
            guard case .connected = stateMachine.state else {
                await completeSend(queued.recordID, result: .failed(.notConnected))
                continue
            }
            let attempt = connectionAttemptID
            do {
                try await serialPort.write(queued.request.payload, deadline: clock.now.advanced(by: writeTimeout))
                await completeSend(queued.recordID, result: .sent)
            } catch {
                let sessionError = SessionError.map(error)
                await completeSend(queued.recordID, result: .failed(sessionError))
                await fail(sessionError, attempt: attempt)
                return
            }
        }
    }

    private func completeSend(_ recordID: UUID, result: SendResult) async {
        let continuation = sendContinuations.removeValue(forKey: recordID)
        if let record = await recordStore.updateSendResult(recordID: recordID, result: result) {
            await logService.append(record)
            await queueRecordEvent(record)
        }
        continuation?.resume(returning: result)
        scheduleStatusFlush()
    }

    private func resumePendingSendContinuations(with result: SendResult) {
        guard !sendContinuations.isEmpty else { return }
        let pending = Array(sendContinuations.values)
        sendContinuations.removeAll()
        for continuation in pending {
            continuation.resume(returning: result)
        }
    }

    private func appendRecord(_ record: CommunicationRecord) async {
        await recordStore.append(record)
        if record.direction == .received {
            await logService.append(record)
        }
        await queueRecordEvent(record)
        scheduleStatusFlush()
    }

    /// Coalesces the high-frequency statistics/log-status projections so a
    /// streaming device does not trigger one SwiftUI update per record.
    private func scheduleStatusFlush() {
        guard statusFlushTask == nil else { return }
        statusFlushTask = Task { [weak self, statusFlushInterval] in
            try? await Task.sleep(for: statusFlushInterval)
            await self?.flushStatus()
        }
    }

    private func flushStatus() async {
        statusFlushTask?.cancel()
        statusFlushTask = nil
        await eventHub.publish(.statisticsChanged(await recordStore.statistics()))
        await refreshLogStatus()
    }

    private func refreshLogStatus() async {
        await publishLogStatus(await logService.currentStatus(), force: false)
    }

    private func publishLogStatus(_ status: LogStatus, force: Bool) async {
        guard force || status != lastPublishedLogStatus else { return }
        lastPublishedLogStatus = status
        await eventHub.publish(.logStatusChanged(status))
    }

    private func stopLoggingSerialized() async {
        if let existing = pendingLogStopTask {
            await existing.value
            return
        }
        let logService = self.logService
        let task = Task {
            await logService.stop()
        }
        pendingLogStopTask = task
        await task.value
        if pendingLogStopTask == task {
            pendingLogStopTask = nil
        }
    }

    private func awaitPendingLogStop() async {
        if let existing = pendingLogStopTask {
            await existing.value
        }
    }

    private func queueRecordEvent(_ record: CommunicationRecord) async {
        pendingRecordEvents.append(record)
        guard recordBatchTask == nil else { return }
        recordBatchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(25))
            await self?.flushPendingRecordEvents()
        }
    }

    private func flushPendingRecordEvents() async {
        recordBatchTask?.cancel()
        recordBatchTask = nil
        guard !pendingRecordEvents.isEmpty else { return }
        let records = pendingRecordEvents
        pendingRecordEvents.removeAll(keepingCapacity: true)
        await eventHub.publish(.recordsAppended(records))
    }

    private func fail(_ error: SessionError, attempt: UUID) async {
        let intent = connectionIntentID
        await runConnectionOperation { coordinator in
            await coordinator.finishFailedConnection(error, attempt: attempt, intent: intent)
        }
    }

    private func finishFailedConnection(_ error: SessionError, attempt: UUID, intent: UUID) async {
        guard connectionIntentID == intent, connectionAttemptID == attempt else { return }
        let recoveryConfiguration: SerialConfiguration?
        if case .connected(let configuration) = stateMachine.state,
           case .serial(let serialError) = error,
           [.deviceRemoved, .portNotFound].contains(serialError.category) {
            recoveryConfiguration = configuration
        } else {
            recoveryConfiguration = nil
        }
        switch stateMachine.state {
        case .opening, .connected:
            break
        case .disconnected, .closing, .error, .reconnecting:
            return
        }
        connectionAttemptID = UUID()
        latestError = recoveryConfiguration == nil ? error : nil
        if let recoveryConfiguration {
            await transition(to: .reconnecting(recoveryConfiguration))
        } else {
            await transition(to: .error(error))
        }
        await eventHub.publish(.latestErrorChanged(latestError))
        recordBatchTask?.cancel()
        recordBatchTask = nil
        statusFlushTask?.cancel()
        statusFlushTask = nil
        receiveTask?.cancel()
        connectionEventTask?.cancel()
        txPumpTask?.cancel()
        txPumpTask = nil
        txPumpID = UUID()
        await stopAutoSend()
        let cancelled = await txQueue.cancelAll()
        for queued in cancelled {
            await completeSend(queued.recordID, result: .failed(error))
        }
        resumePendingSendContinuations(with: .failed(error))
        await serialPort.close()
        await releasePortLease()
        await flushPendingRecordEvents()
        await stopLoggingSerialized()
        await eventHub.publish(.statisticsChanged(await recordStore.statistics()))
        await publishLogStatus(await logService.currentStatus(), force: false)
        guard connectionIntentID == intent else { return }
        if let recoveryConfiguration {
            startReconnecting(configuration: recoveryConfiguration, intent: intent)
        }
    }

    private func disconnectCurrentSession(publishDisconnected: Bool) async {
        let wasActive: Bool
        switch stateMachine.state {
        case .disconnected: wasActive = false
        default: wasActive = true
        }
        recordBatchTask?.cancel()
        recordBatchTask = nil
        statusFlushTask?.cancel()
        statusFlushTask = nil
        receiveTask?.cancel()
        connectionEventTask?.cancel()
        txPumpTask?.cancel()
        txPumpTask = nil
        txPumpID = UUID()
        if wasActive { await transition(to: .closing) }
        await stopAutoSend()
        let cancelled = await txQueue.cancelAll()
        for queued in cancelled {
            await completeSend(queued.recordID, result: .failed(.cancelled))
        }
        resumePendingSendContinuations(with: .failed(.cancelled))
        await serialPort.close()
        await releasePortLease()
        if wasActive {
            await transition(to: .disconnected)
        } else if publishDisconnected {
            await eventHub.publish(.stateChanged(.disconnected))
        }
        await flushPendingRecordEvents()
        if wasActive || publishDisconnected {
            await stopLoggingSerialized()
        }
        await eventHub.publish(.statisticsChanged(await recordStore.statistics()))
        await publishLogStatus(await logService.currentStatus(), force: false)
    }

    private func releasePortLease() async {
        guard let portLeases, let leasedPath else { return }
        self.leasedPath = nil
        await portLeases.release(leasedPath, owner: leaseOwner)
    }

    private func runAutoSend(_ schedule: AutoSendSchedule, identifier: UUID) async {
        var remaining = schedule.repetitionCount
        while !Task.isCancelled, autoSendID == identifier {
            guard let result = await enqueueSend(schedule.request, waitForCompletion: true) else { return }
            guard autoSendID == identifier, !Task.isCancelled else { return }
            guard result == .sent else {
                await stopAutoSendIfCurrent(identifier)
                return
            }
            if let count = remaining {
                let nextCount = count - 1
                remaining = nextCount
                if nextCount == 0 {
                    await stopAutoSendIfCurrent(identifier)
                    return
                }
            }
            autoSendStatus = .running(source: schedule.request.source, remainingCount: remaining)
            await eventHub.publish(.autoSendStatusChanged(autoSendStatus))
            do {
                try await Task.sleep(for: schedule.interval)
            } catch {
                return
            }
        }
    }

    private func stopAutoSendIfCurrent(_ identifier: UUID) async {
        guard autoSendID == identifier else { return }
        autoSendTask = nil
        autoSendStatus = .inactive
        await eventHub.publish(.autoSendStatusChanged(.inactive))
    }
}
