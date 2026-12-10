import Combine
import XCTest
import SerialCore
@testable import SerialMonitor

@MainActor
final class SessionViewModelTests: XCTestCase {
    func testSettingsDraftDoesNotChangeLivePreferencesUntilApplied() {
        let defaults = InMemoryKeyValueStore()
        let store = PreferencesStore(defaults: defaults, key: "preferences")
        let viewModel = SessionViewModel(client: SessionClientStub(), preferencesStore: store)
        var draft = viewModel.settingsDraft()
        draft.appearance = .dark
        draft.maximumRecords = 10_000

        XCTAssertEqual(viewModel.appearance, .system)
        XCTAssertEqual(store.load().appearance, .system)
        XCTAssertEqual(store.load().maximumRecords, RecordStore.defaultMaximumRecords)

        viewModel.applySettings(draft)

        XCTAssertEqual(viewModel.appearance, .dark)
        XCTAssertEqual(viewModel.maximumRecords, 10_000)
        XCTAssertEqual(store.load().appearance, .dark)
        XCTAssertEqual(store.load().maximumRecords, 10_000)
    }

    func testDefaultSettingsRequireApplyBeforeTheyAffectTheModel() {
        let defaults = InMemoryKeyValueStore()
        let store = PreferencesStore(defaults: defaults, key: "preferences")
        var persisted = AppPreferences()
        persisted.appearance = .dark
        persisted.fontScale = .xLarge
        store.save(persisted)
        let viewModel = SessionViewModel(client: SessionClientStub(), preferencesStore: store)
        let defaultDraft = AppPreferences()

        XCTAssertEqual(viewModel.appearance, .dark)
        XCTAssertEqual(viewModel.fontScale, .xLarge)

        viewModel.applySettings(defaultDraft)

        XCTAssertEqual(viewModel.appearance, .system)
        XCTAssertEqual(viewModel.fontScale, .standard)
        XCTAssertEqual(store.load().appearance, .system)
    }

    func testSettingsApplyPersistsAndClearsLogDirectoryAndBookmark() {
        let (store, presets) = makeStores()
        let viewModel = SessionViewModel(client: SessionClientStub(), preferencesStore: store, presetStore: presets)
        let bookmark = Data([0x01, 0x02, 0x03])

        var draft = viewModel.settingsDraft()
        draft.logDirectoryPath = "/tmp/serial-logs"
        draft.logDirectoryBookmark = bookmark
        XCTAssertNil(store.load().logDirectoryPath)
        XCTAssertNil(store.load().logDirectoryBookmark)

        viewModel.applySettings(draft)
        XCTAssertEqual(store.load().logDirectoryPath, "/tmp/serial-logs")
        XCTAssertEqual(store.load().logDirectoryBookmark, bookmark)
        XCTAssertEqual(viewModel.logDirectoryDescription(for: viewModel.settingsDraft()), "/tmp/serial-logs")

        // Updating unrelated live settings must preserve the stored log directory and bookmark.
        viewModel.receiveFormat = .hex
        XCTAssertEqual(store.load().logDirectoryPath, "/tmp/serial-logs")
        XCTAssertEqual(store.load().logDirectoryBookmark, bookmark)

        var cleared = viewModel.settingsDraft()
        cleared.logDirectoryPath = nil
        cleared.logDirectoryBookmark = nil
        viewModel.applySettings(cleared)
        XCTAssertNil(store.load().logDirectoryPath)
        XCTAssertNil(store.load().logDirectoryBookmark)
        XCTAssertEqual(viewModel.logDirectoryDescription(for: viewModel.settingsDraft()), "尚未选择（开始记录时询问）")
    }

