import AppKit
import SwiftUI
import SerialCore

private enum SettingsSection: String, CaseIterable, Identifiable {
    case general, display, format, retention, logging, session, mcp

    var id: Self { self }

    var title: String {
        switch self {
        case .general: "常规"
        case .display: "显示与可读性"
        case .format: "数据格式"
        case .retention: "数据保留"
        case .logging: "日志"
        case .session: "会话与预设"
        case .mcp: "AI 协作 (MCP)"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .display: "textformat.size"
        case .format: "chevron.left.forwardslash.chevron.right"
        case .retention: "internaldrive"
        case .logging: "doc.text"
        case .session: "cable.connector"
        case .mcp: "sparkles"
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var model: SessionViewModel
    private let mcpController: MCPBridgeController?
    @Environment(\.dismiss) private var dismiss
    @State private var selection: SettingsSection? = .general
    @State private var draft: AppPreferences
    @State private var baseline: AppPreferences
    @State private var mcpDraft: MCPSettings
    @State private var mcpBaseline: MCPSettings
    @State private var confirmsReset = false
    @State private var copiedFeedback: String?

    init(model: SessionViewModel, mcpController: MCPBridgeController? = nil) {
        _model = ObservedObject(wrappedValue: model)
        self.mcpController = mcpController
        let preferences = model.settingsDraft()
        let mcpSettings = mcpController?.settings ?? preferences.mcpSettings
        _draft = State(initialValue: preferences)
        _baseline = State(initialValue: preferences)
        _mcpDraft = State(initialValue: mcpSettings)
        _mcpBaseline = State(initialValue: mcpSettings)
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                Text(L10n.appName)
                    .appFont(.title, weight: .bold)
                    .padding(.horizontal, DesignTokens.contentInset)
                    .padding(.vertical, 16)

                List(SettingsSection.allCases, selection: $selection) { section in
                    Label(section.title, systemImage: section.symbol)
                        .tag(section)
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
            .padding(.top, 44)
            .frame(width: 200)
            .frame(maxHeight: .infinity)
            .background(Color.inspectorSurface)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings.sidebar")

            Divider()

            VStack(alignment: .leading, spacing: 0) {
                Text((selection ?? .general).title)
                    .appFont(.title, weight: .bold)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 4)

                Form {
                    switch selection ?? .general {
                    case .general: general
                    case .display: display
                    case .format: format
                    case .retention: retention
                    case .logging: logging
                    case .session: session
                    case .mcp: mcp
                    }
                }
                .formStyle(.grouped)

                actionBar
            }
            .padding(.top, 44)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .appFont(.control)
        .background(Color.inspectorSurface)
        .frame(width: 760)
        .frame(minHeight: 560, maxHeight: .infinity)
        .ignoresSafeArea(.container, edges: .vertical)
        .sessionPreferredColorScheme(draft.appearance)
        .environment(\.appFontScale, draft.fontScale)
        .onAppear(perform: reloadDraft)
        .background(SettingsWindowConfigurationBridge())
        .background(UITestWindowPlacementBridge())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.window")
        .alert("恢复默认设置？", isPresented: $confirmsReset) {
            Button("取消", role: .cancel) {}
            Button("恢复默认") {
                draft = AppPreferences()
                mcpDraft = MCPSettings()
            }
        } message: {
            Text("默认值会先写入草稿；点击“保存”后才会还原设置和日志目录权限。预设、日志文件与当前记录不会删除。")
        }
    }

    private var actionBar: some View {
        HStack(spacing: 12) {
            Spacer()
            Button("取消") { dismiss() }
                .accessibilityIdentifier("settings.cancel")
            Button("保存") {
                if draft != baseline {
                    model.applySettings(draft)
                }
                if mcpDraft != mcpBaseline {
                    var preparedMCP = mcpDraft
                    if preparedMCP.isEnabled && preparedMCP.authToken.isEmpty {
                        preparedMCP.authToken = MCPTokenGenerator.generate()
                    }
                    mcpController?.applySettings(preparedMCP)
                }
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(draft == baseline && mcpDraft == mcpBaseline)
            .accessibilityIdentifier("settings.save")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color.consoleSurface)
        .overlay(alignment: .top) { Rectangle().fill(Color.panelSeparator).frame(height: 1) }
    }

    private var general: some View {
        Group {
            Section("外观") {
                Picker("外观模式", selection: $draft.appearance) {
                    Text("跟随系统").tag(AppAppearance.system)
                    Text("浅色").tag(AppAppearance.light)
                    Text("深色").tag(AppAppearance.dark)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.appearance")
                Picker("全局字体大小", selection: $draft.fontScale) {
                    Text("特小").tag(AppFontScale.xSmall)
                    Text("小").tag(AppFontScale.small)
                    Text("标准").tag(AppFontScale.standard)
                    Text("大").tag(AppFontScale.large)
                    Text("特大").tag(AppFontScale.xLarge)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.font-scale")
            }
            Section("恢复") {
                Button("恢复默认设置…", role: .destructive) { confirmsReset = true }
                    .accessibilityIdentifier("settings.reset")
                Text("恢复默认只会在点击保存后生效。")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var display: some View {
        Group {
            Section("控制台") {
                Picker("行距", selection: $draft.consoleLineSpacing) {
                    Text("紧凑").tag(ConsoleLineSpacing.compact)
                    Text("标准").tag(ConsoleLineSpacing.standard)
                    Text("宽松").tag(ConsoleLineSpacing.relaxed)
                }
                .accessibilityIdentifier("settings.console-line-spacing")
            }
            Section("工作区") {
                Toggle("显示时间戳", isOn: $draft.showsTimestamps)
                Toggle("自动跟随最新数据", isOn: $draft.followsLatest)
                Toggle("显示预设检查器", isOn: $draft.showsPresets)
            }
        }
    }

    private var format: some View {
        Group {
            Section("默认格式") {
                Picker("接收格式", selection: $draft.receiveFormat) {
                    Text("ASCII").tag(DisplayFormat.ascii)
                    Text("HEX").tag(DisplayFormat.hex)
                }
                Picker("发送格式", selection: $draft.sendFormat) {
                    Text("ASCII").tag(DisplayFormat.ascii)
                    Text("HEX").tag(DisplayFormat.hex)
                }
                Picker("默认行结束符", selection: $draft.lineEnding) {
                    Text("无").tag(LineEnding.none)
                    Text("CR").tag(LineEnding.cr)
                    Text("LF").tag(LineEnding.lf)
                    Text("CRLF").tag(LineEnding.crlf)
                }
            }
            Section("文本与 HEX") {
                Picker("文本编码", selection: $draft.textEncoding) {
                    Text("UTF-8").tag(TextEncodingPreference.utf8)
                    Text("GB18030").tag(TextEncodingPreference.gb18030)
                }
                Picker("HEX 分隔符", selection: $draft.hexPresentation.separator) {
                    Text("空格").tag(HexSeparator.space)
                    Text("无").tag(HexSeparator.none)
                    Text("逗号").tag(HexSeparator.comma)
                }
                Toggle("HEX 使用大写", isOn: $draft.hexPresentation.usesUppercase)
            }
        }
    }

    private var retention: some View {
        Group {
            Section("内存缓存") {
                Picker("最大记录数", selection: $draft.maximumRecords) {
                    Text("10,000 条").tag(10_000)
                    Text("50,000 条").tag(50_000)
                    Text("100,000 条").tag(100_000)
                    Text("200,000 条").tag(200_000)
                }
                Picker("最大缓存大小", selection: $draft.maximumBytes) {
                    Text("4 MB").tag(4 * 1_024 * 1_024)
                    Text("16 MB").tag(16 * 1_024 * 1_024)
                    Text("64 MB").tag(64 * 1_024 * 1_024)
                    Text("128 MB").tag(128 * 1_024 * 1_024)
                }
                Text("降低上限会在保存后从最早记录开始裁剪，原始串口连接不会中断。")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var logging: some View {
        Group {
            Section("默认位置") {
                LabeledContent("日志目录") {
                    Text(model.logDirectoryDescription(for: draft))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                        .help(model.logDirectoryDescription(for: draft))
                        .textSelection(.enabled)
                }
                HStack {
                    Button("选择目录…") {
                        guard let directory = model.selectSettingsLogDirectory(initialDirectoryPath: draft.logDirectoryPath) else { return }
                        draft.logDirectoryPath = directory.path
                        draft.logDirectoryBookmark = directory.bookmark
                    }
                    .accessibilityIdentifier("settings.log-directory.choose")
                    Button("清除目录", role: .destructive) {
                        draft.logDirectoryPath = nil
                        draft.logDirectoryBookmark = nil
                    }
                    .disabled(draft.logDirectoryPath == nil)
                    .accessibilityIdentifier("settings.log-directory.clear")
                }
                TextField("文件名前缀", text: $draft.logFileNamePrefix)
                Picker("保存格式", selection: $draft.logFileFormat) {
                    Text("NDJSON (.ndjson)").tag(LogFileFormat.ndjson)
                    Text("纯文本 (.txt)").tag(LogFileFormat.txt)
                }
                .accessibilityIdentifier("settings.log-format")
                Text("文件名格式：前缀-串口名-时间戳.\(draft.logFileFormat.fileExtension)")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("记录策略") {
                Toggle("成功连接后自动记录", isOn: $draft.autoStartLogging)
                Picker("单文件轮转", selection: $draft.logRotationMaximumBytes) {
                    Text("关闭").tag(Optional<Int>.none)
                    Text("5 MB").tag(Optional(5 * 1_024 * 1_024))
                    Text("20 MB").tag(Optional(20 * 1_024 * 1_024))
                    Text("100 MB").tag(Optional(100 * 1_024 * 1_024))
                }
                Text("新策略只会在保存后应用于下一次开始的日志。")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var session: some View {
        Group {
            Section("恢复") {
                Toggle("恢复上次串口配置", isOn: $draft.restoresLastConfiguration)
                Toggle("恢复发送草稿和循环参数", isOn: $draft.restoresSendDraft)
                Text("自动发送只恢复编辑草稿，启动时不会自动开始。")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("默认串口参数") {
                Picker("预设波特率", selection: $draft.defaultConfiguration.baudRate) {
                    ForEach(BaudRateCatalog.rates(including: draft.defaultConfiguration.baudRate), id: \.self) { rate in
                        Text(BaudRateCatalog.label(for: rate)).tag(rate)
                    }
                }
                TextField("自定义波特率", value: $draft.defaultConfiguration.baudRate, format: .number)
                Picker("数据位", selection: $draft.defaultConfiguration.dataBits) {
                    ForEach(SerialConfiguration.DataBits.allCases, id: \.self) { Text("\($0.rawValue)").tag($0) }
                }
                Picker("校验", selection: $draft.defaultConfiguration.parity) {
                    ForEach(SerialConfiguration.Parity.allCases, id: \.self) { Text($0.rawValue.uppercased()).tag($0) }
                }
                Picker("停止位", selection: $draft.defaultConfiguration.stopBits) {
                    ForEach(SerialConfiguration.StopBits.allCases, id: \.self) { Text("\($0.rawValue)").tag($0) }
                }
                Picker("流控制", selection: $draft.defaultConfiguration.flowControl) {
                    ForEach(SerialConfiguration.FlowControl.allCases, id: \.self) { Text($0.rawValue == "none" ? "无" : "硬件").tag($0) }
                }
            }
            .disabled(model.isConfigurationLocked)
            Section("预设") {
                Text("当前共有 \(model.presets.count) 条预设；可在主窗口的预设检查器中创建、编辑与发送。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var mcp: some View {
        Group {
            Section("本地 MCP 服务") {
                Toggle("启用本地 MCP Server", isOn: Binding(
                    get: { mcpDraft.isEnabled },
                    set: { enabled in
                        mcpDraft.isEnabled = enabled
                        if enabled && mcpDraft.authToken.isEmpty {
                            mcpDraft.authToken = MCPTokenGenerator.generate()
                        }
                    }
                ))
                .accessibilityIdentifier("settings.mcp.enabled")

                if let mcpController {
                    MCPServerStatusRow(controller: mcpController)
                }

                LabeledContent("监听地址") {
                    Text(verbatim: "127.0.0.1")
                        .monospaced()
                        .foregroundStyle(.secondary)
                }
                TextField("端口", value: $mcpDraft.port, format: .number.grouping(.never))
                    .monospacedDigit()
                    .accessibilityIdentifier("settings.mcp.port")
                Text("仅监听本机回环地址 127.0.0.1，改动在点击“保存”后生效。")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("权限与安全") {
                Toggle("允许 AI 向串口发送数据", isOn: $mcpDraft.allowSend)
                    .accessibilityIdentifier("settings.mcp.allow-send")
                Text("默认只读（读取、搜索、等待输出与插入标记）。开启后 AI 可调用 send_data 发送指令，所有发送记录均会在控制台标注 [AI] 并写入日志。")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)

                LabeledContent("访问令牌") {
                    Text(maskedToken(mcpDraft.authToken))
                        .monospaced()
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.mcp.token")
                }
                HStack {
                    Button("复制令牌") {
                        copyToPasteboard(mcpDraft.authToken, label: "已复制令牌")
                    }
                    .disabled(mcpDraft.authToken.isEmpty)
                    .accessibilityIdentifier("settings.mcp.copy-token")

                    Button("重新生成") {
                        mcpDraft.authToken = MCPTokenGenerator.generate()
                    }
                    .accessibilityIdentifier("settings.mcp.regenerate-token")
                }
            }

            Section("客户端配置") {
                LabeledContent("接口地址") {
                    Text(verbatim: "http://127.0.0.1:\(mcpDraft.port)/mcp")
                        .monospaced()
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("复制 MCP 配置 JSON") {
                        let snippet = MCPClientConfigFormatter.jsonSnippet(port: mcpDraft.port, token: mcpDraft.authToken)
                        copyToPasteboard(snippet, label: "已复制配置 JSON")
                    }
                    .disabled(mcpDraft.authToken.isEmpty)
                    .accessibilityIdentifier("settings.mcp.copy-config")

                    if let copiedFeedback {
                        Text(copiedFeedback)
                            .appFont(.callout)
                            .foregroundStyle(Color.sessionConnected)
                    }
                }
                Text("适用于支持 Streamable HTTP 的 AI 客户端（如 Antigravity、Claude Code、Cursor）。修改令牌或端口后请先点击“保存”再更新客户端配置。")
                    .appFont(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func maskedToken(_ token: String) -> String {
        guard !token.isEmpty else { return "尚未生成（启用时自动生成）" }
        guard token.count > 8 else { return String(repeating: "•", count: token.count) }
        return "••••••••" + token.suffix(6)
    }

    private func copyToPasteboard(_ text: String, label: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copiedFeedback = label
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if copiedFeedback == label {
                copiedFeedback = nil
            }
        }
    }

    private func reloadDraft() {
        let preferences = model.settingsDraft()
        let mcpSettings = mcpController?.settings ?? preferences.mcpSettings
        draft = preferences
        baseline = preferences
        mcpDraft = mcpSettings
        mcpBaseline = mcpSettings
    }
}

private struct MCPServerStatusRow: View {
    @ObservedObject var controller: MCPBridgeController

    var body: some View {
        LabeledContent("服务状态") {
            Text(statusText)
                .foregroundStyle(statusColor)
                .accessibilityIdentifier("settings.mcp.status")
        }
    }

    private var statusText: String {
        switch controller.status {
        case .stopped: "未运行"
        case .starting(let port): "正在启动 (127.0.0.1:\(port))…"
        case .running(let port): "运行中 (127.0.0.1:\(port))"
        case .failed(let message): message
        }
    }

    private var statusColor: Color {
        switch controller.status {
        case .stopped: .secondary
        case .starting: .sessionAttention
        case .running: .sessionConnected
        case .failed: .sessionError
        }
    }
}
