import SwiftUI
import AppKit
import SerialCore

struct SessionView: View {
    @ObservedObject var model: SessionViewModel
    var mcpStatus: MCPServerStatus = .stopped
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            workspace
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .layoutPriority(1)
                .clipped()

            SessionStatusBar(model: model, statisticsStore: model.statisticsStore, mcpStatus: mcpStatus)
        }
        .background(Color.windowSurface)
        .background(WindowMinimumSizeBridge(minimumSize: NSSize(width: 980, height: 680)))
        .background(TitlebarGlyphBridge(systemImageName: "cable.connector"))
        .background(UITestWindowPlacementBridge())
        .toolbar { SessionToolbarContent(model: model) }
        .task { model.start() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.refreshPorts() }
        }
        .onDisappear { model.shutdown() }
        .focusedSceneObject(model)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.workspace")
    }

    @ViewBuilder
    private var workspace: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ReceiveConsole(model: model, feed: model.consoleFeed)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    SendEditor(model: model)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if model.showsPresets {
                    PresetInspector(model: model)
                        .frame(width: DesignTokens.inspectorWidth)
                        .frame(maxHeight: .infinity)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }

            if let error = model.sendValidationError {
                HStack(spacing: 0) {
                    Label(error.localizedDescription, systemImage: "exclamationmark.triangle.fill")
                        .appFont(.callout)
                        .foregroundStyle(Color.sessionError)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DesignTokens.contentInset)
                        .padding(.bottom, DesignTokens.compactSpacing)
                        .accessibilityIdentifier("send.validation-error")
                    if model.showsPresets {
                        Color.clear.frame(width: DesignTokens.inspectorWidth)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: model.showsPresets)
    }
}

private struct SessionToolbarContent: ToolbarContent {
    @ObservedObject var model: SessionViewModel
    @State private var showsAdvancedParameters = false

    var body: some ToolbarContent {
        SessionToolbarLeadingSpace()
        ToolbarItemGroup(placement: .primaryAction) {
            // A plain Picker in an NSToolbar does not reliably draw its selected
            // value on macOS 26/27, so the port and baud selectors are Menus with
            // an explicit label that always shows the current value.
            Menu {
                if model.isSelectedPortUnavailable {
                    Text("\(currentPortName) · \(L10n.portUnavailable)")
                    Divider()
                }
                if model.ports.isEmpty {
                    Text("—")
                } else {
                    ForEach(model.ports) { port in
                        Button(port.displayName) { model.selectPort(port.path) }
                    }
                }
            } label: {
                Text(model.isSelectedPortUnavailable ? "\(currentPortName) · \(L10n.portUnavailable)" : currentPortName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: DesignTokens.toolbarPortPickerWidth - 40, alignment: .leading)
            }
            .labelStyle(.titleOnly)
            .frame(width: DesignTokens.toolbarPortPickerWidth)
            .fixedSize()
            .appFont(.control)
            .controlSize(.regular)
            .disabled(model.isConfigurationLocked)
            .accessibilityLabel(L10n.port)
            .accessibilityValue(currentPortName)
            .accessibilityIdentifier("session.port-picker")
            .help(model.configuration.path.isEmpty ? L10n.port : model.configuration.path)

            Button(L10n.refresh, systemImage: "arrow.clockwise") { model.refreshPorts() }
                .labelStyle(.iconOnly)
                .toolbarIconControl()
                .disabled(model.isConfigurationLocked)
                .accessibilityLabel(L10n.refresh)
                .accessibilityIdentifier("session.refresh")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Menu {
                ForEach(BaudRateCatalog.rates(including: model.configuration.baudRate), id: \.self) { rate in
                    Button(BaudRateCatalog.label(for: rate)) { model.configuration.baudRate = rate }
                }
            } label: {
                Text(BaudRateCatalog.label(for: model.configuration.baudRate))
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 68, alignment: .leading)
            }
            .labelStyle(.titleOnly)
            .frame(minWidth: 104)
            .fixedSize()
            .appFont(.control)
            .controlSize(.regular)
            .disabled(model.isConfigurationLocked)
            .accessibilityLabel(L10n.baudRate)
            .accessibilityValue(BaudRateCatalog.label(for: model.configuration.baudRate))
            .accessibilityIdentifier("session.baud-rate")
            .disabled(model.isReconnecting)

            Button(parameterSummary, systemImage: "slider.horizontal.3") {
                showsAdvancedParameters.toggle()
            }
                .toolbarIconControl()
                .disabled(model.isConfigurationLocked)
                .disabled(model.isReconnecting)
                .popover(isPresented: $showsAdvancedParameters, arrowEdge: .bottom) {
                    AdvancedParametersPopover(configuration: $model.configuration)
                        .padding(DesignTokens.standardSpacing)
                        .sessionGlass(cornerRadius: DesignTokens.containerCornerRadius)
                }
                .accessibilityLabel(L10n.parameters)
                .accessibilityIdentifier("session.parameters")
                .help(L10n.advancedParameters)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button(L10n.presets, systemImage: "sidebar.trailing") { model.showsPresets.toggle() }
                .toolbarIconControl()
                .accessibilityIdentifier("session.presets-toggle")
                .help(model.showsPresets ? "隐藏预设检查器" : "显示预设检查器")

            Button(logButtonTitle, systemImage: logSymbol) { model.toggleLogging() }
                .toolbarIconControl()
                .accessibilityIdentifier("log.toggle")
                .help(logButtonTitle)
        }

        ToolbarItem(placement: .primaryAction) {
            connectionControl
        }
    }

    @ViewBuilder
    private var connectionControl: some View {
        switch model.sessionState {
        case .disconnected, .error:
            connectionButton.buttonStyle(.borderedProminent)
        case .connected, .closing:
            connectionButton.buttonStyle(.bordered).foregroundStyle(Color.sessionError).tint(Color.sessionError)
        case .opening, .reconnecting:
            connectionButton.buttonStyle(.bordered)
        }
    }

    private var connectionButton: some View {
        Button { model.connectOrDisconnect() } label: {
            Text(connectionButtonTitle)
                .lineLimit(1)
                .frame(minWidth: 48)
        }
        .controlSize(.regular)
        .frame(minHeight: DesignTokens.toolbarIconTargetSize)
        .fixedSize(horizontal: true, vertical: false)
        .appFont(.control)
        .accessibilityIdentifier("session.connect-button")
        .disabled(model.sessionState == .closing)
    }

    private var parameterSummary: String {
        let parity: String
        switch model.configuration.parity {
        case .none: parity = "N"
        case .even: parity = "E"
        case .odd: parity = "O"
        }
        return "\(model.configuration.dataBits.rawValue)\(parity)\(model.configuration.stopBits.rawValue)"
    }

    private var currentPortName: String {
        model.selectedPortName
    }

    private var connectionButtonTitle: String {
        switch model.sessionState {
        case .disconnected: L10n.connect
        case .opening: L10n.cancel
        case .connected, .closing: L10n.disconnect
        case .error: L10n.reconnect
        case .reconnecting: L10n.cancelReconnect
        }
    }

    private var logButtonTitle: String {
        if case .recording = model.logStatus { return "停止记录" }
        return "开始记录"
    }

    private var logSymbol: String {
        if case .recording = model.logStatus { return "stop.circle.fill" }
        return "record.circle"
    }
}

