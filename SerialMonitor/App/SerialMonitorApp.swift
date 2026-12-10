import AppKit
import SwiftUI
import SerialCore

@main
struct SerialMonitorApp: App {
    private let environment: SessionEnvironment
    @StateObject private var windows = SessionWindowRegistry()
    @StateObject private var mcpController: MCPBridgeController

    init() {
        #if SERIAL_MONITOR_HEADLESS_TESTS
        NSApplication.shared.setActivationPolicy(.prohibited)
        let env = SessionEnvironment.bootstrap(arguments: ["-ui-testing-scenario", "echo"])
        #else
        let env = SessionEnvironment.bootstrap(arguments: ProcessInfo.processInfo.arguments)
        #endif
        environment = env
        _mcpController = StateObject(wrappedValue: MCPBridgeController(
            preferencesStore: env.preferencesStore,
            isUITesting: env.scenario != nil
        ))
    }

    var body: some Scene {
        #if SERIAL_MONITOR_HEADLESS_TESTS
        // Hosted unit/PTY tests need the app executable, but no session windows.
        Settings { EmptyView() }
        #else
        WindowGroup(L10n.appName) {
            SessionWindowView(environment: environment, registry: windows, mcpController: mcpController)
        }
        .defaultSize(width: 1_280, height: 760)
        .commands { SessionCommands() }

        Settings {
            SettingsHost(registry: windows, mcpController: mcpController)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 760, height: 560)
        #endif
    }
}

/// 命令始终作用于聚焦窗口的会话，而不是某个全局单例。
private struct SessionCommands: Commands {
    @FocusedObject private var model: SessionViewModel?

    var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Divider()
            Button(L10n.find) { model?.presentSearch() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model == nil)
            Button(L10n.findNext) { model?.findNext() }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(model == nil || model?.canNavigateSearch != true)
            Button(L10n.findPrevious) { model?.findPrevious() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(model == nil || model?.canNavigateSearch != true)
        }
        CommandMenu("会话") {
            Button("刷新端口") { model?.refreshPorts() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model == nil || model?.isConfigurationLocked == true)
            Button(model?.isReconnecting == true ? L10n.cancelReconnect : model?.isConfigurationLocked == true ? L10n.disconnect : L10n.connect) { model?.connectOrDisconnect() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(model == nil)
        }
        CommandMenu("发送") {
            Button("发送当前内容") { model?.sendCurrentText() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model?.canSend != true)
            Button(model?.isAutoSending == true ? "停止循环" : "开始循环") {
                guard let model else { return }
                model.isAutoSending ? model.stopAutoSend() : model.startEditorAutoSend()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model?.isAutoSending != true && model?.canSend != true)
        }
        CommandMenu("日志") {
            Button(logTitle) { model?.toggleLogging() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(model == nil)
        }
        CommandMenu("视图") {
            Button(model?.isPaused == true ? "恢复显示" : "暂停显示") { model?.togglePause() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(model == nil)
            Button("清空记录") { model?.clearRecords() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(model?.hasVisibleRecords != true)
            Divider()
            Button(model?.showsPresets == true ? "隐藏预设" : "显示预设") {
                model?.showsPresets.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(model == nil)
        }
    }

    private var logTitle: String {
        if case .recording? = model?.logStatus { return "停止记录" }
        return "开始记录"
    }
}
