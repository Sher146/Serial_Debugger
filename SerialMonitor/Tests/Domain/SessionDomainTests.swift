import AppKit
import XCTest
import SerialCore
@testable import SerialMonitor

final class SessionDomainTests: XCTestCase {
    #if SERIAL_MONITOR_HEADLESS_TESTS
    @MainActor
    func testUnitTestHostDoesNotCreateWindowsOrActivate() {
        XCTAssertEqual(NSApp.activationPolicy(), .prohibited)
        XCTAssertTrue(NSApp.windows.isEmpty)
    }
    #endif

    @MainActor
    func testPreferencesMigrateLegacyPayloadWithoutDiscardingValues() throws {
        let defaults = InMemoryKeyValueStore()
        let key = "legacy"
        let legacy = """
        {"defaultConfiguration":{"path":"/dev/cu.legacy","baudRate":57600,"dataBits":8,"parity":"none","stopBits":1,"flowControl":"none"},"receiveFormat":"hex","sendFormat":"ascii","lineEnding":"lf","showsTimestamps":false,"followsLatest":true,"showsPresets":false,"logFileNamePrefix":"legacy-log"}
        """
        defaults.set(Data(legacy.utf8), forKey: key)

        let preferences = PreferencesStore(defaults: defaults, key: key).load()

        XCTAssertEqual(preferences.defaultConfiguration.path, "/dev/cu.legacy")
        XCTAssertEqual(preferences.receiveFormat, .hex)
        XCTAssertEqual(preferences.logFileNamePrefix, "legacy-log")
        XCTAssertEqual(preferences.appearance, .system)
        XCTAssertEqual(preferences.maximumRecords, RecordStore.defaultMaximumRecords)
    }

    func testTextEncodingsAndHexPresentationAreApplied() {
        let text = "串口"
        let gbData = TextPayloadCodec.encode(text, encoding: .gb18030)
        XCTAssertEqual(TextPayloadCodec.decodeForDisplay(gbData, encoding: .gb18030), text)
        XCTAssertEqual(HexCodec.encode(Data([0xAB, 0x01]), presentation: HexPresentation(separator: .comma, usesUppercase: false)), "ab,01")
    }