private struct SessionStatusBadge: View {
    let state: SessionState
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbolName)
                .symbolRenderingMode(.hierarchical)
                .accessibilityHidden(true)
            Text(title)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .appFont(.callout, weight: .medium)
        .frame(minHeight: 20)
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(color)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(title)
        .accessibilityValue(accessibilityState)
        .accessibilityIdentifier("session.connection-status")
    }

    private var color: Color {
        switch state {
        case .connected: .sessionConnected
        case .opening, .closing, .reconnecting: .sessionAttention
        case .error: .sessionError
        case .disconnected: .secondary
        }
    }

    private var symbolName: String {
        switch state {
        case .connected: "checkmark.circle.fill"
        case .opening, .closing, .reconnecting: "arrow.triangle.2.circlepath.circle.fill"
        case .error: "exclamationmark.circle.fill"
        case .disconnected: "circle.fill"
        }
    }

    private var accessibilityState: String {
        switch state {
        case .disconnected: "disconnected"
        case .opening: "opening"
        case .connected: "connected"
        case .closing: "closing"
        case .error: "error"
        case .reconnecting: "reconnecting"
        }
    }
}

private struct AdvancedParametersPopover: View {
    @Binding var configuration: SerialConfiguration
    @Environment(\.appFontScale) private var fontScale

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.standardSpacing) {
            Text(L10n.advancedParameters).appFont(.headline)
            Picker(L10n.dataBits, selection: $configuration.dataBits) {
                ForEach(SerialConfiguration.DataBits.allCases, id: \.self) { bits in Text("\(bits.rawValue)").tag(bits) }
            }
            .accessibilityIdentifier("session.data-bits")
            Picker(L10n.parity, selection: $configuration.parity) {
                ForEach(SerialConfiguration.Parity.allCases, id: \.self) { parity in Text(parity.rawValue.uppercased()).tag(parity) }
            }
            .accessibilityIdentifier("session.parity")
            Picker(L10n.stopBits, selection: $configuration.stopBits) {
                ForEach(SerialConfiguration.StopBits.allCases, id: \.self) { bits in Text("\(bits.rawValue)").tag(bits) }
            }
            .accessibilityIdentifier("session.stop-bits")
            Picker(L10n.flowControl, selection: $configuration.flowControl) {
                ForEach(SerialConfiguration.FlowControl.allCases, id: \.self) { flow in
                    Text(flow == .none ? L10n.none : L10n.hardware).tag(flow)
                }
            }
            .accessibilityIdentifier("session.flow-control")
        }
        .appFont(.control)
        .frame(width: 220 * max(1, fontScale.multiplier))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.advanced-parameters")
    }
}

private struct ReceiveConsole: View {
    @ObservedObject var model: SessionViewModel
    @ObservedObject var feed: ConsoleFeedStore
    @Environment(\.appFontScale) private var fontScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let revision = feed.revision
        VStack(spacing: 0) {
            ConsoleToolbar(model: model, feed: feed)

            if model.isPaused {
                HStack {
                    Image(systemName: "pause.circle.fill")
                    Text(L10n.pausedBanner)
                    Spacer()
                    Button(L10n.resume) { model.togglePause() }
                }
                .appFont(.callout)
                .foregroundStyle(Color.sessionAttention)
                .padding(.horizontal, DesignTokens.contentInset)
                .padding(.vertical, 6)
                .background(Color.sessionAttention.opacity(0.1))
                .zIndex(1)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("console.paused-banner")
            }

            ZStack {
                ConsoleTextView(
                    records: feed.records,
                    trimmedOffset: feed.trimmedOffset,
                    clearGeneration: feed.clearGeneration,
                    revision: revision,
                    format: model.receiveFormat,
                    showsTimestamp: model.showsTimestamps,
                    textEncoding: model.textEncoding,
                    hexPresentation: model.hexPresentation,
                    fontSize: DesignTokens.monoFontSize(scale: fontScale),
                    lineSpacing: model.consoleLineSpacing.points,
                    followsLatest: model.followsLatest && !model.isPaused && !(model.isSearchPresented && !model.searchQuery.isEmpty),
                    isSearchPresented: model.isSearchPresented,
                    searchQuery: model.searchQuery,
                    searchOptions: model.searchOptions,
                    searchNavigation: model.searchNavigationRequest,
                    onSearchSnapshotChanged: { snapshot in
                        model.updateSearchSnapshot(snapshot)
                    }
                )

                if feed.isEmpty && !model.isPaused {
                    VStack(spacing: DesignTokens.compactSpacing) {
                        Image(systemName: "text.line.first.and.arrowtriangle.forward")
                            .appFont(.title)
                            .accessibilityHidden(true)
                        Text(model.isConnected ? L10n.waitingForData : L10n.noRecords)
                            .appFont(.callout)
                    }
                    .foregroundStyle(.secondary)
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                if model.isSearchPresented {
                    ConsoleSearchBar(model: model)
                        .padding(.top, DesignTokens.compactSpacing)
                        .padding(.trailing, DesignTokens.standardSpacing)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: model.isSearchPresented)
            .onExitCommand {
                if model.isSearchPresented {
                    model.dismissSearch()
                }
            }
            .sessionGroupSurface()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("console.surface")
            .padding(.horizontal, DesignTokens.contentInset)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ConsoleSearchBar: View {
    @ObservedObject var model: SessionViewModel
    @Environment(\.appFontScale) private var fontScale

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                ConsoleSearchField(
                    text: $model.searchQuery,
                    placeholder: L10n.searchPlaceholder,
                    fontSize: AppFontRole.control.baseSize * fontScale.multiplier,
                    focusRequestID: model.searchFocusRequestID,
                    onNext: { model.findNext() },
                    onPrevious: { model.findPrevious() },
                    onClose: { model.dismissSearch() }
                )
                .frame(width: 180 * max(1, fontScale.multiplier), height: max(20, 20 * fontScale.multiplier))

                if !model.searchQuery.isEmpty {
                    Button {
                        model.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("清除搜索内容")
                    .accessibilityIdentifier("console.search.clear")
                }
            }
            .padding(.horizontal, DesignTokens.compactSpacing)
            .padding(.vertical, 4)
            .containerSurface(cornerRadius: DesignTokens.controlCornerRadius)

            HStack(spacing: 2) {
                SearchOptionToggleButton(
                    title: "Aa",
                    isOn: $model.searchCaseSensitive,
                    accessibilityLabel: L10n.searchCaseSensitive,
                    identifier: "console.search.case-sensitive"
                )
                SearchOptionToggleButton(
                    title: ".*",
                    isOn: $model.searchUsesRegex,
                    accessibilityLabel: L10n.searchRegex,
                    identifier: "console.search.regex"
                )
            }

            if !model.searchStatusText.isEmpty {
                Text(model.searchStatusText)
                    .appFont(.callout)
                    .monospacedDigit()
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 48, alignment: .trailing)
                    .help(model.searchErrorMessage ?? model.searchStatusText)
                    .accessibilityIdentifier("console.search.count")
            }

            PanelDivider(axis: .vertical)
                .frame(height: 16)

            HStack(spacing: 2) {
                Button { model.findPrevious() } label: {
                    Image(systemName: "chevron.up")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .disabled(!model.hasSearchMatches)
                .help("\(L10n.searchPrevious) (⇧↵ / ⇧⌘G)")
                .accessibilityLabel(L10n.searchPrevious)
                .accessibilityIdentifier("console.search.previous")

                Button { model.findNext() } label: {
                    Image(systemName: "chevron.down")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .disabled(!model.hasSearchMatches)
                .help("\(L10n.searchNext) (↵ / ⌘G)")
                .accessibilityLabel(L10n.searchNext)
                .accessibilityIdentifier("console.search.next")

                Button { model.dismissSearch() } label: {
                    Image(systemName: "xmark")
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .help("\(L10n.searchClose) (Esc)")
                .accessibilityLabel(L10n.searchClose)
                .accessibilityIdentifier("console.search.close")
            }
        }
        .appFont(.control)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .sessionGlass(cornerRadius: DesignTokens.containerCornerRadius)
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.containerCornerRadius, style: .continuous)
                .strokeBorder(Color.panelSeparator)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("console.search.bar")
    }

    private var statusColor: Color {
        if model.searchErrorMessage != nil { return .sessionError }
        if !model.searchQuery.isEmpty && !model.hasSearchMatches { return .sessionAttention }
        return .secondary
    }
}

private struct SearchOptionToggleButton: View {
    let title: String
    @Binding var isOn: Bool
    let accessibilityLabel: String
    let identifier: String

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Text(verbatim: title)
                .appFont(.callout, weight: .medium)
                .monospaced()
                .frame(minWidth: 24, minHeight: 22)
                .padding(.horizontal, 4)
                .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                        .fill(isOn ? Color.accentColor.opacity(0.16) : Color.clear)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: DesignTokens.controlCornerRadius, style: .continuous)
                        .strokeBorder(isOn ? Color.accentColor.opacity(0.55) : Color.clear)
                }
        }
        .buttonStyle(.plain)
        .help(accessibilityLabel)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isOn ? "on" : "off")
        .accessibilityIdentifier(identifier)
    }
}