    func testEventProjectionSelectsFirstPortAndUpdatesStatistics() {
        let viewModel = SessionViewModel(client: SessionClientStub())
        let port = SerialPortDescriptor(path: "/dev/cu.mock")
        viewModel.consume(.portsChanged([port]))
        viewModel.consume(.statisticsChanged(RecordStatistics(
            recordCount: 2,
            storedByteCount: 12,
            receivedByteCount: 8,
            transmittedByteCount: 4,
            truncationCount: 0,
            lastTruncatedAt: nil
        )))

        XCTAssertEqual(viewModel.configuration.path, port.path)
        XCTAssertEqual(viewModel.statistics?.receivedByteCount, 8)
    }

    func testMissingSelectedPortIsPreservedAcrossPortListUpdates() {
        let (preferences, presets) = makeStores()
        let viewModel = SessionViewModel(client: SessionClientStub(), preferencesStore: preferences, presetStore: presets)
        let original = SerialPortDescriptor(path: "/dev/cu.original", displayName: "Original device")
        let other = SerialPortDescriptor(path: "/dev/cu.other")
        viewModel.consume(.portsChanged([original, other]))
        viewModel.selectPort(original.path)
        viewModel.consume(.portsChanged([other]))
        XCTAssertEqual(viewModel.configuration.path, original.path)
        XCTAssertEqual(viewModel.selectedPortName, original.displayName)
        XCTAssertTrue(viewModel.isSelectedPortUnavailable)
        viewModel.consume(.portsChanged([]))
        XCTAssertEqual(viewModel.configuration.path, original.path)
        viewModel.consume(.portsChanged([other, original]))
        XCTAssertEqual(viewModel.configuration.path, original.path)
        XCTAssertFalse(viewModel.isSelectedPortUnavailable)
    }

    func testSelectingPortWhileReconnectingCancelsBeforeApplyingSelection() async {
        let (preferences, presets) = makeStores()
        let client = RecordingSessionClient()
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)
        let original = SerialConfiguration(path: "/dev/cu.original")
        viewModel.consume(.stateChanged(.reconnecting(original)))
        XCTAssertTrue(viewModel.isReconnecting)
        XCTAssertEqual(viewModel.statusTitle, L10n.waitingForDevice)

