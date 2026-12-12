import AppKit
import Combine
import SwiftUI
import SerialCore

/// App 持有、跨窗口共享的依赖。窗口只从这里取“新造一个独立会话”的工厂，
/// 串口、记录、发送队列与日志都由窗口自己的 `SessionViewModel` 持有。
@MainActor
struct SessionEnvironment {
    let preferencesStore: PreferencesStore
    let presetStore: PresetStore
    let scenario: SessionUITestScenario?

    static func bootstrap(arguments: [String]) -> SessionEnvironment {
        guard let scenario = SessionUITestScenario(arguments: arguments) else {
            return SessionEnvironment(
                preferencesStore: PreferencesStore(),
                presetStore: PresetStore(),
                scenario: nil
            )
        }
        // UI 测试必须不继承上一次手动运行的偏好，也不该每次运行都往
        // ~/Library/Preferences 里多留一个 plist；固定 suite 并在启动时清空。
        let suiteName = "serial-monitor.ui-test"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let preferencesStore = PreferencesStore(defaults: defaults, key: "preferences")
        let presetStore = PresetStore(defaults: defaults, key: "presets")
        var preferences = preferencesStore.load()
        preferences.logDirectoryPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("serial-monitor-ui-test-logs", isDirectory: true)
            .path
        if let index = arguments.firstIndex(of: "-ui-testing-font-scale"),
           arguments.indices.contains(index + 1),
           let scale = AppFontScale(rawValue: arguments[index + 1]) {
            preferences.fontScale = scale
        }
        preferencesStore.save(preferences)
        return SessionEnvironment(preferencesStore: preferencesStore, presetStore: presetStore, scenario: scenario)
    }

    func makeViewModel() -> SessionViewModel {
        makeSession().model
    }

    func makeSession() -> (model: SessionViewModel, mcpBackend: (any MCPSessionBackend)?) {
        if let scenario {
            let client = SessionScenarioClient(scenario: scenario)
            let model = SessionViewModel(client: client, preferencesStore: preferencesStore, presetStore: presetStore)
            return (model, nil)
        }
        let coordinator = SessionCoordinator(
            serialPort: POSIXSerialPortAdapter(),
            logService: FileLogService(),
            portLeases: .shared
        )
        let model = SessionViewModel(client: coordinator, preferencesStore: preferencesStore, presetStore: presetStore)
        return (model, coordinator)
    }
}

/// 记录当前打开的会话窗口。设置窗口与 App 级命令通过它定位“当前窗口”，
/// 而不是像单会话时期那样共用同一个 `SessionViewModel`。
@MainActor
final class SessionWindowRegistry: ObservableObject {
    @Published private(set) var activeModel: SessionViewModel?
    private var models: [ObjectIdentifier: SessionViewModel] = [:]

    func register(_ model: SessionViewModel) {
        models[ObjectIdentifier(model)] = model
        if activeModel == nil {
            activeModel = model
        }
    }

    func unregister(_ model: SessionViewModel) {
        models.removeValue(forKey: ObjectIdentifier(model))
        guard activeModel === model else { return }
        activeModel = models.values.first
    }

    /// 成为 key window 时调用；顺带补登记，避免窗口先成为 key、后触发 onAppear。
    func activate(_ model: SessionViewModel) {
        models[ObjectIdentifier(model)] = model
        guard activeModel !== model else { return }
        activeModel = model
    }
}

/// 管理应用级本地 MCP Server 与跨窗口会话目录；不替代各窗口独立会话，
/// 仅在用户显式启用时监听 127.0.0.1，并把每个打开的窗口暴露为独立 session_id。
@MainActor
final class MCPBridgeController: ObservableObject {
    @Published private(set) var status: MCPServerStatus = .stopped
    @Published private(set) var settings: MCPSettings

    let catalog = MCPSessionCatalog()
    let router: MCPProtocolRouter
    let server: LocalMCPHTTPServer

    private let preferencesStore: PreferencesStore?
    private var nextWindowNumber = 1
    private var windowIDs: [ObjectIdentifier: String] = [:]
    private var observers: [ObjectIdentifier: AnyCancellable] = [:]
    private var appliedEnabled = false
    private var appliedPort = 0
    private var appliedToken = ""

    init(preferencesStore: PreferencesStore? = nil, isUITesting: Bool = false) {
        self.preferencesStore = preferencesStore
        let initialSettings = preferencesStore?.load().mcpSettings ?? MCPSettings()
        self.settings = initialSettings
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.11"
        let router = MCPProtocolRouter(catalog: catalog, allowSend: initialSettings.allowSend, serverVersion: version)
        self.router = router
        self.server = LocalMCPHTTPServer(router: router)
        Task { [weak self, server] in
            await server.setStatusHandler { [weak self] newStatus in
                Task { @MainActor [weak self] in
                    self?.status = newStatus
                }
            }
        }
        if !isUITesting, initialSettings.isEnabled {
            applyRuntime(initialSettings)
        }
    }

    func register(model: SessionViewModel, backend: (any MCPSessionBackend)?) {
        guard let backend else { return }
        let key = ObjectIdentifier(model)
        let sessionID: String
        if let existing = windowIDs[key] {
            sessionID = existing
        } else {
            sessionID = "win-\(nextWindowNumber)"
            nextWindowNumber += 1
            windowIDs[key] = sessionID
        }
        let context = model.mcpDisplayContext()
        Task { [catalog] in
            await catalog.register(id: sessionID, backend: backend, displayContext: context)
        }
        observers[key] = model.objectWillChange
            .debounce(for: .milliseconds(80), scheduler: RunLoop.main)
            .sink { [weak self, weak model] _ in
                guard let self, let model else { return }
                let updated = model.mcpDisplayContext()
                Task { [catalog = self.catalog] in
                    await catalog.updateDisplayContext(id: sessionID, updated)
                }
            }
    }