private struct ConsoleSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let fontSize: CGFloat
    let focusRequestID: Int
    let onNext: () -> Void
    let onPrevious: () -> Void
    let onClose: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.delegate = context.coordinator
        field.placeholderString = placeholder
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingHead
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.font = NSFont.systemFont(ofSize: fontSize)
        field.setAccessibilityIdentifier("console.search.field")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.placeholderString = placeholder
        field.font = NSFont.systemFont(ofSize: fontSize)
        if !context.coordinator.isEditing, field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.lastFocusRequestID != focusRequestID {
            context.coordinator.lastFocusRequestID = focusRequestID
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                if window.firstResponder !== field.currentEditor() {
                    window.makeFirstResponder(field)
                }
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ConsoleSearchField
        var isEditing = false
        var lastFocusRequestID = -1

        init(_ parent: ConsoleSearchField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            isEditing = true
            parent.text = field.stringValue
            isEditing = false
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    parent.onPrevious()
                } else {
                    parent.onNext()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.onClose()
                return true
            }
            return false
        }
    }
}

private struct ConsoleToolbar: View {
    @Environment(\.appFontScale) private var fontScale
    @ObservedObject var model: SessionViewModel
    @ObservedObject var feed: ConsoleFeedStore

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.standardSpacing) {
                recordControls
                Spacer(minLength: 0)
                recordCount
                displayOptions
            }
            VStack(alignment: .leading, spacing: DesignTokens.compactSpacing) {
                HStack {
                    recordControls
                    Spacer(minLength: 0)
                }
                HStack {
                    recordCount
                    Spacer(minLength: 0)
                    displayOptions
                }
            }
            .padding(.vertical, DesignTokens.compactSpacing)
        }
        .padding(.horizontal, DesignTokens.contentInset)
        .frame(minHeight: DesignTokens.barHeight)
        .appFont(.control)
        .controlSize(.regular)
        .lineLimit(1)
    }

    private var recordControls: some View {
        HStack(spacing: DesignTokens.standardSpacing) {
            Text(L10n.records).appFont(.headline)
            Picker("", selection: Binding(
                get: { model.receiveFormat },
                set: { format in
                    Task { @MainActor in
                        guard model.receiveFormat != format else { return }
                        model.receiveFormat = format
                    }
                }
            )) {
                Text("ASCII").tag(DisplayFormat.ascii)
                Text("HEX").tag(DisplayFormat.hex)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120 * max(1, fontScale.multiplier))
            .accessibilityLabel("接收显示格式")
            .accessibilityIdentifier("console.display-format")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var displayOptions: some View {
        HStack(spacing: DesignTokens.compactSpacing) {
            HStack(spacing: DesignTokens.standardSpacing) {
                Toggle(L10n.timestamp, isOn: $model.showsTimestamps)
                    .accessibilityIdentifier("console.timestamps")
                Toggle(L10n.follow, isOn: $model.followsLatest)
                    .accessibilityIdentifier("console.follow")
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            .labelStyle(.titleOnly)
            PanelDivider(axis: .vertical).frame(height: 16)
            Button(L10n.find, systemImage: "magnifyingglass") { model.toggleSearch() }
                .accessibilityIdentifier("console.search")
                .help("\(L10n.find) (⌘F)")
            Button(model.isPaused ? L10n.resume : L10n.pause, systemImage: model.isPaused ? "play.fill" : "pause.fill") { model.togglePause() }
                .accessibilityIdentifier("console.pause")
                .help(model.isPaused ? L10n.resume : L10n.pause)
            Button(L10n.clear, systemImage: "trash") { model.clearRecords() }
                .disabled(feed.isEmpty)
                .accessibilityIdentifier("console.clear")
                .help(L10n.clear)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var recordCount: some View {
        Text("\(feed.count) 条")
            .foregroundStyle(.secondary)
            .appFont(.callout)
            .fixedSize(horizontal: true, vertical: false)
    }
}

private struct ConsoleLine {
    let timestamp: Date
    let direction: RecordDirection
    let source: SendSource?
    let text: String
}

/// Assembles a byte stream into display lines. ASCII/GB18030 data is buffered
/// until a newline so a device line is not split across rows by arrival timing;
/// HEX mode emits one line per record.
private struct ConsoleLineAssembler {
    private var pendingBytes: [UInt8] = []
    private var pendingTimestamp = Date.distantPast
    private var pendingDirection: RecordDirection = .received

    mutating func reset() {
        pendingBytes.removeAll(keepingCapacity: true)
        pendingTimestamp = .distantPast
        pendingDirection = .received
    }

    mutating func consume(
        _ record: CommunicationRecord,
        format: DisplayFormat,
        encoding: TextEncodingPreference,
        hexPresentation: HexPresentation
    ) -> [ConsoleLine] {
        if format == .hex {
            let text = HexCodec.encode(record.rawBytes, presentation: hexPresentation)
            return text.isEmpty ? [] : [ConsoleLine(timestamp: record.timestamp, direction: record.direction, source: record.source, text: text)]
        }
        if record.direction == .transmitted {
            let text = Self.trim(TextPayloadCodec.decodeForDisplay(record.rawBytes, encoding: encoding))
            return [ConsoleLine(timestamp: record.timestamp, direction: .transmitted, source: record.source, text: text)]
        }

        if pendingBytes.isEmpty {
            pendingTimestamp = record.timestamp
            pendingDirection = .received
        }
        pendingBytes.append(contentsOf: record.rawBytes)

        var lines: [ConsoleLine] = []
        var cursor = 0
        while cursor < pendingBytes.count,
              let newlineIndex = pendingBytes[cursor...].firstIndex(of: 0x0A) {
            let lineBytes = pendingBytes[cursor..<newlineIndex]
            cursor = newlineIndex + 1
            let text = Self.trim(TextPayloadCodec.decodeForDisplay(Data(lineBytes), encoding: encoding))
            lines.append(ConsoleLine(timestamp: pendingTimestamp, direction: pendingDirection, source: nil, text: text))
            if cursor < pendingBytes.count {
                pendingTimestamp = record.timestamp
                pendingDirection = .received
            }
        }
        if cursor > 0 {
            pendingBytes.removeFirst(cursor)
        }
        return lines
    }

    func pendingLine(format: DisplayFormat, encoding: TextEncodingPreference) -> ConsoleLine? {
        guard format != .hex, !pendingBytes.isEmpty else { return nil }
        let text = TextPayloadCodec.decodeForDisplay(Data(pendingBytes), encoding: encoding)
        let timestamp = pendingTimestamp == .distantPast ? Date() : pendingTimestamp
        return ConsoleLine(timestamp: timestamp, direction: pendingDirection, source: nil, text: text)
    }

    private static func trim(_ text: String) -> String {
        var result = text
        while result.hasSuffix("\r") || result.hasSuffix("\n") { result.removeLast() }
        return result
    }
}

/// Single-selectable NSTextView console. Unlike per-row SwiftUI text, it offers
/// native wrapping and cross-line selection/copy, and appends incrementally.
private struct ConsoleTextView: NSViewRepresentable {
    let records: [CommunicationRecord]
    let trimmedOffset: Int
    let clearGeneration: Int
    let revision: Int
    let format: DisplayFormat
    let showsTimestamp: Bool
    let textEncoding: TextEncodingPreference
    let hexPresentation: HexPresentation
    let fontSize: Double
    let lineSpacing: CGFloat
    let followsLatest: Bool
    let isSearchPresented: Bool
    let searchQuery: String
    let searchOptions: ConsoleSearchOptions
    let searchNavigation: ConsoleSearchNavigation
    let onSearchSnapshotChanged: @MainActor (ConsoleSearchSnapshot) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        let textView = (scrollView.documentView as? NSTextView) ?? NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        // Avoid relaying out the entire (potentially huge) document on each append.
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.setAccessibilityIdentifier("console.records")
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.onSearchSnapshotChanged = onSearchSnapshotChanged
        context.coordinator.update(
            records: records,
            trimmedOffset: trimmedOffset,
            clearGeneration: clearGeneration,
            format: format,
            showsTimestamp: showsTimestamp,
            textEncoding: textEncoding,
            hexPresentation: hexPresentation,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            followsLatest: followsLatest,
            isSearchPresented: isSearchPresented,
            searchQuery: searchQuery,
            searchOptions: searchOptions,
            searchNavigation: searchNavigation
        )
    }

    @MainActor
    final class Coordinator {
        private static let searchMatchHighlightColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor.systemYellow.withAlphaComponent(0.26)
                : NSColor.systemYellow.withAlphaComponent(0.32)
        }
        private static let searchActiveHighlightColor = NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor.systemOrange.withAlphaComponent(0.68)
                : NSColor.systemOrange.withAlphaComponent(0.55)
        }

        weak var textView: NSTextView?
        var onSearchSnapshotChanged: (@MainActor (ConsoleSearchSnapshot) -> Void)?
        private var assembler = ConsoleLineAssembler()
        private var renderPlanner = ConsoleRenderPlanner()
        private var committedLength = 0
        private var scrollScheduled = false
        private var lastFollowsLatest = false
        private var isSearchActive = false
        private var searchMatches: [NSRange] = []
        private var currentMatchIndex: Int?
        private var searchIsTruncated = false
        private var searchErrorMessage: String?
        private var lastSearchSignature = ""
        private var lastNavigationID = 0
        private var lastReportedSnapshot: ConsoleSearchSnapshot?
        private var pendingSearchWorkItem: DispatchWorkItem?
        private var pendingSearchAnchorLocation: Int?
        /// Soft cap on rendered characters; trim moderate chunks from the top to avoid giant TextKit relayouts.
        private let maximumCharacters = 800_000
        private let trimmedRetentionCharacters = 600_000
        private let formatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss.SSS"
            return formatter
        }()

        func update(
            records: [CommunicationRecord],
            trimmedOffset: Int,
            clearGeneration: Int,
            format: DisplayFormat,
            showsTimestamp: Bool,
            textEncoding: TextEncodingPreference,
            hexPresentation: HexPresentation,
            fontSize: Double,
            lineSpacing: CGFloat,
            followsLatest: Bool,
            isSearchPresented: Bool,
            searchQuery: String,
            searchOptions: ConsoleSearchOptions,
            searchNavigation: ConsoleSearchNavigation
        ) {
            guard let textView else { return }
            let key = "\(format.rawValue)|\(showsTimestamp)|\(textEncoding.rawValue)|\(hexPresentation.separator.rawValue)|\(hexPresentation.usesUppercase)|\(fontSize)|\(lineSpacing)"
            let action = renderPlanner.plan(
                renderKey: key,
                clearGeneration: clearGeneration,
                trimmedOffset: trimmedOffset,
                recordCount: records.count
            )

            var didRebuild = false
            var didAppend = false
            var trimmedLength = 0

            switch action {
            case .none:
                break
            case .append(let localStart):
                let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = lineSpacing
                trimmedLength = append(
                    records[localStart...],
                    into: textView,
                    font: font,
                    paragraph: paragraph,
                    format: format,
                    showsTimestamp: showsTimestamp,
                    textEncoding: textEncoding,
                    hexPresentation: hexPresentation
                )
                didAppend = true
            case .rebuild:
                let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = lineSpacing
                trimmedLength = rebuild(
                    records,
                    into: textView,
                    font: font,
                    paragraph: paragraph,
                    format: format,
                    showsTimestamp: showsTimestamp,
                    textEncoding: textEncoding,
                    hexPresentation: hexPresentation
                )
                didRebuild = true
            }

            updateSearch(
                isPresented: isSearchPresented,
                query: searchQuery,
                options: searchOptions,
                navigation: searchNavigation,
                textRebuilt: didRebuild,
                textAppended: didAppend,
                trimmedLength: trimmedLength,
                into: textView
            )

            if followsLatest && (didAppend || didRebuild || !lastFollowsLatest) {
                scheduleScrollToEnd()
            }
            lastFollowsLatest = followsLatest
        }

        private func updateSearch(
            isPresented: Bool,
            query: String,
            options: ConsoleSearchOptions,
            navigation: ConsoleSearchNavigation,
            textRebuilt: Bool,
            textAppended: Bool,
            trimmedLength: Int,
            into textView: NSTextView
        ) {
            guard isPresented else {
                cancelPendingSearch()
                if isSearchActive || !searchMatches.isEmpty || !lastSearchSignature.isEmpty {
                    clearSearchHighlights(in: textView)
                    searchMatches = []
                    currentMatchIndex = nil
                    searchIsTruncated = false
                    searchErrorMessage = nil
                    lastSearchSignature = ""
                    isSearchActive = false
                    reportSnapshotIfNeeded(.empty)
                }
                lastNavigationID = navigation.id
                return
            }

            isSearchActive = true
            let signature = "\(query)|\(options.isCaseSensitive)|\(options.usesRegularExpression)"
            let queryChanged = signature != lastSearchSignature
            let navigationTriggered = navigation.id != lastNavigationID

            if query.isEmpty {
                cancelPendingSearch()
                lastSearchSignature = signature
                lastNavigationID = navigation.id
                if !searchMatches.isEmpty || searchErrorMessage != nil {
                    clearSearchHighlights(in: textView)
                }
                searchMatches = []
                currentMatchIndex = nil
                searchIsTruncated = false
                searchErrorMessage = nil
                reportSnapshotIfNeeded(.empty)
                return
            }

            if queryChanged || textRebuilt {
                cancelPendingSearch()
                lastSearchSignature = signature
                lastNavigationID = navigation.id
                let preserveAnchor = !queryChanged ? activeMatchLocation(adjustedBy: trimmedLength) : nil
                performSearch(
                    in: textView,
                    query: query,
                    options: options,
                    anchorLocation: preserveAnchor,
                    shouldScrollToActive: queryChanged || navigationTriggered,
                    showIndicator: navigationTriggered
                )
                return
            }

            if navigationTriggered {
                lastNavigationID = navigation.id
                if pendingSearchWorkItem != nil {
                    let anchor = pendingSearchAnchorLocation ?? activeMatchLocation(adjustedBy: trimmedLength)
                    cancelPendingSearch()
                    performSearch(
                        in: textView,
                        query: query,
                        options: options,
                        anchorLocation: anchor,
                        shouldScrollToActive: false,
                        showIndicator: false
                    )
                }
                navigate(direction: navigation.direction, in: textView)
                return
            }

            if textAppended {
                let anchor = pendingSearchAnchorLocation.map { max(0, $0 - trimmedLength) }
                    ?? activeMatchLocation(adjustedBy: trimmedLength)
                scheduleSearch(in: textView, query: query, options: options, anchorLocation: anchor)
            }
        }

        private func scheduleSearch(
            in textView: NSTextView,
            query: String,
            options: ConsoleSearchOptions,
            anchorLocation: Int?
        ) {
            pendingSearchWorkItem?.cancel()
            pendingSearchAnchorLocation = anchorLocation
            let work = DispatchWorkItem { [weak self, weak textView] in
                guard let self, let textView else { return }
                let anchor = self.pendingSearchAnchorLocation
                self.pendingSearchWorkItem = nil
                self.pendingSearchAnchorLocation = nil
                guard self.isSearchActive else { return }
                self.performSearch(
                    in: textView,
                    query: query,
                    options: options,
                    anchorLocation: anchor,
                    shouldScrollToActive: false,
                    showIndicator: false
                )
            }
            pendingSearchWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }

        private func cancelPendingSearch() {
            pendingSearchWorkItem?.cancel()
            pendingSearchWorkItem = nil
            pendingSearchAnchorLocation = nil
        }

        private func activeMatchLocation(adjustedBy trimmedLength: Int) -> Int? {
            guard let index = currentMatchIndex, index >= 0, index < searchMatches.count else { return nil }
            return max(0, searchMatches[index].location - trimmedLength)
        }

        private func performSearch(
            in textView: NSTextView,
            query: String,
            options: ConsoleSearchOptions,
            anchorLocation: Int?,
            shouldScrollToActive: Bool,
            showIndicator: Bool
        ) {
            let result = ConsoleSearchEngine.search(in: textView.string, query: query, options: options)
            searchMatches = result.matches
            searchIsTruncated = result.isTruncated
            searchErrorMessage = result.errorMessage

            if searchMatches.isEmpty {
                currentMatchIndex = nil
            } else if let anchorLocation {
                currentMatchIndex = searchMatches.firstIndex(where: { $0.location >= anchorLocation }) ?? (searchMatches.count - 1)
            } else {
                currentMatchIndex = preferredMatchIndex(in: searchMatches, textView: textView)
            }

            applySearchHighlights(in: textView)
            if shouldScrollToActive, let index = currentMatchIndex, index < searchMatches.count {
                let range = searchMatches[index]
                textView.scrollRangeToVisible(range)
                if showIndicator {
                    textView.showFindIndicator(for: range)
                }
            }
            reportCurrentSnapshot()
        }

        private func preferredMatchIndex(in matches: [NSRange], textView: NSTextView) -> Int {
            guard let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return 0 }
            let visibleRect = textView.visibleRect
            let glyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: container)
            let visibleCharRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            return matches.firstIndex(where: { $0.location >= visibleCharRange.location }) ?? 0
        }

        private func navigate(direction: ConsoleSearchNavigation.Direction, in textView: NSTextView) {
            guard let nextIndex = ConsoleSearchEngine.stepIndex(
                current: currentMatchIndex,
                count: searchMatches.count,
                direction: direction
            ) else { return }
            let previousIndex = currentMatchIndex
            currentMatchIndex = nextIndex

            if let layoutManager = textView.layoutManager, let storage = textView.textStorage {
                let length = storage.length
                if let previousIndex, previousIndex >= 0, previousIndex < searchMatches.count {
                    let previousRange = searchMatches[previousIndex]
                    if NSMaxRange(previousRange) <= length {
                        layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.searchMatchHighlightColor, forCharacterRange: previousRange)
                    }
                }
                let activeRange = searchMatches[nextIndex]
                if NSMaxRange(activeRange) <= length {
                    layoutManager.addTemporaryAttribute(.backgroundColor, value: Self.searchActiveHighlightColor, forCharacterRange: activeRange)
                    textView.scrollRangeToVisible(activeRange)
                    textView.showFindIndicator(for: activeRange)
                }
            }
            reportCurrentSnapshot()
        }

        private func clearSearchHighlights(in textView: NSTextView) {
            guard let layoutManager = textView.layoutManager,
                  let storage = textView.textStorage,
                  storage.length > 0 else { return }
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: storage.length))
        }

        private func applySearchHighlights(in textView: NSTextView) {
            clearSearchHighlights(in: textView)
            guard let layoutManager = textView.layoutManager,
                  let storage = textView.textStorage else { return }
            let length = storage.length
            for (index, range) in searchMatches.enumerated() {
                guard NSMaxRange(range) <= length else { continue }
                let color = (index == currentMatchIndex) ? Self.searchActiveHighlightColor : Self.searchMatchHighlightColor
                layoutManager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
            }
        }

        private func reportCurrentSnapshot() {
            let snapshot = ConsoleSearchSnapshot(
                matchCount: searchMatches.count,
                currentIndex: currentMatchIndex,
                isTruncated: searchIsTruncated,
                errorMessage: searchErrorMessage
            )
            reportSnapshotIfNeeded(snapshot)
        }

        private func reportSnapshotIfNeeded(_ snapshot: ConsoleSearchSnapshot) {
            guard snapshot != lastReportedSnapshot else { return }
            lastReportedSnapshot = snapshot
            DispatchQueue.main.async { [weak self] in
                self?.onSearchSnapshotChanged?(snapshot)
            }
        }

        /// Coalesce follow-scrolling to at most once per runloop turn and never
        /// steal the scroll position while the user is selecting text.
        private func scheduleScrollToEnd() {
            guard !scrollScheduled else { return }
            scrollScheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scrollScheduled = false
                guard let textView = self.textView else { return }
                guard textView.selectedRange().length == 0 else { return }
                textView.scrollToEndOfDocument(nil)
            }
        }

        @discardableResult
        private func trimIfNeeded(_ storage: NSTextStorage) -> Int {
            guard storage.length > maximumCharacters else { return 0 }
            let target = max(0, storage.length - trimmedRetentionCharacters)
            let string = storage.string as NSString
            var cut = target
            let searchRange = NSRange(location: target, length: min(4_096, string.length - target))
            let newline = string.range(of: "\n", options: [], range: searchRange)
            if newline.location != NSNotFound {
                cut = newline.location + newline.length
            }
            storage.deleteCharacters(in: NSRange(location: 0, length: cut))
            committedLength = max(0, committedLength - cut)
            return cut
        }

        private func rebuild(
            _ records: [CommunicationRecord],
            into textView: NSTextView,
            font: NSFont,
            paragraph: NSParagraphStyle,
            format: DisplayFormat,
            showsTimestamp: Bool,
            textEncoding: TextEncodingPreference,
            hexPresentation: HexPresentation
        ) -> Int {
            assembler.reset()
            let directionFont = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold)
            let complete = NSMutableAttributedString()
            for record in records {
                for line in assembler.consume(record, format: format, encoding: textEncoding, hexPresentation: hexPresentation) {
                    complete.append(attributed(line, font: font, directionFont: directionFont, paragraph: paragraph, showsTimestamp: showsTimestamp))
                }
            }
            let storage = textView.textStorage!
            storage.beginEditing()
            storage.setAttributedString(complete)
            committedLength = storage.length
            if let pending = assembler.pendingLine(format: format, encoding: textEncoding) {
                storage.append(attributed(pending, font: font, directionFont: directionFont, paragraph: paragraph, showsTimestamp: showsTimestamp))
            }
            let trimmed = trimIfNeeded(storage)
            storage.endEditing()
            return trimmed
        }

        private func append(
            _ newRecords: ArraySlice<CommunicationRecord>,
            into textView: NSTextView,
            font: NSFont,
            paragraph: NSParagraphStyle,
            format: DisplayFormat,
            showsTimestamp: Bool,
            textEncoding: TextEncodingPreference,
            hexPresentation: HexPresentation
        ) -> Int {
            let directionFont = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold)
            let complete = NSMutableAttributedString()
            for record in newRecords {
                for line in assembler.consume(record, format: format, encoding: textEncoding, hexPresentation: hexPresentation) {
                    complete.append(attributed(line, font: font, directionFont: directionFont, paragraph: paragraph, showsTimestamp: showsTimestamp))
                }
            }
            let storage = textView.textStorage!
            storage.beginEditing()
            storage.replaceCharacters(
                in: NSRange(location: committedLength, length: storage.length - committedLength),
                with: complete
            )
            committedLength += complete.length
            if let pending = assembler.pendingLine(format: format, encoding: textEncoding) {
                storage.append(attributed(pending, font: font, directionFont: directionFont, paragraph: paragraph, showsTimestamp: showsTimestamp))
            }
            let trimmed = trimIfNeeded(storage)
            storage.endEditing()
            return trimmed
        }

        private func attributed(
            _ line: ConsoleLine,
            font: NSFont,
            directionFont: NSFont,
            paragraph: NSParagraphStyle,
            showsTimestamp: Bool
        ) -> NSAttributedString {
            let result = NSMutableAttributedString()
            if showsTimestamp {
                result.append(NSAttributedString(
                    string: formatter.string(from: line.timestamp) + " ",
                    attributes: [.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.secondaryLabelColor]
                ))
            }
            let directionColor = NSColor(line.direction == .received ? Color.sessionReceive : Color.sessionTransmit)
            let directionLabel = (line.direction == .transmitted && line.source == .mcp) ? "TX [AI] " : "\(line.direction.rawValue) "
            result.append(NSAttributedString(
                string: directionLabel,
                attributes: [.font: directionFont, .paragraphStyle: paragraph, .foregroundColor: directionColor]
            ))
            result.append(NSAttributedString(
                string: line.text + "\n",
                attributes: [.font: font, .paragraphStyle: paragraph, .foregroundColor: NSColor.labelColor]
            ))
            return result
        }
    }
}