        viewModel.selectPort("/dev/cu.other")
        await eventually { await client.disconnectCount == 1 }
        viewModel.consume(.stateChanged(.disconnected))
        XCTAssertEqual(viewModel.configuration.path, "/dev/cu.other")
        XCTAssertFalse(viewModel.isReconnecting)
    }

    func testPausedDisplayBuffersRecordsUntilResume() {
        let viewModel = SessionViewModel(client: SessionClientStub())
        let first = CommunicationRecord(direction: .received, rawBytes: Data([0x01]), displayFormat: .hex)
        let second = CommunicationRecord(direction: .received, rawBytes: Data([0x02]), displayFormat: .hex)
        viewModel.consume(.recordsAppended([first]))
        viewModel.togglePause()
        viewModel.consume(.recordsAppended([second]))

        XCTAssertEqual(viewModel.visibleRecords.map(\.id), [first.id])
        viewModel.togglePause()
        XCTAssertEqual(viewModel.visibleRecords.map(\.id), [first.id, second.id])
    }

    func testHexDisplayUsesRawUTF8Bytes() {
        let viewModel = SessionViewModel(client: SessionClientStub())
        let record = CommunicationRecord(direction: .received, rawBytes: Data("é".utf8), displayFormat: .ascii)
        viewModel.receiveFormat = .hex
        viewModel.consume(.recordsAppended([record]))

        XCTAssertEqual(RecordFormatter.string(for: viewModel.visibleRecords[0], format: viewModel.receiveFormat), "C3 A9")
    }

    func testConnectionStateLocksParametersAndSendRequiresValidConnectedPayload() {
        let viewModel = SessionViewModel(client: SessionClientStub())
        viewModel.sendText = "0"
        viewModel.sendFormat = .hex
        viewModel.validateSendText()
        XCTAssertFalse(viewModel.canSend)
        XCTAssertNotNil(viewModel.sendValidationError)

        viewModel.consume(.stateChanged(.opening(SerialConfiguration(path: "/dev/cu.mock"))))
        XCTAssertTrue(viewModel.isConfigurationLocked)
        viewModel.consume(.stateChanged(.connected(SerialConfiguration(path: "/dev/cu.mock"))))
        viewModel.sendText = "0A"
        viewModel.validateSendText()

        XCTAssertTrue(viewModel.isConfigurationLocked)
        XCTAssertTrue(viewModel.canSend)
    }

    func testSavePresetValidatesAndPersistsLocally() {
        let (preferences, presets) = makeStores()
        let viewModel = SessionViewModel(client: SessionClientStub(), preferencesStore: preferences, presetStore: presets)

        XCTAssertNil(viewModel.savePreset(name: "  复位  ", content: "AT+RST", format: .ascii, lineEnding: .crlf))
        XCTAssertEqual(viewModel.presets.count, 1)
        XCTAssertEqual(viewModel.presets.first?.name, "复位")
        XCTAssertEqual(presets.load().first?.name, "复位")
    }

    func testSavePresetRejectsEmptyDuplicateAndInvalidHex() {
        let (preferences, presets) = makeStores()
        let viewModel = SessionViewModel(client: SessionClientStub(), preferencesStore: preferences, presetStore: presets)

        XCTAssertNil(viewModel.savePreset(name: "A", content: "01", format: .hex, lineEnding: .none))
        XCTAssertNotNil(viewModel.savePreset(name: "  ", content: "01", format: .hex, lineEnding: .none))
        XCTAssertNotNil(viewModel.savePreset(name: "a", content: "02", format: .hex, lineEnding: .none))
        XCTAssertNotNil(viewModel.savePreset(name: "B", content: "ZZ", format: .hex, lineEnding: .none))
        XCTAssertEqual(viewModel.presets.count, 1)
    }

    func testDeletePresetStopsAnyActivePresetLoop() async {
        let client = RecordingSessionClient()
        let (preferences, presets) = makeStores()
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)
        _ = viewModel.savePreset(name: "P", content: "41", format: .hex, lineEnding: .none)

        viewModel.startPresetAutoSend(viewModel.presets[0])
        await eventually { await client.autoSendSchedules.count == 1 }

        viewModel.deletePreset(viewModel.presets[0])

        await eventually { await client.stopAutoSendCount >= 1 }
        XCTAssertTrue(viewModel.presets.isEmpty)
    }

    func testEditorAutoSendBuildsScheduleWithParsedRepetition() async {
        let client = RecordingSessionClient()
        let (preferences, presets) = makeStores()
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)
        viewModel.sendText = "41"
        viewModel.sendFormat = .hex
        viewModel.autoIntervalMilliseconds = 250
        viewModel.autoRepetitionCountText = "5"

        viewModel.startEditorAutoSend()

        await eventually { await client.autoSendSchedules.count == 1 }
        let schedule = await client.autoSendSchedules.first
        XCTAssertEqual(schedule?.repetitionCount, 5)
        XCTAssertEqual(schedule?.interval, .milliseconds(250))
        XCTAssertEqual(schedule?.request.source, .autoSend)
        XCTAssertNil(viewModel.sendValidationError)
    }

    func testEditorAutoSendRejectsInvalidIntervalAndCount() async {
        let client = RecordingSessionClient()
        let (preferences, presets) = makeStores()
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)
        viewModel.sendText = "41"
        viewModel.sendFormat = .hex

        viewModel.autoIntervalMilliseconds = 5
        viewModel.startEditorAutoSend()
        XCTAssertEqual(viewModel.sendValidationError, .invalidInterval)

        viewModel.autoIntervalMilliseconds = 100
        viewModel.autoRepetitionCountText = "0"
        viewModel.startEditorAutoSend()
        XCTAssertEqual(viewModel.sendValidationError, .invalidSetting("发送次数必须大于 0"))

        let schedules = await client.autoSendSchedules
        XCTAssertTrue(schedules.isEmpty)
    }

    func testPresetAutoSendUsesPresetSnapshotAsSource() async {
        let client = RecordingSessionClient()
        let (preferences, presets) = makeStores()
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)
        _ = viewModel.savePreset(name: "P", content: "41", format: .hex, lineEnding: .none)
        let preset = viewModel.presets[0]

        viewModel.startPresetAutoSend(preset)

        await eventually { await client.autoSendSchedules.count == 1 }
        let schedule = await client.autoSendSchedules.first
        XCTAssertEqual(schedule?.request.source, .preset)
        XCTAssertEqual(schedule?.request.presetSnapshot, preset)
        XCTAssertEqual(schedule?.request.payload, Data([0x41]))
    }

    func testCanSendRequiresConnectedSession() {
        let viewModel = SessionViewModel(client: SessionClientStub())
        viewModel.sendText = "41"
        viewModel.sendFormat = .hex

        XCTAssertFalse(viewModel.canSend)
        viewModel.consume(.stateChanged(.connected(SerialConfiguration(path: "/dev/cu.mock"))))
        XCTAssertTrue(viewModel.canSend)
    }

    func testToggleLoggingStartsThenStopsWithStoredDirectory() async {
        let client = RecordingSessionClient()
        let (preferences, presets) = makeStores()
        var stored = preferences.load()
        stored.logDirectoryPath = NSTemporaryDirectory()
        stored.logFileFormat = .txt
        preferences.save(stored)
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)
        viewModel.configuration.path = "/dev/cu.usbserial-1410"

        viewModel.toggleLogging()
        await eventually { await client.logConfigurations.count == 1 }
        let logConfig = await client.logConfigurations.first
        XCTAssertEqual(logConfig?.fileNamePrefix, "serial-monitor")
        XCTAssertEqual(logConfig?.portName, "cu.usbserial-1410")
        XCTAssertEqual(logConfig?.fileFormat, .txt)

        viewModel.consume(.logStatusChanged(.recording))
        viewModel.toggleLogging()
        await eventually { await client.stopLoggingCount == 1 }
    }

    func testAutoStartLoggingOnConnectUsesStoredDirectory() async {
        let client = RecordingSessionClient()
        let (preferences, presets) = makeStores()
        var stored = preferences.load()
        stored.autoStartLogging = true
        stored.logDirectoryPath = NSTemporaryDirectory()
        preferences.save(stored)
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)

        viewModel.consume(.stateChanged(.connected(SerialConfiguration(path: "/dev/cu.mock"))))

        await eventually { await client.logConfigurations.count == 1 }
    }

    func testAutoStartLoggingWithoutDirectorySurfacesValidationError() async {
        let client = RecordingSessionClient()
        let (preferences, presets) = makeStores()
        var stored = preferences.load()
        stored.autoStartLogging = true
        stored.logDirectoryPath = nil
        preferences.save(stored)
        let viewModel = SessionViewModel(client: client, preferencesStore: preferences, presetStore: presets)

        viewModel.consume(.stateChanged(.connected(SerialConfiguration(path: "/dev/cu.mock"))))

        await eventually { viewModel.latestError != nil }
        XCTAssertEqual(viewModel.latestError, .validation(.invalidSetting("已开启自动记录，请先在设置中选择日志目录")))
        let configurations = await client.logConfigurations
        XCTAssertTrue(configurations.isEmpty)
    }

    private func makeStores() -> (PreferencesStore, PresetStore) {
        let defaults = InMemoryKeyValueStore()
        return (
            PreferencesStore(defaults: defaults, key: "preferences"),
            PresetStore(defaults: defaults, key: "presets")
        )
    }

    func testWindowRegistryKeepsLastActiveWindowAndFallsBackOnClose() {
        let registry = SessionWindowRegistry()
        let first = SessionViewModel(
            client: SessionClientStub(),
            preferencesStore: PreferencesStore(defaults: InMemoryKeyValueStore(), key: "first")
        )
        let second = SessionViewModel(
            client: SessionClientStub(),
            preferencesStore: PreferencesStore(defaults: InMemoryKeyValueStore(), key: "second")
        )

        registry.register(first)
        XCTAssertTrue(registry.activeModel === first)

        registry.activate(second)
        XCTAssertTrue(registry.activeModel === second)

        registry.unregister(second)
        XCTAssertTrue(registry.activeModel === first)

        registry.unregister(first)
        XCTAssertNil(registry.activeModel)
    }

    func testConsoleSearchStateLifecycleAndStatusText() {
        let viewModel = SessionViewModel(client: SessionClientStub())
        XCTAssertFalse(viewModel.isSearchPresented)
        XCTAssertEqual(viewModel.searchStatusText, "")
        XCTAssertFalse(viewModel.canNavigateSearch)

        viewModel.presentSearch(initialQuery: "FIRST")
        XCTAssertTrue(viewModel.isSearchPresented)
        XCTAssertEqual(viewModel.searchQuery, "FIRST")
        XCTAssertEqual(viewModel.searchFocusRequestID, 1)
        XCTAssertEqual(viewModel.searchStatusText, "无结果")
        XCTAssertFalse(viewModel.canNavigateSearch)

        viewModel.updateSearchSnapshot(ConsoleSearchSnapshot(matchCount: 5, currentIndex: 1, isTruncated: false, errorMessage: nil))
        XCTAssertEqual(viewModel.searchStatusText, "2 / 5")
        XCTAssertTrue(viewModel.canNavigateSearch)

        let beforeNavID = viewModel.searchNavigationRequest.id
        viewModel.findNext()
        XCTAssertEqual(viewModel.searchNavigationRequest.id, beforeNavID + 1)
        XCTAssertEqual(viewModel.searchNavigationRequest.direction, .next)

        viewModel.findPrevious()
        XCTAssertEqual(viewModel.searchNavigationRequest.id, beforeNavID + 2)
        XCTAssertEqual(viewModel.searchNavigationRequest.direction, .previous)

        viewModel.updateSearchSnapshot(ConsoleSearchSnapshot(matchCount: 10_000, currentIndex: 0, isTruncated: true, errorMessage: nil))
        XCTAssertEqual(viewModel.searchStatusText, "1 / 10000+")

        viewModel.updateSearchSnapshot(ConsoleSearchSnapshot(matchCount: 0, currentIndex: nil, isTruncated: false, errorMessage: "invalid"))
        XCTAssertEqual(viewModel.searchStatusText, "正则无效")

        viewModel.dismissSearch()
        XCTAssertFalse(viewModel.isSearchPresented)
        XCTAssertEqual(viewModel.searchQuery, "FIRST")
        XCTAssertTrue(viewModel.canNavigateSearch)
    }

    func testAnotherWindowCannotOverwriteRevokedMCPPermissionsOrRotatedToken() async {
        let (store, presets) = makeStores()
        var initial = store.load()
        initial.mcpSettings = MCPSettings(isEnabled: false, port: 47_321, allowSend: true, authToken: "token-v1")
        store.save(initial)

        let controller = MCPBridgeController(preferencesStore: store, isUITesting: true)
        let windowA = SessionViewModel(client: SessionClientStub(), preferencesStore: store, presetStore: presets)
        let windowB = SessionViewModel(client: SessionClientStub(), preferencesStore: store, presetStore: presets)

        // Window A revokes send permission and rotates the token at the app-wide controller.
        controller.applySettings(MCPSettings(isEnabled: false, port: 47_321, allowSend: false, authToken: "token-v2"))
        await eventually { await !controller.router.isSendAllowed() }

        // Window B updates unrelated live preferences and saves a stale draft carrying old MCP fields.
        windowB.receiveFormat = .hex
        var staleDraft = windowB.settingsDraft()
        staleDraft.appearance = .dark
        staleDraft.mcpAllowSend = true
        staleDraft.mcpAuthToken = "token-v1"
        windowB.applySettings(staleDraft)

        // Window A's revoked permission and rotated token must remain intact.
        let persisted = store.load()
        XCTAssertEqual(persisted.appearance, .dark)
        XCTAssertFalse(persisted.mcpAllowSend)
        XCTAssertEqual(persisted.mcpAuthToken, "token-v2")
        XCTAssertFalse(controller.settings.allowSend)
        XCTAssertEqual(controller.settings.authToken, "token-v2")
        let allowSend = await controller.router.isSendAllowed()
        XCTAssertFalse(allowSend)
        _ = windowA
    }

    func testConsoleFeedTrimKeepsIncrementalRenderPlanInsteadOfRebuilding() {
        let feed = ConsoleFeedStore()
        var planner = ConsoleRenderPlanner()
        let key = "ascii|true|utf8|space|true|12.0|2.0"

        // 初次渲染会初始化为 rebuild。
        XCTAssertEqual(
            planner.plan(renderKey: key, clearGeneration: feed.clearGeneration, trimmedOffset: feed.trimmedOffset, recordCount: feed.count),
            .rebuild
        )

        // 持续追加超过 maximumRecords + slack（100 + 1,000 = 1,100），触发头部淘汰。
        var didTrim = false
        for batchIndex in 0..<25 {
            let batch = (0..<50).map { offset in
                CommunicationRecord(
                    direction: .received,
                    rawBytes: Data("line-\(batchIndex)-\(offset)\n".utf8),
                    displayFormat: .ascii
                )
            }
            feed.append(batch, maximumRecords: 100)
            if feed.trimmedOffset > 0 { didTrim = true }

            let action = planner.plan(
                renderKey: key,
                clearGeneration: feed.clearGeneration,
                trimmedOffset: feed.trimmedOffset,
                recordCount: feed.count
            )
            XCTAssertEqual(action, .append(localStart: feed.count - batch.count))
        }
        XCTAssertTrue(didTrim)

        // 用户点击清空时触发 rebuild。
        feed.clear()
        XCTAssertEqual(
            planner.plan(renderKey: key, clearGeneration: feed.clearGeneration, trimmedOffset: feed.trimmedOffset, recordCount: feed.count),
            .rebuild
        )
    }

    func testHighFrequencyFeedAndStatisticsDoNotInvalidateMainSessionViewModel() {
        let viewModel = SessionViewModel(client: SessionClientStub())
        // 首条记录会把 hasVisibleRecords 从 false 切到 true（触发一次发布）。
        viewModel.consume(.recordsAppended([
            CommunicationRecord(direction: .received, rawBytes: Data("init\n".utf8), displayFormat: .ascii)
        ]))
        XCTAssertTrue(viewModel.hasVisibleRecords)

        var invalidations = 0
        let cancellable = viewModel.objectWillChange.sink { _ in
            invalidations += 1
        }
        defer { cancellable.cancel() }

        for index in 0..<20 {
            viewModel.consume(.recordsAppended([
                CommunicationRecord(direction: .received, rawBytes: Data("pkt-\(index)\n".utf8), displayFormat: .ascii)
            ]))
            viewModel.consume(.statisticsChanged(RecordStatistics(
                recordCount: index + 2,
                storedByteCount: (index + 2) * 8,
                receivedByteCount: (index + 2) * 8,
                transmittedByteCount: 0,
                truncationCount: 0,
                lastTruncatedAt: nil
            )))
            viewModel.consume(.logStatusChanged(.inactive))
        }

        XCTAssertEqual(invalidations, 0)
        XCTAssertEqual(viewModel.visibleRecords.count, 21)
        XCTAssertEqual(viewModel.statistics?.recordCount, 21)
    }

    func testQuickReconnectWithAutoStartLoggingStartsLoggingForNewSession() async throws {
        let logService = SlowStopLogService(stopDelay: .milliseconds(50))
        let serial = MockSerialPort()
        let coordinator = SessionCoordinator(serialPort: serial, logService: logService)
        let (preferences, presets) = makeStores()
        var stored = preferences.load()
        stored.autoStartLogging = true
        stored.logDirectoryPath = NSTemporaryDirectory()
        preferences.save(stored)

        let viewModel = SessionViewModel(client: coordinator, preferencesStore: preferences, presetStore: presets)
        let configuration = SerialConfiguration(path: "/dev/cu.quick-reconnect")

        // 第一次连接并确认自动录制启动。
        await coordinator.connect(configuration: configuration)
        await eventually { viewModel.isConnected && viewModel.logStatus == .recording }
        let startsAfterFirstConnect = await logService.startCount
        XCTAssertEqual(startsAfterFirstConnect, 1)

        // 发起断开并在旧日志尚未完全关闭时立刻快速重连。
        let disconnectTask = Task { await coordinator.disconnect() }
        try await Task.sleep(for: .milliseconds(10))
        let reconnectTask = Task { await coordinator.connect(configuration: configuration) }
        await disconnectTask.value
        await reconnectTask.value

        await eventually {
            let starts = await logService.startCount
            return viewModel.isConnected && viewModel.logStatus == .recording && starts == 2
        }
        let finalStarts = await logService.startCount
        let finalStops = await logService.stopCount
        XCTAssertEqual(finalStarts, 2)
        XCTAssertGreaterThanOrEqual(finalStops, 1)
        await coordinator.shutdown()
    }

    private func eventually(_ condition: () async -> Bool) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition was not satisfied in time")
    }
}