    func testRecordStoreAppliesNewLimitsImmediately() async {
        let store = RecordStore(maximumRecords: 10, maximumBytes: 100)
        await store.append(CommunicationRecord(direction: .received, rawBytes: Data([1]), displayFormat: .hex))
        await store.append(CommunicationRecord(direction: .received, rawBytes: Data([2]), displayFormat: .hex))
        await store.updateLimits(maximumRecords: 1, maximumBytes: 10)

        let records = await store.allRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.rawBytes, Data([2]))
    }
    func testBaudRateCatalogContainsAllStandardAndCommonHighSpeedRates() {
        XCTAssertEqual(BaudRateCatalog.standardRates.first, 50)
        XCTAssertEqual(BaudRateCatalog.standardRates.last, 230_400)
        XCTAssertEqual(BaudRateCatalog.highSpeedRates, [
            460_800, 500_000, 576_000, 921_600, 1_000_000,
            1_500_000, 2_000_000, 3_000_000
        ])
        XCTAssertEqual(BaudRateCatalog.rates(including: 115_200), BaudRateCatalog.presetRates)
    }

    func testBaudRateCatalogIncludesAndSortsAnArbitraryCustomRate() {
        let rates = BaudRateCatalog.rates(including: 250_000)
        XCTAssertEqual(rates, rates.sorted())
        XCTAssertTrue(rates.contains(250_000))
        XCTAssertEqual(rates.filter { $0 == 250_000 }.count, 1)
    }

    func testToolbarLayoutUsesWidePortPickerAndLargeIconTargets() {
        XCTAssertEqual(DesignTokens.toolbarPortPickerWidth, 280)
        XCTAssertGreaterThanOrEqual(DesignTokens.toolbarIconTargetSize, 32)
    }

    func testFontScaleMultipliersIncreaseAndScaleMonoSize() {
        let scales: [AppFontScale] = [.xSmall, .small, .standard, .large, .xLarge]
        let multipliers = scales.map(\.multiplier)
        XCTAssertEqual(multipliers, multipliers.sorted())
        XCTAssertEqual(Set(multipliers).count, scales.count)
        XCTAssertEqual(DesignTokens.monoFontSize(scale: .standard), AppFontRole.mono.baseSize)
        XCTAssertGreaterThan(DesignTokens.monoFontSize(scale: .xLarge), DesignTokens.monoFontSize(scale: .xSmall))
    }

    func testHexEncoderAcceptsWhitespaceAndSeparators() throws {
        XCTAssertEqual(try HexCodec.decode("55 AA,01:00"), Data([0x55, 0xAA, 0x01, 0x00]))
        XCTAssertThrowsError(try HexCodec.decode("5"))
        XCTAssertThrowsError(try HexCodec.decode("ZZ"))
    }

    func testHexInputFormatterGroupsPairsAndFiltersNoise() {
        XCTAssertEqual(HexInputFormatter.format("4152"), "41 52")
        XCTAssertEqual(HexInputFormatter.format("41-52:0a"), "41 52 0a")
        XCTAssertEqual(HexInputFormatter.format("4"), "4")
        XCTAssertEqual(HexInputFormatter.format("41 5"), "41 5")
        XCTAssertEqual(HexInputFormatter.format("zz"), "")
        XCTAssertEqual(HexInputFormatter.format(""), "")
    }

    func testSendEncoderAppendsLineEndingWithoutChangingRawPayload() throws {
        let request = try SendPayloadEncoder.encode(text: "AT", format: .ascii, lineEnding: .crlf)
        XCTAssertEqual(request.payload, Data([0x41, 0x54, 0x0D, 0x0A]))
        XCTAssertEqual(TextPayloadCodec.decodeForDisplay(Data([0xFF])), "�")
    }

    func testUTF8DecodingReplacesOnlyInvalidSubsequences() {
        let mixed = Data("I (525743) gateway_uart: ok".utf8) + Data([0xFF, 0xFE])
        XCTAssertEqual(TextPayloadCodec.decodeForDisplay(mixed), "I (525743) gateway_uart: ok��")

        let truncated = Data("ok ".utf8) + Data([0xE4, 0xB8])
        XCTAssertEqual(TextPayloadCodec.decodeForDisplay(truncated), "ok �")
    }

    func testStateMachineRejectsIllegalTransition() {
        var machine = SessionStateMachine()
        XCTAssertFalse(machine.transition(to: .connected(SerialConfiguration(path: "/dev/null"))))
        XCTAssertTrue(machine.transition(to: .opening(SerialConfiguration(path: "/dev/null"))))
        XCTAssertTrue(machine.transition(to: .connected(SerialConfiguration(path: "/dev/null"))))
        XCTAssertFalse(machine.transition(to: .disconnected))
    }

    func testRecordStoreClearsRecordsAndCounters() async {
        let store = RecordStore(maximumRecords: 2, maximumBytes: 3)
        await store.append(CommunicationRecord(direction: .received, rawBytes: Data([1, 2]), displayFormat: .hex))
        await store.append(CommunicationRecord(direction: .transmitted, rawBytes: Data([3, 4]), displayFormat: .hex))

        let trimmed = await store.statistics()
        XCTAssertEqual(trimmed.recordCount, 1)
        XCTAssertEqual(trimmed.storedByteCount, 2)
        XCTAssertEqual(trimmed.receivedByteCount, 2)
        XCTAssertEqual(trimmed.transmittedByteCount, 2)
        XCTAssertEqual(trimmed.truncationCount, 1)

        await store.clear()
        let cleared = await store.statistics()
        XCTAssertEqual(cleared.recordCount, 0)
        XCTAssertEqual(cleared.storedByteCount, 0)
        XCTAssertEqual(cleared.receivedByteCount, 0)
        XCTAssertEqual(cleared.transmittedByteCount, 0)
    }

    func testRecordStoreCompactsAfterRepeatedTrimsAndPreservesSequenceQueries() async {
        let store = RecordStore(maximumRecords: 100, maximumBytes: 1_000_000)
        for index in 0..<10_000 {
            let byte = UInt8(index & 0xFF)
            await store.append(CommunicationRecord(direction: .received, rawBytes: Data([byte]), displayFormat: .hex))
        }

        let stats = await store.statistics()
        let records = await store.allRecords()
        let oldest = await store.oldestSequence()
        let latest = await store.latestSequence()
        let tail = await store.indexedRecords(afterSequence: 9_995)

        XCTAssertEqual(stats.recordCount, 100)
        XCTAssertEqual(records.count, 100)
        XCTAssertEqual(stats.storedByteCount, 100)
        XCTAssertEqual(stats.truncationCount, 9_900)
        XCTAssertEqual(oldest, 9_901)
        XCTAssertEqual(latest, 10_000)
        XCTAssertEqual(tail.map(\.sequence), [9_996, 9_997, 9_998, 9_999, 10_000])
    }

    func testSafeFileNameRemovesPathSeparators() {
        XCTAssertEqual(SafeFileName.sanitize(" ../诊断/日志:1 "), "..-诊断-日志-1")
    }

    @MainActor
    func testPresetAndPreferencesStoresRoundTripLocally() {
        let defaults = InMemoryKeyValueStore()
        let presetStore = PresetStore(defaults: defaults, key: "presets")
        let preferencesStore = PreferencesStore(defaults: defaults, key: "preferences")
        let preset = PresetSnapshot(name: "复位", content: "AT+RST", format: .ascii, lineEnding: .crlf)
        presetStore.save([preset])

        var preferences = AppPreferences()
        preferences.sendFormat = .hex
        preferences.logFileNamePrefix = "session log"
        preferencesStore.save(preferences)

        XCTAssertEqual(presetStore.load(), [preset])
        XCTAssertEqual(preferencesStore.load().sendFormat, .hex)
        XCTAssertEqual(preferencesStore.load().logFileNamePrefix, "session log")
    }

    func testFileLogServiceWritesFinalizedNDJSONRecord() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-log-test-\(UUID().uuidString)", isDirectory: true)
        let logger = FileLogService()
        await logger.start(configuration: LogConfiguration(directory: directory, fileNamePrefix: "test"))
        await logger.append(CommunicationRecord(
            direction: .transmitted,
            rawBytes: Data([0x41, 0x0D]),
            displayFormat: .ascii,
            source: .manual,
            sendResult: .sent
        ))
        await logger.stop()

        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let contents = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(contents.contains("\"rawHex\":\"41 0D\""))
        XCTAssertTrue(contents.contains("\"state\":\"sent\""))
    }

    func testFileLogServiceRotatesUsingIncrementingSuffix() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-log-rotation-\(UUID().uuidString)", isDirectory: true)
        let logger = FileLogService()
        await logger.start(configuration: LogConfiguration(directory: directory, fileNamePrefix: "rotate", rotationMaximumBytes: 10))
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data(repeating: 0xAB, count: 20), displayFormat: .hex))
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data(repeating: 0xCD, count: 20), displayFormat: .hex))
        await logger.stop()

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.contains(where: { $0.contains("-001.ndjson") }))
    }

    func testFileLogServiceIncludesPortNameAndWritesPlainTextLines() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-log-txt-\(UUID().uuidString)", isDirectory: true)
        let logger = FileLogService()
        await logger.start(configuration: LogConfiguration(
            directory: directory,
            fileNamePrefix: "lab",
            portName: "cu.usbserial-1410",
            fileFormat: .txt
        ))
        // Fragmented RX chunks should assemble into a single line in txt mode.
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data("hel".utf8), displayFormat: .ascii))
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data("lo\r\nworld".utf8), displayFormat: .ascii))
        await logger.append(CommunicationRecord(
            direction: .transmitted,
            rawBytes: Data("AT+RST\r\n".utf8),
            displayFormat: .ascii,
            source: .manual,
            sendResult: .sent
        ))
        await logger.stop()

        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        XCTAssertTrue(file.lastPathComponent.hasPrefix("lab-cu.usbserial-1410-"))
        XCTAssertEqual(file.pathExtension, "txt")
        let lines = try String(contentsOf: file, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasSuffix("[RX] hello"))
        XCTAssertTrue(lines[1].hasSuffix("[RX] world"))
        XCTAssertTrue(lines[2].hasSuffix("[TX] AT+RST"))
    }

    func testFileLogServiceRotatesPlainTextFilesUsingTxtExtension() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-log-txt-rotate-\(UUID().uuidString)", isDirectory: true)
        let logger = FileLogService()
        await logger.start(configuration: LogConfiguration(
            directory: directory,
            fileNamePrefix: "rotate",
            portName: "cu.mock0",
            fileFormat: .txt,
            rotationMaximumBytes: 20,
            receiveDisplayFormat: .hex
        ))
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data([0xAA, 0xBB]), displayFormat: .ascii))
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data([0xCC, 0xDD]), displayFormat: .ascii))
        await logger.stop()

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix("rotate-cu.mock0-") && $0.hasSuffix(".txt") })
        XCTAssertTrue(names.contains(where: { $0.contains("-001.txt") }))
    }

    @MainActor
    func testCorruptPreferencesAreBackedUpThenFallBackToDefaults() throws {
        let defaults = InMemoryKeyValueStore()
        let backupDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-recovered-\(UUID().uuidString)", isDirectory: true)
        let key = "preferences"
        let corrupt = Data("not-json".utf8)
        defaults.set(corrupt, forKey: key)

        let store = PreferencesStore(defaults: defaults, key: key, backupDirectory: backupDirectory)
        let preferences = store.load()

        XCTAssertEqual(preferences, AppPreferences())
        let backups = try FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: backups[0]), corrupt)
    }

    @MainActor
    func testCorruptPresetsAreBackedUpThenFallBackToEmpty() throws {
        let defaults = InMemoryKeyValueStore()
        let backupDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-recovered-\(UUID().uuidString)", isDirectory: true)
        let key = "presets"
        defaults.set(Data("{broken".utf8), forKey: key)

        let store = PresetStore(defaults: defaults, key: key, backupDirectory: backupDirectory)

        XCTAssertEqual(store.load(), [])
        let backups = try FileManager.default.contentsOfDirectory(at: backupDirectory, includingPropertiesForKeys: nil)
        XCTAssertEqual(backups.count, 1)
    }

    func testAutoSendScheduleRejectsSubMinimumIntervalAndZeroRepetition() throws {
        let request = SendRequest(payload: Data([0x41]), displayFormat: .ascii)
        XCTAssertThrowsError(try AutoSendSchedule(request: request, intervalMilliseconds: 9, repetitionCount: nil)) { error in
            XCTAssertEqual(error as? ValidationError, .invalidInterval)
        }
        XCTAssertNoThrow(try AutoSendSchedule(request: request, intervalMilliseconds: 10, repetitionCount: nil))
        XCTAssertThrowsError(try AutoSendSchedule(request: request, intervalMilliseconds: 10, repetitionCount: 0)) { error in
            XCTAssertEqual(error as? ValidationError, .invalidSetting("发送次数必须大于 0"))
        }
    }

    func testSendEncoderAppliesTextEncodingAndLineEndingMatrix() throws {
        let gb = try SendPayloadEncoder.encode(text: "串口", format: .ascii, lineEnding: .lf, textEncoding: .gb18030)
        XCTAssertEqual(gb.payload, TextPayloadCodec.encode("串口", encoding: .gb18030) + Data([0x0A]))
        XCTAssertEqual(gb.displayFormat, .ascii)

        let hex = try SendPayloadEncoder.encode(text: "01 02", format: .hex, lineEnding: .cr, source: .autoSend)
        XCTAssertEqual(hex.payload, Data([0x01, 0x02, 0x0D]))
        XCTAssertEqual(hex.source, .autoSend)

        XCTAssertThrowsError(try SendPayloadEncoder.encode(text: "", format: .ascii, lineEnding: .none)) { error in
            XCTAssertEqual(error as? ValidationError, .emptyPayload)
        }
    }

    func testConsoleProjectionPerformance() {
        let data = Data(repeating: 0xAB, count: 64 * 1_024)
        let record = CommunicationRecord(direction: .received, rawBytes: data, displayFormat: .hex)
        measure {
            _ = HexCodec.encode(data)
            _ = try? HexCodec.decode(HexCodec.encode(data))
            _ = RecordFormatter.string(for: record, format: .ascii)
        }
    }

    func testFileLogServiceIsolatesAppendFailureFromCaller() async throws {
        let blocker = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-log-blocker-\(UUID().uuidString)")
        try Data("block".utf8).write(to: blocker)
        let logger = FileLogService()

        await logger.start(configuration: LogConfiguration(directory: blocker, fileNamePrefix: "test"))
        guard case .failed = await logger.currentStatus() else {
            return XCTFail("Expected logging to fail when the directory is a regular file")
        }

        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data([0x01]), displayFormat: .hex))
        guard case .failed = await logger.currentStatus() else {
            return XCTFail("Append failure must not recover or crash the logger")
        }
        await logger.stop()
    }

    func testFileLogServiceStopSurfacesFinalFlushOrRotationFailure() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-log-stop-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }

        let logger = FileLogService()
        await logger.start(configuration: LogConfiguration(
            directory: directory,
            fileNamePrefix: "stop-fail",
            fileFormat: .txt,
            rotationMaximumBytes: 10
        ))
        // 第一行让 currentFileBytes > 10；第二行不带换行留在 pendingTextBytes，直到 stop() 才刷出并触发轮转。
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data("first-line\n".utf8), displayFormat: .ascii))
        await logger.append(CommunicationRecord(direction: .received, rawBytes: Data("tail-without-newline".utf8), displayFormat: .ascii))

        // 使目录只读，确保 stop() 阶段创建轮转文件必然失败。
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        await logger.stop()

        let finalStatus = await logger.currentStatus()
        guard case .failed = finalStatus else {
            return XCTFail("Expected stop() to report .failed when final flush/rotation fails, got \(finalStatus)")
        }
    }

    func testConsoleSearchEngineMatchesPlainTextCaseInsensitiveAndSensitive() {
        let text = "RX ok\nRX OK\nTX Ok\n"
        let insensitive = ConsoleSearchEngine.search(in: text, query: "ok")
        XCTAssertEqual(insensitive.matches.count, 3)
        XCTAssertFalse(insensitive.isTruncated)
        XCTAssertNil(insensitive.errorMessage)

        let sensitive = ConsoleSearchEngine.search(
            in: text,
            query: "OK",
            options: ConsoleSearchOptions(isCaseSensitive: true, usesRegularExpression: false)
        )
        XCTAssertEqual(sensitive.matches.count, 1)
        XCTAssertEqual((text as NSString).substring(with: sensitive.matches[0]), "OK")

        XCTAssertEqual(ConsoleSearchEngine.search(in: text, query: ""), .empty)
    }

    func testConsoleSearchEngineSupportsRegexTruncatesAndReportsInvalidPattern() {
        let text = "err-01 err-02 err-03 err-04"
        let regex = ConsoleSearchEngine.search(
            in: text,
            query: "err-\\d+",
            options: ConsoleSearchOptions(isCaseSensitive: false, usesRegularExpression: true),
            maximumMatches: 2
        )
        XCTAssertEqual(regex.matches.count, 2)
        XCTAssertTrue(regex.isTruncated)
        XCTAssertNil(regex.errorMessage)

        let invalid = ConsoleSearchEngine.search(
            in: text,
            query: "[unterminated",
            options: ConsoleSearchOptions(isCaseSensitive: false, usesRegularExpression: true)
        )
        XCTAssertTrue(invalid.matches.isEmpty)
        XCTAssertNotNil(invalid.errorMessage)

        let zeroWidth = ConsoleSearchEngine.search(
            in: text,
            query: "^",
            options: ConsoleSearchOptions(isCaseSensitive: false, usesRegularExpression: true)
        )
        XCTAssertTrue(zeroWidth.matches.isEmpty)
        XCTAssertNil(zeroWidth.errorMessage)
    }

    func testConsoleSearchEngineStepIndexWrapsAround() {
        XCTAssertNil(ConsoleSearchEngine.stepIndex(current: nil, count: 0, direction: .next))
        XCTAssertEqual(ConsoleSearchEngine.stepIndex(current: nil, count: 3, direction: .next), 0)
        XCTAssertEqual(ConsoleSearchEngine.stepIndex(current: 0, count: 3, direction: .next), 1)
        XCTAssertEqual(ConsoleSearchEngine.stepIndex(current: 2, count: 3, direction: .next), 0)
        XCTAssertEqual(ConsoleSearchEngine.stepIndex(current: 0, count: 3, direction: .previous), 2)
        XCTAssertEqual(ConsoleSearchEngine.stepIndex(current: nil, count: 3, direction: .previous), 2)
    }
}
