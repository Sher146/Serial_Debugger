import Combine
import Foundation
import AppKit
import SerialCore

enum ConsoleRenderAction: Equatable {
    case none
    case append(localStart: Int)
    case rebuild
}

/// 跟踪单调追加计数，使 `ConsoleFeedStore` 头部淘汰旧记录后依然走增量追加，
/// 仅在显示配置变化、用户清空或单次跳过超出缓冲窗口时才重建整个文本存储。
struct ConsoleRenderPlanner {
    private(set) var renderKey = ""
    private(set) var clearGeneration = -1
    private(set) var renderedTotalCount = 0

    mutating func plan(
        renderKey key: String,
        clearGeneration: Int,
        trimmedOffset: Int,
        recordCount: Int
    ) -> ConsoleRenderAction {
        let totalCount = trimmedOffset + recordCount
        let canAppend = key == renderKey
            && clearGeneration == self.clearGeneration
            && renderedTotalCount >= trimmedOffset
            && totalCount >= renderedTotalCount

        if canAppend {
            let localStart = renderedTotalCount - trimmedOffset
            renderedTotalCount = totalCount
            if localStart < recordCount {
                return .append(localStart: localStart)
            }
            return .none
        }

        renderKey = key
        self.clearGeneration = clearGeneration
        renderedTotalCount = totalCount
        return .rebuild
    }
}

@MainActor
final class ConsoleFeedStore: ObservableObject {
    @Published private(set) var revision = 0
    private(set) var records: [CommunicationRecord] = []
    private(set) var trimmedOffset = 0
    private(set) var clearGeneration = 0
    private var recordIndexByID: [UUID: Int] = [:]

    var isEmpty: Bool { records.isEmpty }
    var count: Int { records.count }

    func append(_ batch: [CommunicationRecord], maximumRecords: Int) {
        guard !batch.isEmpty else { return }
        for record in batch {
            if let index = recordIndexByID[record.id] {
                records[index] = record
            } else {
                recordIndexByID[record.id] = records.count
                records.append(record)
            }
        }
        trimIfNeeded(maximumRecords: maximumRecords)
        revision &+= 1
    }

    func clear() {
        records.removeAll(keepingCapacity: true)
        recordIndexByID.removeAll(keepingCapacity: true)
        trimmedOffset = 0
        clearGeneration &+= 1
        revision &+= 1
    }

    private func trimIfNeeded(maximumRecords: Int) {
        let limit = max(1, maximumRecords)
        // Trim in chunks so the O(n) removal is amortized instead of per record.
        let slack = max(1_000, limit / 10)
        guard records.count > limit + slack else { return }
        let dropCount = records.count - limit
        records.removeFirst(dropCount)
        trimmedOffset += dropCount
        recordIndexByID.removeAll(keepingCapacity: true)
        for (index, record) in records.enumerated() {
            recordIndexByID[record.id] = index
        }
    }
}

@MainActor
final class SessionStatisticsStore: ObservableObject {
    @Published private(set) var statistics: RecordStatistics?

    func update(_ statistics: RecordStatistics) {
        guard self.statistics != statistics else { return }
        self.statistics = statistics
    }
}

@MainActor
final class SessionViewModel: ObservableObject {
    @Published private(set) var ports: [SerialPortDescriptor] = []
    @Published private(set) var sessionState: SessionState = .disconnected
    /// 仅在“空 ↔ 非空”切换时发布，高频流式追加不触发整窗重绘。
    @Published private(set) var hasVisibleRecords = false
    /// 高频控制台数据流独立存储，仅由接收控制台与计数栏订阅，避免顶部工具栏（断开按钮）高频重绘。
    let consoleFeed = ConsoleFeedStore()
    /// 高频统计信息独立存储，仅由底部状态栏订阅。
    let statisticsStore = SessionStatisticsStore()
    @Published private(set) var logStatus: LogStatus = .inactive
    @Published private(set) var autoSendStatus: AutoSendStatus = .inactive
    @Published private(set) var latestError: SessionError?