private struct SendEditor: View {
    @ObservedObject var model: SessionViewModel
    @Environment(\.appFontScale) private var fontScale

    var body: some View {
        VStack(spacing: 0) {
            SendToolbar(model: model)

            ZStack(alignment: .topLeading) {
                PlainTextEditor(
                    text: $model.sendText,
                    isEditable: model.isConnected,
                    fontSize: DesignTokens.monoFontSize(scale: fontScale),
                    accessibilityIdentifier: "send.editor"
                )
                .accessibilityLabel(L10n.send)

                if model.sendText.isEmpty {
                    Text(model.isConnected ? L10n.sendPlaceholder : L10n.connectToSend)
                        .appFont(.mono)
                        .foregroundStyle(.secondary)
                        .padding(PlainTextEditor.textInset)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: DesignTokens.sendEditorHeight)
            .sessionGroupSurface()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("send.surface")
            .padding(.horizontal, DesignTokens.contentInset)

            SendActions(model: model)
                .padding(.horizontal, DesignTokens.contentInset)
                .padding(.top, DesignTokens.compactSpacing)
        }
        .padding(.bottom, DesignTokens.panelVerticalSpacing)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("send.editor-container")
    }
}

private struct SendToolbar: View {
    @ObservedObject var model: SessionViewModel
    @Environment(\.appFontScale) private var fontScale

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.standardSpacing) {
                formatControls
                Spacer(minLength: 0)
                autoSendStatus
            }
            VStack(alignment: .leading, spacing: DesignTokens.compactSpacing) {
                HStack {
                    formatControls
                    Spacer(minLength: 0)
                }
                HStack {
                    Spacer(minLength: 0)
                    autoSendStatus
                }
            }
        }
        .appFont(.control)
        .controlSize(.regular)
        .lineLimit(1)
        .padding(.horizontal, DesignTokens.contentInset)
        .padding(.vertical, DesignTokens.compactSpacing)
        .frame(minHeight: DesignTokens.barHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("send.toolbar")
    }

    private var formatControls: some View {
        HStack(spacing: DesignTokens.standardSpacing) {
            Text(L10n.sendData).appFont(.headline)
            Picker("", selection: Binding(
                get: { model.sendFormat },
                set: { format in
                    Task { @MainActor in
                        guard model.sendFormat != format else { return }
                        model.sendFormat = format
                    }
                }
            )) {
                Text("ASCII").tag(DisplayFormat.ascii)
                Text("HEX").tag(DisplayFormat.hex)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120 * max(1, fontScale.multiplier))
            .accessibilityLabel(L10n.sendFormat)
            .accessibilityIdentifier("send.format")
            Menu {
                Button(L10n.none) { model.lineEnding = .none }
                Button("CR") { model.lineEnding = .cr }
                Button("LF") { model.lineEnding = .lf }
                Button("CRLF") { model.lineEnding = .crlf }
            } label: {
                Text("\(L10n.lineEnding) \(model.lineEnding.shortLabel)")
            }
            .accessibilityLabel(L10n.lineEnding)
            .accessibilityIdentifier("send.line-ending")
            .accessibilityValue(model.lineEnding.shortLabel)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var autoSendStatus: some View {
        if case .running(_, let remaining) = model.autoSendStatus {
            Text(remaining.map { L10n.autoSendRemaining($0) } ?? L10n.autoSendRunning)
                .appFont(.callout)
                .foregroundStyle(Color.sessionAttention)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityIdentifier("auto-send.status")
        }
    }
}

private struct SendActions: View {
    @ObservedObject var model: SessionViewModel
    @Environment(\.appFontScale) private var fontScale

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.compactSpacing) {
                repeatControls
                Spacer(minLength: DesignTokens.compactSpacing)
                sendButton
            }
            VStack(alignment: .leading, spacing: DesignTokens.compactSpacing) {
                repeatControls
                HStack {
                    Spacer(minLength: 0)
                    sendButton
                }
            }
        }
        .appFont(.control)
        .controlSize(.regular)
        .lineLimit(1)
        .frame(minHeight: 32)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("send.actions")
    }

    private var repeatControls: some View {
        HStack(spacing: DesignTokens.compactSpacing) {
            HStack(spacing: 4) {
                TextField(L10n.autoSendInterval, value: $model.autoIntervalMilliseconds, format: .number.grouping(.never))
                    .textFieldStyle(.plain)
                    .monospacedDigit()
                    .accessibilityLabel(L10n.autoSendInterval)
                    .accessibilityIdentifier("auto-send.interval")
                Text(verbatim: "ms")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, DesignTokens.compactSpacing)
            .frame(width: intervalFieldWidth)
            .frame(minHeight: max(28, 28 * fontScale.multiplier))
            .containerSurface(cornerRadius: DesignTokens.controlCornerRadius)
            .help(L10n.autoSendInterval)
            TextField(L10n.autoSendCountPlaceholder, text: $model.autoRepetitionCountText)
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(width: 132 * max(1, fontScale.multiplier))
                .accessibilityLabel(L10n.autoSendCount)
                .accessibilityIdentifier("auto-send.count")
                .help(L10n.autoSendUnlimitedHint)
            Button(model.isAutoSending ? L10n.autoSendStop : L10n.autoSendStart) {
                model.isAutoSending ? model.stopAutoSend() : model.startEditorAutoSend()
            }
            .fixedSize(horizontal: true, vertical: false)
            .disabled(!model.isAutoSending && !model.canSend)
            .accessibilityIdentifier("auto-send.toggle")
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var sendButton: some View {
        Button { model.sendCurrentText() } label: {
            HStack(spacing: DesignTokens.compactSpacing) {
                Text(L10n.send)
                Text(verbatim: "⌘↩")
                    .opacity(0.75)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, DesignTokens.compactSpacing)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .fixedSize(horizontal: true, vertical: false)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!model.canSend)
        .accessibilityLabel(L10n.send)
        .accessibilityIdentifier("send.button")
    }

    private var intervalFieldWidth: CGFloat {
        let pointSize = AppFontRole.control.baseSize * fontScale.multiplier
        let font = NSFont.monospacedDigitSystemFont(ofSize: pointSize, weight: .regular)
        let digits = (String(model.autoIntervalMilliseconds) as NSString).size(withAttributes: [.font: font]).width
        let unit = ("ms" as NSString).size(withAttributes: [.font: font]).width
        return max(96 * max(1, fontScale.multiplier), ceil(digits + unit) + 2 * DesignTokens.compactSpacing + 12)
    }
}

private struct PresetInspector: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ObservedObject var model: SessionViewModel
    @State private var editor: PresetEditorState?
    @State private var recentlySentPresetID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(L10n.presets, systemImage: "list.bullet.rectangle")
                    .appFont(.headline)
                Spacer()
                Button(L10n.newPreset, systemImage: "plus") {
                    editor = PresetEditorState()
                }
                .labelStyle(.iconOnly)
                .accessibilityIdentifier("presets.add")
            }
            .padding(.horizontal, DesignTokens.contentInset)
            .frame(height: DesignTokens.barHeight)

            Group {
                if model.presets.isEmpty {
                    VStack(spacing: DesignTokens.standardSpacing) {
                        Image(systemName: "tray")
                            .appFont(.title)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(spacing: DesignTokens.compactSpacing) {
                            Text(L10n.noPresets)
                                .appFont(.headline)
                                .accessibilityIdentifier("presets.placeholder")
                            Text(L10n.presetEmptyDescription)
                                .appFont(.callout)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        Button(L10n.newPreset) { editor = PresetEditorState() }
                            .accessibilityIdentifier("presets.empty-add")
                    }
                    .padding(.horizontal, DesignTokens.contentInset)
                    .padding(.top, 56)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else {
                    List(Array(model.presets.enumerated()), id: \.element.id) { index, preset in
                        presetRow(preset, isLast: index == model.presets.count - 1)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("presets.surface")
            .padding(.top, DesignTokens.panelVerticalSpacing)
            .padding(.bottom, DesignTokens.panelVerticalSpacing)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .appFont(.control)
        .background {
            if reduceTransparency {
                Color.windowSurface
            } else {
                SessionSidebarMaterial().allowsHitTesting(false)
            }
        }
        .overlay(alignment: .leading) { PanelDivider(axis: .vertical) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("presets.inspector")
        .sheet(item: $editor) { state in
            PresetEditorSheet(state: state, model: model)
        }
    }

    private func presetRow(_ preset: PresetSnapshot, isLast: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(preset.name)
                        .appFont(.headline)
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(preset.name)
                    Spacer(minLength: DesignTokens.compactSpacing)
                    Menu {
                        Button(L10n.editPreset) { editor = PresetEditorState(preset: preset) }
                        Button(L10n.deletePreset, role: .destructive) { model.deletePreset(preset) }
                            .accessibilityIdentifier("presets.delete.\(preset.id.uuidString)")
                    } label: {
                        Image(systemName: "ellipsis")
                            .frame(width: 24, height: 24)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(L10n.presetActions)
                    .accessibilityIdentifier("presets.actions.\(preset.id.uuidString)")
                }
                Text(preset.content)
                    .appFont(.mono)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .textSelection(.enabled)
                    .help(preset.content)
                    .accessibilityIdentifier("presets.content.\(preset.id.uuidString)")
                Text("\(preset.format.rawValue.uppercased()) · \(preset.lineEnding.rawValue.uppercased())")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
                Button(model.isAutoSending ? L10n.autoSendStop : L10n.autoSendStart) {
                    model.isAutoSending ? model.stopAutoSend() : model.startPresetAutoSend(preset)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!model.isConnected && !model.isAutoSending)
            }
            .padding(.vertical, DesignTokens.standardSpacing)

            if !isLast {
                PanelDivider(axis: .horizontal)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture { sendPreset(preset) }
        .animation(.easeOut(duration: 0.16), value: recentlySentPresetID)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: DesignTokens.contentInset, bottom: 0, trailing: DesignTokens.contentInset))
        .listRowBackground(Color.accentColor.opacity(recentlySentPresetID == preset.id ? 0.12 : 0))
        .contextMenu {
            Button(L10n.deletePreset, role: .destructive) { model.deletePreset(preset) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction { sendPreset(preset) }
    }

    private func sendPreset(_ preset: PresetSnapshot) {
        guard model.isConnected else { return }
        model.sendPreset(preset)
        recentlySentPresetID = preset.id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(180))
            if recentlySentPresetID == preset.id {
                recentlySentPresetID = nil
            }
        }
    }
}

private struct PresetEditorState: Identifiable {
    let id: UUID
    let presetID: UUID?
    var name: String
    var content: String
    var format: DisplayFormat
    var lineEnding: LineEnding

    init(preset: PresetSnapshot? = nil) {
        id = preset?.id ?? UUID()
        presetID = preset?.id
        name = preset?.name ?? ""
        content = preset?.content ?? ""
        format = preset?.format ?? .ascii
        lineEnding = preset?.lineEnding ?? .crlf
    }
}

private struct PresetEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.appFontScale) private var fontScale
    @State var state: PresetEditorState
    @ObservedObject var model: SessionViewModel
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.standardSpacing) {
            Text(state.presetID == nil ? "新建预设" : "编辑预设").appFont(.title3)
            TextField("名称", text: $state.name)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("presets.editor.name")
            Picker("格式", selection: $state.format) {
                Text("ASCII").tag(DisplayFormat.ascii)
                Text("HEX").tag(DisplayFormat.hex)
            }
            Picker(L10n.lineEnding, selection: $state.lineEnding) {
                Text(L10n.none).tag(LineEnding.none)
                Text("CR").tag(LineEnding.cr)
                Text("LF").tag(LineEnding.lf)
                Text("CRLF").tag(LineEnding.crlf)
            }
            PlainTextEditor(
                text: $state.content,
                isEditable: true,
                fontSize: DesignTokens.monoFontSize(scale: fontScale),
                accessibilityIdentifier: "presets.editor.content"
            )
            .frame(minHeight: 120)
            .containerSurface(cornerRadius: DesignTokens.controlCornerRadius)
            .onChange(of: state.content) { _, newValue in
                guard state.format == .hex else { return }
                let formatted = HexInputFormatter.format(newValue)
                if formatted != newValue { state.content = formatted }
            }
            .onChange(of: state.format) { _, format in
                guard format == .hex else { return }
                let formatted = HexInputFormatter.format(state.content)
                if formatted != state.content { state.content = formatted }
            }
            if let error {
                Text(error)
                    .appFont(.callout)
                    .foregroundStyle(Color.sessionError)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    if let validationError = model.savePreset(id: state.presetID, name: state.name, content: state.content, format: state.format, lineEnding: state.lineEnding) {
                        error = validationError.localizedDescription
                    } else {
                        dismiss()
                    }
                }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("presets.editor.save")
            }
        }
        .appFont(.control)
        .padding(DesignTokens.contentInset)
        .frame(width: 420)
    }
}