    func activate(_ model: SessionViewModel) {
        guard let sessionID = windowIDs[ObjectIdentifier(model)] else { return }
        Task { [catalog] in
            await catalog.activate(id: sessionID)
        }
    }

    func unregister(_ model: SessionViewModel) {
        let key = ObjectIdentifier(model)
        observers.removeValue(forKey: key)?.cancel()
        guard let sessionID = windowIDs.removeValue(forKey: key) else { return }
        Task { [catalog] in
            await catalog.unregister(id: sessionID)
        }
    }

    func applySettings(_ newSettings: MCPSettings) {
        var normalized = newSettings
        normalized.normalize()
        if normalized.isEnabled && normalized.authToken.isEmpty {
            normalized.authToken = MCPTokenGenerator.generate()
        }
        settings = normalized
        if let preferencesStore {
            var stored = preferencesStore.load()
            stored.mcpSettings = normalized
            preferencesStore.save(stored)
        }
        applyRuntime(normalized)
    }

    private func applyRuntime(_ configuration: MCPSettings) {
        Task { [router] in
            await router.setAllowSend(configuration.allowSend)
        }
        guard configuration.isEnabled else {
            if appliedEnabled {
                appliedEnabled = false
                appliedPort = 0
                appliedToken = ""
                Task { [server] in
                    await server.stop()
                }
            }
            return
        }

        let token = configuration.authToken.isEmpty ? MCPTokenGenerator.generate() : configuration.authToken
        let port = configuration.port
        if !appliedEnabled || appliedPort != port {
            appliedEnabled = true
            appliedPort = port
            appliedToken = token
            Task { [server] in
                await server.start(port: port, authToken: token)
            }
        } else if appliedToken != token {
            appliedToken = token
            Task { [server] in
                await server.updateAuthToken(token)
            }
        }
    }
}

/// 一个窗口 = 一个独立会话。窗口关闭只结束自己的串口、日志与循环发送。
@MainActor
struct SessionWindowView: View {
    let environment: SessionEnvironment
    @ObservedObject var registry: SessionWindowRegistry
    @ObservedObject var mcpController: MCPBridgeController
    @StateObject private var model: SessionViewModel
    private let mcpBackend: (any MCPSessionBackend)?

    init(environment: SessionEnvironment, registry: SessionWindowRegistry, mcpController: MCPBridgeController) {
        self.environment = environment
        self.registry = registry
        self.mcpController = mcpController
        let session = environment.makeSession()
        _model = StateObject(wrappedValue: session.model)
        self.mcpBackend = session.mcpBackend
    }

    var body: some View {
        SessionView(model: model, mcpStatus: mcpController.status)
            .sessionPreferredColorScheme(model.appearance)
            .environment(\.appFontScale, model.fontScale)
            .focusedSceneObject(model)
            .background(SessionWindowActivityBridge {
                registry.activate(model)
                mcpController.activate(model)
            })
            .onAppear {
                registry.register(model)
                mcpController.register(model: model, backend: mcpBackend)
            }
            .onDisappear {
                registry.unregister(model)
                mcpController.unregister(model)
            }
    }
}

/// 设置窗口作用于最近激活的会话窗口：外观、字号以及串口默认参数仍是各自的
/// `SessionViewModel` 属性，改动即时生效在被选中的窗口上。
struct SettingsHost: View {
    @ObservedObject var registry: SessionWindowRegistry
    @ObservedObject var mcpController: MCPBridgeController

    var body: some View {
        if let model = registry.activeModel {
            SettingsView(model: model, mcpController: mcpController)
                .id(ObjectIdentifier(model))
        } else {
            ContentUnavailableView(
                "没有打开的会话窗口",
                systemImage: "macwindow",
                description: Text("新建或激活一个串口窗口后再调整设置。")
            )
            .frame(width: 760, height: 560)
            .background(SettingsWindowConfigurationBridge())
            .accessibilityIdentifier("settings.empty")
        }
    }
}

/// 把 SwiftUI 窗口与它的 `NSWindow` 关联起来，用于跟踪哪个窗口处于激活状态。
struct SessionWindowActivityBridge: NSViewRepresentable {
    let onActivate: @MainActor () -> Void

    func makeNSView(context: Context) -> WindowActivityView {
        let view = WindowActivityView()
        view.onActivate = onActivate
        return view
    }

    func updateNSView(_ nsView: WindowActivityView, context: Context) {
        nsView.onActivate = onActivate
    }

    final class WindowActivityView: NSView {
        var onActivate: (@MainActor () -> Void)?
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observedWindow {
                NotificationCenter.default.removeObserver(
                    self,
                    name: NSWindow.didBecomeKeyNotification,
                    object: observedWindow
                )
            }
            observedWindow = window
            guard let window else { return }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidBecomeKey),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
            if window.isKeyWindow {
                windowDidBecomeKey()
            }
        }

        @objc private func windowDidBecomeKey() {
            Task { @MainActor [weak self] in
                guard let self, self.observedWindow?.isKeyWindow == true else { return }
                self.onActivate?()
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }
}