    var recordsRevision: Int { consoleFeed.revision }
    var visibleRecords: [CommunicationRecord] { consoleFeed.records }
    var statistics: RecordStatistics? { statisticsStore.statistics }
    @Published private(set) var presets: [PresetSnapshot] = []
    @Published var configuration = SerialConfiguration(path: "") { didSet { persistIfNeeded() } }
    @Published var receiveFormat: DisplayFormat = .ascii { didSet { persistIfNeeded() } }
    @Published var showsTimestamps = true { didSet { persistIfNeeded() } }
    @Published var followsLatest = true { didSet { persistIfNeeded() } }
    @Published var showsPresets = true { didSet { persistIfNeeded() } }
    @Published var appearance: AppAppearance = .system { didSet { persistIfNeeded() } }
    @Published var fontScale: AppFontScale = .standard { didSet { persistIfNeeded() } }
    @Published var consoleLineSpacing: ConsoleLineSpacing = .standard { didSet { persistIfNeeded() } }
    @Published var textEncoding: TextEncodingPreference = .utf8 { didSet { persistIfNeeded() } }
    @Published var hexPresentation = HexPresentation() { didSet { persistIfNeeded() } }
    @Published var maximumRecords = RecordStore.defaultMaximumRecords { didSet { persistIfNeeded(); applyRecordLimitsIfNeeded() } }
    @Published var maximumBytes = RecordStore.defaultMaximumBytes { didSet { persistIfNeeded(); applyRecordLimitsIfNeeded() } }
    @Published var autoStartLogging = false { didSet { persistIfNeeded() } }
    @Published var logRotationMaximumBytes: Int? { didSet { persistIfNeeded() } }
    @Published var restoresLastConfiguration = true { didSet { persistIfNeeded() } }
    @Published var restoresSendDraft = true { didSet { persistIfNeeded() } }
    @Published var isPaused = false
    @Published var sendText = "" { didSet { persistIfNeeded() } }
    @Published var sendFormat: DisplayFormat = .ascii { didSet { persistIfNeeded() } }
    @Published var lineEnding: LineEnding = .crlf { didSet { persistIfNeeded() } }
    @Published var autoIntervalMilliseconds = 1_000 { didSet { persistIfNeeded() } }
    @Published var autoRepetitionCountText = "" { didSet { persistIfNeeded() } }
    @Published var logFileNamePrefix = "serial-monitor" { didSet { persistIfNeeded() } }
    @Published var logFileFormat: LogFileFormat = .ndjson { didSet { persistIfNeeded() } }
    @Published private(set) var sendValidationError: ValidationError?
    @Published var isSearchPresented = false
    @Published var searchQuery = ""
    @Published var searchCaseSensitive = false
    @Published var searchUsesRegex = false
    @Published private(set) var searchFocusRequestID = 0
    @Published private(set) var searchNavigationRequest = ConsoleSearchNavigation(id: 0, direction: .current)
    @Published private(set) var searchMatchCount = 0
    @Published private(set) var searchCurrentMatchIndex: Int?
    @Published private(set) var searchIsTruncated = false
    @Published private(set) var searchErrorMessage: String?

    private let client: any SessionClient
    private let preferencesStore: PreferencesStore
    private let presetStore: PresetStore
    private var subscriptionTask: Task<Void, Never>?
    private var sendValidationCancellable: AnyCancellable?
    private var sendTextFormattingCancellable: AnyCancellable?
    private var sendFormatCancellable: AnyCancellable?
    private var pausedRecordEvents: [CommunicationRecord] = []
    private var activeSecurityScopedDirectory: URL?
    private var activePresetID: UUID?
    private var isApplyingSettings = false
    private var pendingAutoStartLogging = false
    private var pendingPortSelection: String?
    private var knownPortNames: [String: String] = [:]