private struct SessionStatusBar: View {
    @ObservedObject var model: SessionViewModel
    @ObservedObject var statisticsStore: SessionStatisticsStore
    var mcpStatus: MCPServerStatus = .stopped
    @State private var showsErrorDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let errorMessage {
                HStack(alignment: .firstTextBaseline, spacing: DesignTokens.compactSpacing) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .accessibilityHidden(true)
                    Text(errorMessage)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(L10n.errorDetails) { showsErrorDetails = true }
                        .buttonStyle(.borderless)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityIdentifier("status.error-details")
                        .popover(isPresented: $showsErrorDetails) {
                            ScrollView {
                                Text(errorMessage)
                                    .appFont(.callout)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(DesignTokens.contentInset)
                            }
                            .frame(width: 440)
                            .frame(minHeight: 80, maxHeight: 320)
                        }
                }
                .foregroundStyle(Color.sessionError)
                .padding(.vertical, DesignTokens.compactSpacing)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("status.error")
            }

            statisticsRow
        }
        .appFont(.callout)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, DesignTokens.contentInset)
        .background(Color.windowSurface)
        .overlay(alignment: .top) { PanelDivider(axis: .horizontal) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.status-bar")
    }

    private var statisticsRow: some View {
        HStack(spacing: DesignTokens.standardSpacing) {
            SessionStatusBadge(state: model.sessionState, title: model.statusTitle)
            PanelDivider(axis: .vertical).frame(height: 12)
            Label(portSummary, systemImage: "cable.connector")
                .lineLimit(1)
                .truncationMode(.middle)
                .help(portSummary)
                .layoutPriority(-1)
            Text("RX \(formattedBytes(statisticsStore.statistics?.receivedByteCount ?? 0))")
                .appFont(.callout, weight: .semibold)
                .monospaced()
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(Color.sessionReceive)
                .accessibilityIdentifier("status.rx")
                .accessibilityValue("\(statisticsStore.statistics?.receivedByteCount ?? 0)")
            Text("TX \(formattedBytes(statisticsStore.statistics?.transmittedByteCount ?? 0))")
                .appFont(.callout, weight: .semibold)
                .monospaced()
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(Color.sessionTransmit)
                .accessibilityIdentifier("status.tx")
                .accessibilityValue("\(statisticsStore.statistics?.transmittedByteCount ?? 0)")
            Text("\(statisticsStore.statistics?.recordCount ?? 0) 条 · \(formattedBytes(statisticsStore.statistics?.storedByteCount ?? 0))")
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("status.records")
                .accessibilityValue("\(statisticsStore.statistics?.recordCount ?? 0)")
            if let statistics = statisticsStore.statistics, statistics.truncationCount > 0 {
                Text("已截断 \(statistics.truncationCount) 次")
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(Color.sessionAttention)
            }
            Spacer(minLength: 0)
            if case .running(let port) = mcpStatus {
                Label("MCP :\(port)", systemImage: "sparkles")
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(.secondary)
                    .help("本地 MCP 服务运行中：http://127.0.0.1:\(port)/mcp")
                    .accessibilityIdentifier("status.mcp")
            }
            Label(logTitle, systemImage: "record.circle")
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(logColor)
                .accessibilityIdentifier("status.log")
                .accessibilityValue(logStateValue)
        }
        .lineLimit(1)
        .frame(minHeight: 28)
        .accessibilityElement(children: .contain)
    }

    private var errorMessage: String? {
        if let error = model.latestError { return error.localizedDescription }
        if case .failed(let message) = model.logStatus { return message }
        return nil
    }

    private var portSummary: String {
        let path = model.configuration.path.isEmpty ? L10n.disconnected : URL(fileURLWithPath: model.configuration.path).lastPathComponent
        return "\(path) · \(model.configuration.baudRate)"
    }

    private var logTitle: String {
        switch model.logStatus {
        case .inactive: L10n.logInactive
        case .recording: L10n.logRecording
        case .failed: L10n.logFailed
        }
    }

    private var logColor: Color {
        if case .recording = model.logStatus { return .sessionConnected }
        if case .failed = model.logStatus { return .sessionError }
        return .secondary
    }

    private var logStateValue: String {
        switch model.logStatus {
        case .inactive: "inactive"
        case .recording: "recording"
        case .failed: "failed"
        }
    }

    private func formattedBytes(_ count: Int) -> String {
        if count < 1_024 { return "\(count) B" }
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        var value = Double(count) / 1_024
        var index = 0
        while value >= 1_024, index < units.count - 1 {
            value /= 1_024
            index += 1
        }
        return String(format: "%.1f %@", value, units[index])
    }
}

