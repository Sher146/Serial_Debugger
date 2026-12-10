import Darwin
import os
import XCTest
import SerialCore
@testable import SerialMonitor

final class SessionCoordinatorTests: XCTestCase {
    func testFiftyInterleavedSendsRemainFIFO() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))

        for value in 0..<50 {
            await coordinator.send(SendRequest(payload: Data([UInt8(value)]), displayFormat: .hex))
        }
        try await waitUntil { await serial.writes().count == 50 }
        let writes = await serial.writes()
        XCTAssertEqual(writes, (0..<50).map { Data([UInt8($0)]) })
    }

    func testDisconnectDuringOpeningCannotReconnectStaleAttempt() async throws {
        let serial = MockSerialPort()
        await serial.configure(openDelay: .milliseconds(80))
        let coordinator = SessionCoordinator(serialPort: serial)
        let task = Task { await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock")) }
        try await Task.sleep(for: .milliseconds(10))
        await coordinator.disconnect()
        _ = await task.value
        try await Task.sleep(for: .milliseconds(100))
        let state = await coordinator.currentState()
        XCTAssertEqual(state, .disconnected)
    }

    func testDeviceRemovalWaitsForOriginalPortAndResumesReceiving() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, portPollInterval: .milliseconds(20))
        let configuration = SerialConfiguration(path: "/dev/cu.mock")
        let otherPort = SerialPortDescriptor(path: "/dev/cu.other")
        await coordinator.connect(configuration: configuration)
        await serial.setPorts([otherPort])
        await serial.emitEvent(.deviceRemoved)
        try await waitUntil {
            if case .reconnecting = await coordinator.currentState() { return true }
            return false
        }
        try await Task.sleep(for: .milliseconds(80))
        let attemptsWhileMissing = await serial.openConfigurations()
        XCTAssertEqual(attemptsWhileMissing, [configuration], "Another available port must never replace the original")

        await serial.setPorts([otherPort, SerialPortDescriptor(path: configuration.path)])
        try await waitUntil { await coordinator.currentState() == .connected(configuration) }
        await serial.emitIncoming(Data("after-reconnect\n".utf8))
        try await waitUntil { await coordinator.recordsSnapshot().last?.rawBytes == Data("after-reconnect\n".utf8) }
        let allAttempts = await serial.openConfigurations()
        XCTAssertEqual(allAttempts, [configuration, configuration])
        await coordinator.shutdown()
    }

    func testCancellingReconnectPreventsOpeningWhenDeviceReturns() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, portPollInterval: .milliseconds(20))
        let configuration = SerialConfiguration(path: "/dev/cu.mock")
        await coordinator.connect(configuration: configuration)
        await serial.setPorts([])
        await serial.emitEvent(.deviceRemoved)
        try await waitUntil { await coordinator.currentState() == .reconnecting(configuration) }

        await coordinator.disconnect()
        await serial.setPorts([SerialPortDescriptor(path: configuration.path)])
        try await Task.sleep(for: .milliseconds(100))
        let state = await coordinator.currentState()
        let attempts = await serial.openConfigurations()
        XCTAssertEqual(state, .disconnected)
        XCTAssertEqual(attempts, [configuration])
        await coordinator.shutdown()
    }

    func testCancellingReconnectDuringOpenCannotPublishStaleConnection() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, portPollInterval: .milliseconds(20))
        let configuration = SerialConfiguration(path: "/dev/cu.mock")
        await coordinator.connect(configuration: configuration)
        await serial.setPorts([])
        await serial.emitEvent(.deviceRemoved)
        try await waitUntil { await coordinator.currentState() == .reconnecting(configuration) }

        await serial.configure(openDelay: .milliseconds(120))
        await serial.setPorts([SerialPortDescriptor(path: configuration.path)])
        try await waitUntil { await serial.openConfigurations().count == 2 }
        await coordinator.disconnect()
        try await Task.sleep(for: .milliseconds(60))
        let state = await coordinator.currentState()
        let attempts = await serial.openConfigurations()
        XCTAssertEqual(state, .disconnected)
        XCTAssertEqual(attempts.count, 2)
        await coordinator.shutdown()
    }

    func testSelectingAnotherPortCancelsRecoveryOfOriginalPort() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, portPollInterval: .milliseconds(20))
        let original = SerialConfiguration(path: "/dev/cu.mock")
        let replacement = SerialConfiguration(path: "/dev/cu.other", baudRate: 57_600)
        await coordinator.connect(configuration: original)
        await serial.setPorts([SerialPortDescriptor(path: replacement.path)])
        await serial.emitEvent(.deviceRemoved)
        try await waitUntil { await coordinator.currentState() == .reconnecting(original) }

        await coordinator.connect(configuration: replacement)
        await serial.setPorts([SerialPortDescriptor(path: original.path), SerialPortDescriptor(path: replacement.path)])
        try await Task.sleep(for: .milliseconds(80))
        let state = await coordinator.currentState()
        let attempts = await serial.openConfigurations()
        XCTAssertEqual(state, .connected(replacement))
        XCTAssertEqual(attempts, [original, replacement])
        await coordinator.shutdown()
    }

    func testReconnectWaitsUntilOtherWindowReleasesPortLease() async throws {
        let leases = SerialPortLeaseBook()
        let otherWindow = UUID()
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, portPollInterval: .milliseconds(20), portLeases: leases)
        let configuration = SerialConfiguration(path: "/dev/cu.mock")
        await coordinator.connect(configuration: configuration)
        await serial.setPorts([])
        await serial.emitEvent(.deviceRemoved)
        try await waitUntil { await coordinator.currentState() == .reconnecting(configuration) }
        try await waitUntil { await leases.acquire(configuration.path, owner: otherWindow) }

        await serial.setPorts([SerialPortDescriptor(path: configuration.path)])
        try await Task.sleep(for: .milliseconds(80))
        let attemptsWhileLeased = await serial.openConfigurations()
        XCTAssertEqual(attemptsWhileLeased, [configuration])
        await leases.release(configuration.path, owner: otherWindow)
        try await waitUntil { await coordinator.currentState() == .connected(configuration) }
        await coordinator.shutdown()
    }

    func testInitialPermissionFailureDoesNotStartAutomaticReconnect() async throws {
        let serial = MockSerialPort()
        await serial.configure(openError: SerialError(category: .permissionDenied, operation: "open", message: "denied"))
        let coordinator = SessionCoordinator(serialPort: serial, portPollInterval: .milliseconds(20))
        let configuration = SerialConfiguration(path: "/dev/cu.mock")
        await coordinator.connect(configuration: configuration)
        try await Task.sleep(for: .milliseconds(80))
        let attempts = await serial.openConfigurations()
        let state = await coordinator.currentState()
        XCTAssertEqual(attempts, [configuration])
        guard case .error = state else {
            await coordinator.shutdown()
            return XCTFail("Initial permission failure must remain an error, got \(state)")
        }
        await coordinator.shutdown()
    }

    func testIncomingBytesCreateReceivedRecordAndUpdateStatistics() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        await serial.emitIncoming(Data([0x52, 0x58]))

        try await waitUntil { await coordinator.recordsSnapshot().count == 1 }
        let records = await coordinator.recordsSnapshot()
        let statistics = await coordinator.statisticsSnapshot()
        XCTAssertEqual(records.first?.direction, .received)
        XCTAssertEqual(records.first?.rawBytes, Data([0x52, 0x58]))
        XCTAssertEqual(statistics.receivedByteCount, 2)
    }

    func testClearRecordsResetsTrafficCounters() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        await coordinator.send(SendRequest(payload: Data([0x01, 0x02]), displayFormat: .hex))
        try await waitUntil { await coordinator.recordsSnapshot().count == 1 }

        await coordinator.clearRecords()
        let statistics = await coordinator.statisticsSnapshot()
        XCTAssertEqual(statistics.recordCount, 0)
        XCTAssertEqual(statistics.storedByteCount, 0)
        XCTAssertEqual(statistics.transmittedByteCount, 0)
    }

    func testUpdatingRecordLimitsTrimsExistingRecordsAndPublishesStatistics() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        await serial.emitIncoming(Data([0x01]))
        await serial.emitIncoming(Data([0x02]))
        try await waitUntil { await coordinator.recordsSnapshot().count == 2 }

        await coordinator.updateRecordLimits(maximumRecords: 1, maximumBytes: 1024)

        let records = await coordinator.recordsSnapshot()
        let statistics = await coordinator.statisticsSnapshot()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.rawBytes, Data([0x02]))
        XCTAssertEqual(statistics.recordCount, 1)
    }

    func testEachSubscriberReceivesAnIndependentInitialSnapshot() async {
        let coordinator = SessionCoordinator(serialPort: MockSerialPort())
        var firstIterator = (await coordinator.subscribe()).makeAsyncIterator()
        var secondIterator = (await coordinator.subscribe()).makeAsyncIterator()

        let firstEvent = await firstIterator.next()
        let secondEvent = await secondIterator.next()
        XCTAssertEqual(firstEvent, .portsChanged([]))
        XCTAssertEqual(secondEvent, .portsChanged([]))
    }

    func testWriteTimeoutFailsSessionAndMarksRecord() async throws {
        let serial = MockSerialPort()
        await serial.configure(writeError: SerialError(category: .timeout, operation: "write", message: "deadline"))
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        await coordinator.send(SendRequest(payload: Data([0x01]), displayFormat: .hex))
        try await waitUntil {
            if case .error = await coordinator.currentState() { return true }
            return false
        }
        let records = await coordinator.recordsSnapshot()
        XCTAssertEqual(records.last?.sendResult, .failed(.serial(SerialError(category: .timeout, operation: "write", message: "deadline"))))

        await serial.configure()
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        let recoveredState = await coordinator.currentState()
        XCTAssertEqual(recoveredState, .connected(SerialConfiguration(path: "/dev/cu.mock")))
    }

    func testFiniteAutoSendWaitsForEachCompletionAndStops() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        let schedule = try AutoSendSchedule(
            request: SendRequest(payload: Data([0x41]), displayFormat: .ascii, source: .autoSend),
            intervalMilliseconds: 10,
            repetitionCount: 3
        )
        await coordinator.startAutoSend(schedule)

        try await waitUntil(timeout: .seconds(2)) { await serial.writes().count == 3 }
        try await waitUntil(timeout: .seconds(1)) { await coordinator.currentAutoSendStatus() == .inactive }
        let writes = await serial.writes()
        XCTAssertEqual(writes, [Data([0x41]), Data([0x41]), Data([0x41])])
    }

    func testCoordinatorLogsIncomingAndFinalizedOutgoingRecords() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-coordinator-log-\(UUID().uuidString)", isDirectory: true)
        let logger = FileLogService()
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, logService: logger)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        await coordinator.startLogging(configuration: LogConfiguration(directory: directory, fileNamePrefix: "session"))
        await coordinator.send(SendRequest(payload: Data([0x41]), displayFormat: .ascii))
        try await waitUntil { await serial.writes().count == 1 }
        try await waitUntil {
            let records = await coordinator.recordsSnapshot()
            return records.last?.sendResult == .sent
        }
        await coordinator.stopLogging()

        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].contains("\"direction\":\"TX\""))
        XCTAssertTrue(lines[0].contains("\"state\":\"sent\""))
    }

    func testBackgroundLogFlushFailurePublishesWithoutFurtherTraffic() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("serial-monitor-background-log-fail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let logger = FileLogService(write: { _, _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        let coordinator = SessionCoordinator(serialPort: MockSerialPort(), logService: logger)
        let configuration = SerialConfiguration(path: "/dev/cu.mock")
        await coordinator.connect(configuration: configuration)
        let stream = await coordinator.subscribe()
        let failurePublished = expectation(description: "Background log failure reaches session subscribers")
        let consumer = Task {
            for await event in stream {
                if case .logStatusChanged(.failed) = event {
                    failurePublished.fulfill()
                    return
                }
            }
        }
        defer { consumer.cancel() }

        await coordinator.startLogging(configuration: LogConfiguration(directory: directory))
        // Marker writes use the same buffer without scheduling a traffic-driven status flush.
        _ = await coordinator.addMarker(label: "before-device-goes-idle")
        await fulfillment(of: [failurePublished], timeout: 2)

        let logStatus = await logger.currentStatus()
        guard case .failed = logStatus else {
            await coordinator.shutdown()
            return XCTFail("Expected the buffered disk write to fail, got \(logStatus)")
        }
        let state = await coordinator.currentState()
        XCTAssertEqual(state, .connected(configuration), "Logging failures must leave the serial session connected")
        await coordinator.shutdown()
    }

    func testStartingPresetLoopReplacesEditorLoop() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        let editor = try AutoSendSchedule(
            request: SendRequest(payload: Data([0x41]), displayFormat: .hex, source: .autoSend),
            intervalMilliseconds: 1_000,
            repetitionCount: nil
        )
        await coordinator.startAutoSend(editor)
        try await waitUntil { await serial.writes().count == 1 }

        let preset = try AutoSendSchedule(
            request: SendRequest(payload: Data([0x42]), displayFormat: .hex, source: .preset),
            intervalMilliseconds: 10,
            repetitionCount: 1
        )
        await coordinator.startAutoSend(preset)

        try await waitUntil(timeout: .seconds(2)) { await coordinator.currentAutoSendStatus() == .inactive }
        try await waitUntil { await serial.writes().count == 2 }
        let writesAfterReplacement = await serial.writes()
        XCTAssertEqual(writesAfterReplacement.last, Data([0x42]))

        try await Task.sleep(for: .milliseconds(50))
        let settledWrites = await serial.writes()
        XCTAssertEqual(settledWrites.count, 2, "The replaced editor loop must not continue writing")
    }

    func testDisconnectStopsAutoSendLoop() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        let schedule = try AutoSendSchedule(
            request: SendRequest(payload: Data([0x41]), displayFormat: .hex, source: .autoSend),
            intervalMilliseconds: 10,
            repetitionCount: nil
        )
        await coordinator.startAutoSend(schedule)
        try await waitUntil { await serial.writes().count >= 2 }

        await coordinator.disconnect()

        try await waitUntil { await coordinator.currentAutoSendStatus() == .inactive }
        let frozen = await serial.writes().count
        try await Task.sleep(for: .milliseconds(80))
        let afterDisconnect = await serial.writes().count
        XCTAssertEqual(afterDisconnect, frozen)
    }

    func testWriteFailureStopsAutoSendAndEntersError() async throws {
        let serial = MockSerialPort()
        await serial.configure(writeError: SerialError(category: .writeFailed, operation: "write", message: "boom"))
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        let schedule = try AutoSendSchedule(
            request: SendRequest(payload: Data([0x41]), displayFormat: .hex, source: .autoSend),
            intervalMilliseconds: 10,
            repetitionCount: nil
        )
        await coordinator.startAutoSend(schedule)

        try await waitUntil {
            if case .error = await coordinator.currentState() { return true }
            return false
        }
        try await waitUntil { await coordinator.currentAutoSendStatus() == .inactive }
    }

    func testLoggingFailureIsIsolatedFromSession() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, logService: FailingLogService())
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        await coordinator.send(SendRequest(payload: Data([0x41]), displayFormat: .hex))
        try await waitUntil { await serial.writes().count == 1 }

        let isolatedState = await coordinator.currentState()
        XCTAssertEqual(isolatedState, .connected(SerialConfiguration(path: "/dev/cu.mock")))
        await serial.emitIncoming(Data([0x52]))
        try await waitUntil { await coordinator.recordsSnapshot().count == 2 }
    }

    func testShutdownStopsLoopAndDisconnects() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        let schedule = try AutoSendSchedule(
            request: SendRequest(payload: Data([0x41]), displayFormat: .hex, source: .autoSend),
            intervalMilliseconds: 10,
            repetitionCount: nil
        )
        await coordinator.startAutoSend(schedule)
        try await waitUntil { await serial.writes().count >= 1 }

        await coordinator.shutdown()

        let shutdownState = await coordinator.currentState()
        let shutdownAutoSend = await coordinator.currentAutoSendStatus()
        XCTAssertEqual(shutdownState, .disconnected)
        XCTAssertEqual(shutdownAutoSend, .inactive)
    }

    func testPortMonitorPublishesWhenPortsChange() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, portPollInterval: .milliseconds(20))
        await coordinator.refreshPorts()

        await serial.setPorts([SerialPortDescriptor(path: "/dev/cu.hotplugged")])

        try await waitUntil(timeout: .seconds(2)) {
            await coordinator.portsSnapshot().contains { $0.path == "/dev/cu.hotplugged" }
        }
        await coordinator.shutdown()
    }

    func testSecondSessionCannotLeaseAnAlreadyOpenPort() async throws {
        let leases = SerialPortLeaseBook()
        let configuration = SerialConfiguration(path: "/dev/cu.leased")
        let first = SessionCoordinator(serialPort: MockSerialPort(), portLeases: leases)
        let second = SessionCoordinator(serialPort: MockSerialPort(), portLeases: leases)

        await first.connect(configuration: configuration)
        let firstState = await first.currentState()
        XCTAssertEqual(firstState, .connected(configuration))

        await second.connect(configuration: configuration)
        let secondState = await second.currentState()
        XCTAssertEqual(secondState, .disconnected)

        await first.disconnect()
        await second.connect(configuration: configuration)
        let retriedState = await second.currentState()
        XCTAssertEqual(retriedState, .connected(configuration))
        await second.disconnect()
    }

    func testDisconnectStatePreemptsBackloggedRecordBatches() async throws {
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial)
        let stream = await coordinator.subscribe()
        var iterator = stream.makeAsyncIterator()

        // 排空初始快照（6 个初始事件）。
        for _ in 0..<6 {
            _ = await iterator.next()
        }

        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mock"))
        // 排空 opening / latestErrorChanged(nil) / connected。
        var sawConnected = false
        for _ in 0..<5 {
            if case .stateChanged(.connected) = await iterator.next() {
                sawConnected = true
                break
            }
        }
        XCTAssertTrue(sawConnected)

        // 消费端暂停拉取期间，连续注入多批记录制造积压。
        for batch in 0..<4 {
            for item in 0..<10 {
                await serial.emitIncoming(Data([UInt8(batch), UInt8(item)]))
            }
            try await Task.sleep(for: .milliseconds(35))
        }
        try await waitUntil { await coordinator.recordsSnapshot().count == 40 }

        await coordinator.disconnect()

        // 断开控制状态必须优先于积压的数据批次到达。
        let firstAfterDisconnect = await iterator.next()
        let secondAfterDisconnect = await iterator.next()
        XCTAssertEqual(firstAfterDisconnect, .stateChanged(.closing))
        XCTAssertEqual(secondAfterDisconnect, .stateChanged(.disconnected))

        // 所有积压的记录批次被合并成单次 .recordsAppended。
        let coalescedBatch = await iterator.next()
        if case .recordsAppended(let records) = coalescedBatch {
            XCTAssertEqual(records.count, 40)
        } else {
            XCTFail("Expected coalesced .recordsAppended after disconnect states, got \(String(describing: coalescedBatch))")
        }
    }

    func testDisconnectDuringContinuousPTYFloodCompletesPromptly() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter()
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        let masterFlags = fcntl(terminal.master, F_GETFL)
        _ = fcntl(terminal.master, F_SETFL, masterFlags | O_NONBLOCK)

        let coordinator = SessionCoordinator(serialPort: adapter)
        await coordinator.connect(configuration: SerialConfiguration(path: terminal.slavePath, baudRate: 115_200))

        let stopFlood = OSAllocatedUnfairLock(initialState: false)
        let masterFD = terminal.master
        let floodTask = Task.detached(priority: .userInitiated) {
            let payload = Data("FRAME 0123456789ABCDEF\r\n".utf8)
            while !stopFlood.withLock({ $0 }) {
                let written = payload.withUnsafeBytes { Darwin.write(masterFD, $0.baseAddress, payload.count) }
                if written <= 0 {
                    usleep(100)
                }
            }
        }
        defer { stopFlood.withLock { $0 = true } }

        try await waitUntil(timeout: .seconds(2)) {
            await coordinator.statisticsSnapshot().receivedByteCount > 0
        }

        let clock = ContinuousClock()
        let startedAt = clock.now
        await coordinator.disconnect()
        let elapsed = startedAt.duration(to: clock.now)

        stopFlood.withLock { $0 = true }
        await floodTask.value

        let state = await coordinator.currentState()
        XCTAssertEqual(state, .disconnected)
        XCTAssertLessThan(elapsed, .milliseconds(500), "Expected coordinator.disconnect() during PTY flood to complete promptly, took \(elapsed)")
    }

    private func waitUntil(
        timeout: Duration = .seconds(1),
        condition: @escaping @Sendable () async -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition")
    }
}

private actor FailingLogService: LogServicing {
    func start(configuration: LogConfiguration) async {}
    func append(_ record: CommunicationRecord) async {}
    func stop() async {}
    func flushAndClose() async {}
    func currentStatus() async -> LogStatus { .failed("disk full") }
}