    init(
        client: any SessionClient,
        preferencesStore: PreferencesStore = PreferencesStore(),
        presetStore: PresetStore = PresetStore()
    ) {
        self.client = client
        self.preferencesStore = preferencesStore
        self.presetStore = presetStore
        let preferences = preferencesStore.load()
        configuration = preferences.restoresLastConfiguration ? preferences.defaultConfiguration : SerialConfiguration(path: "")
        receiveFormat = preferences.receiveFormat
        sendFormat = preferences.sendFormat
        lineEnding = preferences.lineEnding
        showsTimestamps = preferences.showsTimestamps
        followsLatest = preferences.followsLatest
        showsPresets = preferences.showsPresets
        logFileNamePrefix = preferences.logFileNamePrefix
        logFileFormat = preferences.logFileFormat
        appearance = preferences.appearance
        fontScale = preferences.fontScale
        consoleLineSpacing = preferences.consoleLineSpacing
        textEncoding = preferences.textEncoding
        hexPresentation = preferences.hexPresentation
        maximumRecords = preferences.maximumRecords
        maximumBytes = preferences.maximumBytes
        autoStartLogging = preferences.autoStartLogging
        logRotationMaximumBytes = preferences.logRotationMaximumBytes
        restoresLastConfiguration = preferences.restoresLastConfiguration
        restoresSendDraft = preferences.restoresSendDraft
        if preferences.restoresSendDraft {
            sendText = preferences.sendDraft
            autoIntervalMilliseconds = preferences.autoIntervalMilliseconds
            autoRepetitionCountText = preferences.autoRepetitionCountText
        }
        presets = presetStore.load()
        subscriptionTask = Task { [weak self, client] in
            let stream = await client.subscribe()
            for await event in stream {
                guard !Task.isCancelled else { return }
                self?.consume(event)
            }
        }
        sendValidationCancellable = Publishers.CombineLatest($sendText, $sendFormat)
            .dropFirst()
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.validateSendText()
            }
        sendTextFormattingCancellable = $sendText
            .dropFirst()
            .sink { [weak self] text in
                guard let self, self.sendFormat == .hex else { return }
                let formatted = HexInputFormatter.format(text)
                guard formatted != text else { return }
                Task { @MainActor [weak self] in self?.sendText = formatted }
            }
        sendFormatCancellable = $sendFormat
            .dropFirst()
            .sink { [weak self] format in
                guard let self, format == .hex else { return }
                let formatted = HexInputFormatter.format(self.sendText)
                guard formatted != self.sendText else { return }
                Task { @MainActor [weak self] in self?.sendText = formatted }
            }
    }

    deinit {
        subscriptionTask?.cancel()
        activeSecurityScopedDirectory?.stopAccessingSecurityScopedResource()
    }

    var isConfigurationLocked: Bool {
        switch sessionState {
        case .opening, .connected, .closing: true
        case .disconnected, .error, .reconnecting: false
        }
    }

    var isReconnecting: Bool {
        if case .reconnecting = sessionState { return true }
        return false
    }

    var isSelectedPortUnavailable: Bool {
        !configuration.path.isEmpty && !ports.contains { $0.path == configuration.path }
    }

    var selectedPortName: String {
        guard !configuration.path.isEmpty else { return "—" }
        return knownPortNames[configuration.path] ?? URL(fileURLWithPath: configuration.path).lastPathComponent
    }

    var isConnected: Bool {
        if case .connected = sessionState { return true }
        return false
    }

    var canSend: Bool {
        guard isConnected else { return false }
        return (try? SendPayloadEncoder.encode(text: sendText, format: sendFormat, lineEnding: lineEnding, textEncoding: textEncoding)) != nil
    }

    var isAutoSending: Bool {
        if case .running = autoSendStatus { return true }
        return false
    }

    var searchOptions: ConsoleSearchOptions {
        ConsoleSearchOptions(isCaseSensitive: searchCaseSensitive, usesRegularExpression: searchUsesRegex)
    }

    var hasSearchMatches: Bool {
        searchMatchCount > 0
    }

    var canNavigateSearch: Bool {
        if isSearchPresented { return searchMatchCount > 0 }
        return !searchQuery.isEmpty
    }

    var searchStatusText: String {
        if searchErrorMessage != nil { return L10n.searchInvalidRegex }
        guard !searchQuery.isEmpty else { return "" }
        guard searchMatchCount > 0 else { return L10n.searchNoResults }
        let current = (searchCurrentMatchIndex ?? 0) + 1
        let total = searchIsTruncated ? "\(searchMatchCount)+" : "\(searchMatchCount)"
        return "\(current) / \(total)"
    }

    var statusTitle: String {
        switch sessionState {
        case .disconnected: L10n.disconnected
        case .opening: L10n.opening
        case .connected: L10n.connected
        case .reconnecting: isSelectedPortUnavailable ? L10n.waitingForDevice : L10n.reconnecting
        case .closing: L10n.closing
        case .error: L10n.connectionError
        }
    }

    func start() {
        applyRecordLimits()
        refreshPorts()
    }

    func shutdown() {
        Task {
            await client.disconnect()
            await client.stopAutoSend()
            await client.stopLogging()
        }
    }

    func refreshPorts() {
        Task { await client.refreshPorts() }
    }

    func selectPort(_ path: String) {
        guard path != configuration.path else { return }
        if isReconnecting {
            pendingPortSelection = path
            sessionState = .closing
            Task { await client.disconnect() }
        } else {
            configuration.path = path
        }
    }

    func connectOrDisconnect() {
        switch sessionState {
        case .connected, .opening, .closing, .reconnecting:
            if sessionState != .closing {
                sessionState = .closing
            }
            Task.detached(priority: .userInitiated) { [client] in
                await client.disconnect()
            }
        case .disconnected, .error:
            guard !configuration.path.isEmpty else {
                latestError = .validation(.invalidSetting(L10n.selectPort))
                return
            }
            let configuration = self.configuration
            Task.detached(priority: .userInitiated) { [client] in
                await client.connect(configuration: configuration)
            }
        }
    }

    func sendCurrentText() {
        do {
            let request = try SendPayloadEncoder.encode(text: sendText, format: sendFormat, lineEnding: lineEnding, textEncoding: textEncoding)
            sendValidationError = nil
            Task { await client.send(request) }
        } catch let error as ValidationError {
            sendValidationError = error
        } catch {
            sendValidationError = .invalidSetting(error.localizedDescription)
        }
    }

    func startEditorAutoSend() {
        do {
            let request = try SendPayloadEncoder.encode(
                text: sendText,
                format: sendFormat,
                lineEnding: lineEnding,
                textEncoding: textEncoding,
                source: .autoSend
            )
            let schedule = try AutoSendSchedule(
                request: request,
                intervalMilliseconds: autoIntervalMilliseconds,
                repetitionCount: repetitionCount
            )
            sendValidationError = nil
            activePresetID = nil
            Task { await client.startAutoSend(schedule) }
        } catch let error as ValidationError {
            sendValidationError = error
        } catch {
            sendValidationError = .invalidSetting(error.localizedDescription)
        }
    }

    func stopAutoSend() {
        Task { await client.stopAutoSend() }
    }

    func sendPreset(_ preset: PresetSnapshot) {
        do {
            let request = try request(for: preset)
            sendValidationError = nil
            Task { await client.send(request) }
        } catch let error as ValidationError {
            sendValidationError = error
        } catch {
            sendValidationError = .invalidSetting(error.localizedDescription)
        }
    }

    func startPresetAutoSend(_ preset: PresetSnapshot) {
        do {
            let schedule = try AutoSendSchedule(
                request: request(for: preset),
                intervalMilliseconds: autoIntervalMilliseconds,
                repetitionCount: repetitionCount
            )
            sendValidationError = nil
            activePresetID = preset.id
            Task { await client.startAutoSend(schedule) }
        } catch let error as ValidationError {
            sendValidationError = error
        } catch {
            sendValidationError = .invalidSetting(error.localizedDescription)
        }
    }

    func savePreset(id: UUID? = nil, name: String, content: String, format: DisplayFormat, lineEnding: LineEnding) -> ValidationError? {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedName.isEmpty else { return .invalidSetting("预设名称不能为空") }
        guard !presets.contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(normalizedName) == .orderedSame }) else {
            return .invalidSetting("预设名称已存在")
        }
        do {
            _ = try SendPayloadEncoder.encode(text: content, format: format, lineEnding: lineEnding, textEncoding: textEncoding)
        } catch let error as ValidationError {
            return error
        } catch {
            return .invalidSetting(error.localizedDescription)
        }
        let preset = PresetSnapshot(id: id ?? UUID(), name: normalizedName, content: content, format: format, lineEnding: lineEnding)
        if let index = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        presetStore.save(presets)
        return nil
    }

    func deletePreset(_ preset: PresetSnapshot) {
        if activePresetID == preset.id { stopAutoSend() }
        presets.removeAll { $0.id == preset.id }
        presetStore.save(presets)
    }

    func toggleLogging() {
        if case .recording = logStatus {
            pendingAutoStartLogging = false
            Task { await client.stopLogging() }
            return
        }
        guard let directory = chooseLogDirectory() else { return }
        let configuration = makeLogConfiguration(directory: directory)
        Task { await client.startLogging(configuration: configuration) }
    }

    func validateSendText() {
        guard !sendText.isEmpty else {
            sendValidationError = nil
            return
        }
        do {
            _ = try SendPayloadEncoder.encode(text: sendText, format: sendFormat, lineEnding: lineEnding, textEncoding: textEncoding)
            sendValidationError = nil
        } catch let error as ValidationError {
            sendValidationError = error
        } catch {
            sendValidationError = .invalidSetting(error.localizedDescription)
        }
    }

    func togglePause() {
        isPaused.toggle()
        if !isPaused {
            applyRecords(pausedRecordEvents)
            pausedRecordEvents.removeAll(keepingCapacity: true)
        }
    }

    func clearRecords() {
        consoleFeed.clear()
        pausedRecordEvents.removeAll(keepingCapacity: true)
        if hasVisibleRecords {
            hasVisibleRecords = false
        }
        Task { await client.clearRecords() }
    }

    func presentSearch(initialQuery: String? = nil) {
        if let initialQuery, !initialQuery.isEmpty {
            searchQuery = initialQuery
        } else if !isSearchPresented, let selected = selectedConsoleSingleLineText() {
            searchQuery = selected
        }
        isSearchPresented = true
        searchFocusRequestID &+= 1
    }

    func toggleSearch() {
        if isSearchPresented {
            dismissSearch()
        } else {
            presentSearch()
        }
    }

    func dismissSearch() {
        guard isSearchPresented else { return }
        isSearchPresented = false
    }

    func findNext() {
        if !isSearchPresented {
            presentSearch()
        }
        guard !searchQuery.isEmpty else { return }
        searchNavigationRequest = ConsoleSearchNavigation(id: searchNavigationRequest.id &+ 1, direction: .next)
    }

    func findPrevious() {
        if !isSearchPresented {
            presentSearch()
        }
        guard !searchQuery.isEmpty else { return }
        searchNavigationRequest = ConsoleSearchNavigation(id: searchNavigationRequest.id &+ 1, direction: .previous)
    }

    func updateSearchSnapshot(_ snapshot: ConsoleSearchSnapshot) {
        if searchMatchCount != snapshot.matchCount { searchMatchCount = snapshot.matchCount }
        if searchCurrentMatchIndex != snapshot.currentIndex { searchCurrentMatchIndex = snapshot.currentIndex }
        if searchIsTruncated != snapshot.isTruncated { searchIsTruncated = snapshot.isTruncated }
        if searchErrorMessage != snapshot.errorMessage { searchErrorMessage = snapshot.errorMessage }
    }

    private func selectedConsoleSingleLineText() -> String? {
        guard let textView = NSApp?.keyWindow?.firstResponder as? NSTextView,
              textView.accessibilityIdentifier() == "console.records" else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0, range.length <= 128 else { return nil }
        let string = textView.string as NSString
        guard NSMaxRange(range) <= string.length else { return nil }
        let substring = string.substring(with: range)
        guard !substring.contains(where: \.isNewline) else { return nil }
        return substring
    }

    func consume(_ event: SessionEvent) {
        switch event {
        case .portsChanged(let ports):
            for port in ports { knownPortNames[port.path] = port.displayName }
            if self.ports != ports { self.ports = ports }
            if configuration.path.isEmpty, let first = ports.first { configuration.path = first.path }
        case .stateChanged(let state):
            if sessionState != state { sessionState = state }
            if let activeConfiguration = state.configuration, pendingPortSelection == nil, configuration != activeConfiguration {
                configuration = activeConfiguration
            }
            if case .disconnected = state, let pendingPortSelection {
                configuration.path = pendingPortSelection
                self.pendingPortSelection = nil
            }
            switch state {
            case .connected:
                if autoStartLogging {
                    if case .inactive = logStatus {
                        pendingAutoStartLogging = false
                        startAutomaticLoggingIfPossible()
                    } else if case .recording = logStatus {
                        pendingAutoStartLogging = true
                    }
                }
            case .disconnected, .closing, .error, .reconnecting:
                pendingAutoStartLogging = false
            case .opening:
                break
            }
        case .recordsAppended(let records):
            if isPaused {
                pausedRecordEvents.append(contentsOf: records)
            } else {
                applyRecords(records)
            }
        case .statisticsChanged(let statistics):
            statisticsStore.update(statistics)
        case .logStatusChanged(let status):
            if logStatus != status { logStatus = status }
            if !isLogging { stopSecurityScopedDirectoryAccess() }
            if case .inactive = status, pendingAutoStartLogging, isConnected, autoStartLogging {
                pendingAutoStartLogging = false
                startAutomaticLoggingIfPossible()
            } else if case .recording = status {
                pendingAutoStartLogging = false
            }
        case .autoSendStatusChanged(let status):
            if autoSendStatus != status { autoSendStatus = status }
            if case .inactive = status { activePresetID = nil }
        case .latestErrorChanged(let error):
            if latestError != error { latestError = error }
        }
    }

    private func applyRecords(_ batch: [CommunicationRecord]) {
        guard !batch.isEmpty else { return }
        consoleFeed.append(batch, maximumRecords: maximumRecords)
        if !hasVisibleRecords, !consoleFeed.isEmpty {
            hasVisibleRecords = true
        }
    }

    private var repetitionCount: Int? {
        let value = autoRepetitionCountText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        return Int(value)
    }

    private func request(for preset: PresetSnapshot) throws -> SendRequest {
        try SendPayloadEncoder.encode(
            text: preset.content,
            format: preset.format,
            lineEnding: preset.lineEnding,
            textEncoding: textEncoding,
            source: .preset,
            presetSnapshot: preset
        )
    }

    func settingsDraft() -> AppPreferences {
        var preferences = preferencesStore.load()
        preferences.defaultConfiguration = configuration
        preferences.receiveFormat = receiveFormat
        preferences.sendFormat = sendFormat
        preferences.lineEnding = lineEnding
        preferences.showsTimestamps = showsTimestamps
        preferences.followsLatest = followsLatest
        preferences.showsPresets = showsPresets
        preferences.logFileNamePrefix = SafeFileName.sanitize(logFileNamePrefix)
        preferences.logFileFormat = logFileFormat
        preferences.appearance = appearance
        preferences.fontScale = fontScale
        preferences.consoleLineSpacing = consoleLineSpacing
        preferences.textEncoding = textEncoding
        preferences.hexPresentation = hexPresentation
        preferences.maximumRecords = maximumRecords
        preferences.maximumBytes = maximumBytes
        preferences.autoStartLogging = autoStartLogging
        preferences.logRotationMaximumBytes = logRotationMaximumBytes
        preferences.restoresLastConfiguration = restoresLastConfiguration
        preferences.restoresSendDraft = restoresSendDraft
        preferences.sendDraft = sendText
        preferences.autoIntervalMilliseconds = autoIntervalMilliseconds
        preferences.autoRepetitionCountText = autoRepetitionCountText
        return preferences
    }

    func applySettings(_ draft: AppPreferences) {
        var preferences = draft
        preferences.normalize()
        let stored = preferencesStore.load()
        // MCP settings are app-wide and owned by MCPBridgeController; never let
        // a per-window session save overwrite revoked permissions or rotated tokens.
        preferences.mcpSettings = stored.mcpSettings
        let previousDirectoryBookmark = stored.logDirectoryBookmark
        isApplyingSettings = true
        configuration = preferences.defaultConfiguration
        receiveFormat = preferences.receiveFormat
        sendFormat = preferences.sendFormat
        lineEnding = preferences.lineEnding
        showsTimestamps = preferences.showsTimestamps
        followsLatest = preferences.followsLatest
        showsPresets = preferences.showsPresets
        logFileNamePrefix = preferences.logFileNamePrefix
        logFileFormat = preferences.logFileFormat
        appearance = preferences.appearance
        fontScale = preferences.fontScale
        consoleLineSpacing = preferences.consoleLineSpacing
        textEncoding = preferences.textEncoding
        hexPresentation = preferences.hexPresentation
        maximumRecords = preferences.maximumRecords
        maximumBytes = preferences.maximumBytes
        autoStartLogging = preferences.autoStartLogging
        logRotationMaximumBytes = preferences.logRotationMaximumBytes
        restoresLastConfiguration = preferences.restoresLastConfiguration
        restoresSendDraft = preferences.restoresSendDraft
        sendText = preferences.sendDraft
        autoIntervalMilliseconds = preferences.autoIntervalMilliseconds
        autoRepetitionCountText = preferences.autoRepetitionCountText
        isApplyingSettings = false
        preferencesStore.save(preferences)
        applyRecordLimits()
        if previousDirectoryBookmark != preferences.logDirectoryBookmark, !isLogging {
            stopSecurityScopedDirectoryAccess()
        }
    }

    func logDirectoryDescription(for preferences: AppPreferences) -> String {
        preferences.logDirectoryPath ?? "尚未选择（开始记录时询问）"
    }

    func mcpDisplayContext() -> MCPSessionDisplayContext {
        let path = configuration.path
        let portName: String
        if path.isEmpty {
            portName = ""
        } else if let port = ports.first(where: { $0.path == path }) {
            portName = port.displayName
        } else {
            portName = URL(fileURLWithPath: path).lastPathComponent
        }
        return MCPSessionDisplayContext(
            portPath: path,
            portName: portName,
            baudRate: configuration.baudRate,
            receiveFormat: receiveFormat,
            textEncoding: textEncoding,
            hexPresentation: hexPresentation
        )
    }

    func selectSettingsLogDirectory(initialDirectoryPath: String? = nil) -> LogDirectorySelection? {
        let panel = makeLogDirectoryPanel(initialDirectoryPath: initialDirectoryPath)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return LogDirectorySelection(
            path: url.path,
            bookmark: makeSecurityScopedBookmark(for: url)
        )
    }

    private func applyRecordLimits() {
        Task { await client.updateRecordLimits(maximumRecords: maximumRecords, maximumBytes: maximumBytes) }
    }

    private func persistIfNeeded() {
        guard !isApplyingSettings else { return }
        preferencesStore.save(settingsDraft())
    }

    private func applyRecordLimitsIfNeeded() {
        guard !isApplyingSettings else { return }
        applyRecordLimits()
    }

    private var isLogging: Bool {
        if case .recording = logStatus { return true }
        return false
    }

    private func startAutomaticLoggingIfPossible() {
        guard let directory = resolvedLogDirectory() else {
            latestError = .validation(.invalidSetting("已开启自动记录，请先在设置中选择日志目录"))
            return
        }
        let configuration = makeLogConfiguration(directory: directory)
        Task { await client.startLogging(configuration: configuration) }
    }

    private func makeLogConfiguration(directory: URL) -> LogConfiguration {
        LogConfiguration(
            directory: directory,
            fileNamePrefix: logFileNamePrefix,
            portName: currentLogPortName,
            fileFormat: logFileFormat,
            rotationMaximumBytes: logRotationMaximumBytes,
            receiveDisplayFormat: receiveFormat,
            textEncoding: textEncoding,
            hexPresentation: hexPresentation
        )
    }

    private var currentLogPortName: String? {
        let path = configuration.path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        if let port = ports.first(where: { $0.path == path }) {
            return port.displayName
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func chooseLogDirectory() -> URL? {
        if let existing = resolvedLogDirectory() { return existing }
        let panel = makeLogDirectoryPanel(initialDirectoryPath: nil)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        storeLogDirectory(url)
        beginSecurityScopedDirectoryAccess(for: url)
        return url
    }

    private func makeLogDirectoryPanel(initialDirectoryPath: String?) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择日志目录"
        if let initialDirectoryPath {
            let url = URL(fileURLWithPath: initialDirectoryPath, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) {
                panel.directoryURL = url
            }
        }
        return panel
    }

    private func makeSecurityScopedBookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    private func resolvedLogDirectory() -> URL? {
        let preferences = preferencesStore.load()
        var bookmarkIsStale = false
        if let bookmark = preferences.logDirectoryBookmark,
           let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &bookmarkIsStale) {
            beginSecurityScopedDirectoryAccess(for: url)
            if bookmarkIsStale {
                storeLogDirectory(url)
            }
            return url
        }
        if let path = preferences.logDirectoryPath {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }

    private func storeLogDirectory(_ url: URL) {
        var preferences = preferencesStore.load()
        preferences.logDirectoryPath = url.path
        preferences.logDirectoryBookmark = makeSecurityScopedBookmark(for: url)
        preferencesStore.save(preferences)
    }

    private func beginSecurityScopedDirectoryAccess(for url: URL) {
        stopSecurityScopedDirectoryAccess()
        if url.startAccessingSecurityScopedResource() {
            activeSecurityScopedDirectory = url
        }
    }

    private func stopSecurityScopedDirectoryAccess() {
        activeSecurityScopedDirectory?.stopAccessingSecurityScopedResource()
        activeSecurityScopedDirectory = nil
    }
}