/// Plain monospaced editor with deterministic insets so a placeholder overlay
/// can line up exactly with the caret/text.
private struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var fontSize: CGFloat
    var accessibilityIdentifier: String

    static let textInset: CGFloat = 8

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = (scrollView.documentView as? NSTextView) ?? NSTextView()
        textView.isRichText = false
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.allowsUndo = true
        textView.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: Self.textInset, height: Self.textInset)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityIdentifier(accessibilityIdentifier)
        textView.string = text
        textView.delegate = context.coordinator
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.isUpdating = true
        defer { context.coordinator.isUpdating = false }
        textView.isEditable = isEditable
        textView.font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        if !context.coordinator.isEditing, textView.string != text {
            textView.string = text
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: PlainTextEditor
        var isEditing = false
        var isUpdating = false

        init(_ parent: PlainTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdating,
                  let textView = notification.object as? NSTextView,
                  textView.string != parent.text else { return }
            isEditing = true
            parent.text = textView.string
            isEditing = false
        }
    }
}

private extension LineEnding {
    var shortLabel: String {
        switch self {
        case .none: "无"
        case .cr: "CR"
        case .lf: "LF"
        case .crlf: "CRLF"
        }
    }
}

private extension View {
    func toolbarIconControl() -> some View {
        labelStyle(.iconOnly)
            .appFont(.control)
            .controlSize(.regular)
            .imageScale(.medium)
            .frame(minWidth: DesignTokens.toolbarIconTargetSize, minHeight: DesignTokens.toolbarIconTargetSize)
    }
}

#Preview("Disconnected") {
    SessionView(model: SessionViewModel(client: SessionPreviewClient(state: .disconnected)))
}

#Preview("Opening") {
    SessionView(model: SessionViewModel(client: SessionPreviewClient(state: .opening(SerialConfiguration(path: "/dev/cu.usbserial-demo")))))
}

#Preview("Connected") {
    SessionView(model: SessionViewModel(client: SessionPreviewClient(
        state: .connected(SerialConfiguration(path: "/dev/cu.usbserial-demo")),
        records: [
            CommunicationRecord(direction: .received, rawBytes: Data("ready\\r\\n".utf8), displayFormat: .ascii),
            CommunicationRecord(direction: .transmitted, rawBytes: Data("AT+RST\\r\\n".utf8), displayFormat: .ascii, source: .manual, sendResult: .sent)
        ]
    )))
}

#Preview("Error") {
    SessionView(model: SessionViewModel(client: SessionPreviewClient(state: .error(.unexpected("端口已被占用")))))
}