private actor SessionClientStub: SessionClient {
    func subscribe() async -> AsyncStream<SessionEvent> {
        let pair = AsyncStream<SessionEvent>.makeStream()
        pair.continuation.finish()
        return pair.stream
    }

    func refreshPorts() async {}
    func connect(configuration: SerialConfiguration) async {}
    func disconnect() async {}
    func send(_ request: SendRequest) async {}
    func startAutoSend(_ schedule: AutoSendSchedule) async {}
    func stopAutoSend() async {}
    func clearRecords() async {}
    func updateRecordLimits(maximumRecords: Int, maximumBytes: Int) async {}
    func startLogging(configuration: LogConfiguration) async {}
    func stopLogging() async {}
}

private actor RecordingSessionClient: SessionClient {
    private(set) var disconnectCount = 0
    private(set) var autoSendSchedules: [AutoSendSchedule] = []
    private(set) var stopAutoSendCount = 0
    private(set) var logConfigurations: [LogConfiguration] = []
    private(set) var stopLoggingCount = 0

    func subscribe() async -> AsyncStream<SessionEvent> {
        let pair = AsyncStream<SessionEvent>.makeStream()
        pair.continuation.finish()
        return pair.stream
    }

    func refreshPorts() async {}
    func connect(configuration: SerialConfiguration) async {}
    func disconnect() async { disconnectCount += 1 }
    func send(_ request: SendRequest) async {}
    func startAutoSend(_ schedule: AutoSendSchedule) async { autoSendSchedules.append(schedule) }
    func stopAutoSend() async { stopAutoSendCount += 1 }
    func clearRecords() async {}
    func updateRecordLimits(maximumRecords: Int, maximumBytes: Int) async {}
    func startLogging(configuration: LogConfiguration) async { logConfigurations.append(configuration) }
    func stopLogging() async { stopLoggingCount += 1 }
}

private actor SlowStopLogService: LogServicing {
    private let stopDelay: Duration
    private var status: LogStatus = .inactive
    private(set) var startCount = 0
    private(set) var stopCount = 0

    init(stopDelay: Duration) {
        self.stopDelay = stopDelay
    }

    func start(configuration: LogConfiguration) async {
        startCount += 1
        status = .recording
    }

    func append(_ record: CommunicationRecord) async {}

    func stop() async {
        stopCount += 1
        try? await Task.sleep(for: stopDelay)
        if case .recording = status {
            status = .inactive
        }
    }

    func flushAndClose() async {}

    func currentStatus() async -> LogStatus { status }
}
