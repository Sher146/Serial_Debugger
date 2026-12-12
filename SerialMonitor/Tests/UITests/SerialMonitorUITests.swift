import Foundation
import XCTest

final class SerialMonitorUITests: XCTestCase {
    func testMCPSettingsSaveAndCancelKeepPermissionChangesInDraft() {
        let app = launch(scenario: "echo")
        app.typeKey(",", modifierFlags: .command)
        app.staticTexts["AI 协作 (MCP)"].firstMatch.click()

        let enabled = element(app, "settings.mcp.enabled")
        let allowSend = element(app, "settings.mcp.allow-send")
        XCTAssertTrue(enabled.waitForExistence(timeout: 3))
        XCTAssertEqual(switchValue(enabled), false)
        XCTAssertEqual(switchValue(allowSend), false)
        XCTAssertFalse(button(app, "settings.mcp.copy-config").isEnabled)
        enabled.click()
        allowSend.click()
        XCTAssertTrue(button(app, "settings.mcp.copy-config").isEnabled)
        XCTAssertTrue(button(app, "settings.mcp.copy-token").isEnabled)
        button(app, "settings.save").click()

        app.typeKey(",", modifierFlags: .command)
        app.staticTexts["AI 协作 (MCP)"].firstMatch.click()
        XCTAssertEqual(switchValue(enabled), true)
        XCTAssertEqual(switchValue(allowSend), true)
        enabled.click()
        allowSend.click()
        button(app, "settings.cancel").click()

        app.typeKey(",", modifierFlags: .command)
        app.staticTexts["AI 协作 (MCP)"].firstMatch.click()
        XCTAssertEqual(switchValue(enabled), true)
        XCTAssertEqual(switchValue(allowSend), true)
        button(app, "settings.cancel").click()
    }

    @MainActor
    func testSettingsUsesConfirmationActionsWithoutSidebarToggle() {
        let app = launch(scenario: "echo")
        app.typeKey(",", modifierFlags: .command)

        let cancel = button(app, "settings.cancel")
        let save = button(app, "settings.save")
        XCTAssertTrue(cancel.waitForExistence(timeout: 3))
        XCTAssertTrue(save.exists)
        XCTAssertFalse(button(app, "隐藏边栏").exists)

        // "Restore defaults" must ask for confirmation before mutating the draft.
        button(app, "settings.reset").click()
        let confirm = app.sheets.buttons["恢复默认"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        app.sheets.buttons["取消"].firstMatch.click()
    }

    func testLaunchShowsWorkspaceAndConnectsWithScenarioPort() {
        let app = launch(scenario: "echo")
        XCTAssertTrue(element(app, "session.workspace").waitForExistence(timeout: 5))
        XCTAssertTrue(button(app, "session.connect-button").exists)
        XCTAssertTrue(element(app, "console.records").exists)
        XCTAssertTrue(element(app, "session.port-picker").exists)

        button(app, "session.connect-button").click()
        XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "connected"))
    }

    func testBurstScenarioDisplaysIncomingRecordAndClearRemainsAvailable() {
        let app = launch(scenario: "burst")
        connect(app)
        XCTAssertTrue(waitForConsole(app, containing: "FIRST"))
        XCTAssertTrue(button(app, "console.clear").isEnabled)
    }

    func testOpeningCanBeCancelled() {
        let app = launch(scenario: "opening")
        button(app, "session.connect-button").click()
        XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "opening"))
        XCTAssertFalse(button(app, "session.parameters").isEnabled)
        button(app, "session.connect-button").click()
        XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "disconnected"))
    }

    func testDeviceRemovalShowsRecoverableError() {
        let app = launch(scenario: "device-removal")
        connect(app)
        XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "error", timeout: 6))
    }

    func testMainWindowRespectsMinimumSize() {
        let app = launch(scenario: "echo")
        XCTAssertGreaterThanOrEqual(app.windows.firstMatch.frame.width, 980)
        XCTAssertGreaterThanOrEqual(app.windows.firstMatch.frame.height, 680)
    }

    func testPresetAndSendSurfacesStayAligned() {
        let app = launch(scenario: "echo")
        ensurePresetInspector(app)
        assertWorkspaceAlignment(app)

        button(app, "session.presets-toggle").click()
        XCTAssertFalse(element(app, "presets.surface").waitForExistence(timeout: 1))
        button(app, "session.presets-toggle").click()
        assertWorkspaceAlignment(app)
        attachScreenshot(app, named: "workspace-aligned")
    }

    func testWorkspaceAlignmentWithLargeFontAndValidationError() {
        let app = launch(scenario: "echo", extraArguments: ["-ui-testing-font-scale", "xlarge", "-ui-testing-window-size", "minimum"])
        connect(app)
        ensurePresetInspector(app)
        assertWorkspaceAlignment(app)
        selectSegment(app, container: "send.format", title: "HEX")
        let editor = app.textViews["send.editor"].firstMatch
        editor.click()
        editor.typeText("0")
        XCTAssertTrue(element(app, "send.validation-error").waitForExistence(timeout: 2))
        assertWorkspaceAlignment(app)
        attachScreenshot(app, named: "workspace-aligned-validation")
    }

    func testToolbarProvidesWidePortPickerAndLargeIconTargets() {
        let app = launch(scenario: "echo")
        let portPicker = element(app, "session.port-picker")
        XCTAssertTrue(portPicker.waitForExistence(timeout: 5))
        XCTAssertEqual(portPicker.value as? String, "cu.Bluetooth-Incoming-Port")

        for identifier in ["session.refresh", "session.parameters", "session.presets-toggle", "log.toggle"] {
            let control = button(app, identifier)
            XCTAssertTrue(control.exists, "Missing toolbar button \(identifier)")
            XCTAssertGreaterThanOrEqual(control.frame.width, 32, "Toolbar button \(identifier) is too narrow")
            XCTAssertGreaterThanOrEqual(control.frame.height, 32, "Toolbar button \(identifier) is too short")
        }
    }

    func testToolbarSelectsHighSpeedBaudRate() {
        let app = launch(scenario: "echo")
        let baudRate = element(app, "session.baud-rate")
        XCTAssertTrue(baudRate.waitForExistence(timeout: 5))
        baudRate.click()
        let highSpeedRate = app.menuItems["921,600"]
        XCTAssertTrue(highSpeedRate.waitForExistence(timeout: 2))
        highSpeedRate.click()
        XCTAssertTrue(waitForValue(baudRate, "921,600"))
    }

    func testHexInputIsRejectedWithValidationError() {
        let app = launch(scenario: "echo")
        connect(app)
        selectSegment(app, container: "send.format", title: "HEX")

        let editor = app.textViews["send.editor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 3))
        editor.click()
        editor.typeText("0")

        XCTAssertTrue(element(app, "send.validation-error").waitForExistence(timeout: 2))
        XCTAssertFalse(button(app, "send.button").isEnabled)
    }

    func testPauseShowsBannerAndResumeHidesIt() {
        let app = launch(scenario: "burst")
        connect(app)
        button(app, "console.pause").click()
        let banner = element(app, "console.paused-banner")
        XCTAssertTrue(banner.waitForExistence(timeout: 2))

        button(app, "console.pause").click()
        XCTAssertFalse(element(app, "console.paused-banner").waitForExistence(timeout: 1))
    }

    func testConsoleSearchOpensWithCommandFFindsMatchesAndClosesWithEscape() {
        let app = launch(scenario: "burst")
        connect(app)
        XCTAssertTrue(waitForConsole(app, containing: "FIRST"))

        app.typeKey("f", modifierFlags: .command)
        let searchBar = element(app, "console.search.bar")
        XCTAssertTrue(searchBar.waitForExistence(timeout: 3))

        let field = app.textFields["console.search.field"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 2))
        field.click()
        field.typeText("FIRST")
        // Commit marked text when the desktop is using an input method.
        field.typeKey(.return, modifierFlags: [])

        let count = element(app, "console.search.count")
        XCTAssertTrue(count.waitForExistence(timeout: 3))
        XCTAssertTrue((count.value as? String)?.contains("1 /") == true || count.label.contains("1 /"))

        app.typeKey(XCUIKeyboardKey.escape.rawValue, modifierFlags: [])
        XCTAssertFalse(searchBar.waitForExistence(timeout: 2))
    }

    func testReceiveFormatSwitchReprojectsRecordsAsHex() {
        let app = launch(scenario: "burst")
        connect(app)
        XCTAssertTrue(waitForConsole(app, containing: "FIRST"))

        selectSegment(app, container: "console.display-format", title: "HEX")

        XCTAssertTrue(waitForConsole(app, containing: "46 49"))
    }

    func testPresetCanBeCreatedSentAndDeleted() {
        let app = launch(scenario: "echo")
        connect(app)
        ensurePresetInspector(app)

        button(app, "presets.add").click()
        let name = app.textFields["presets.editor.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 3))
        name.click()
        name.typeText("复位")
        let content = app.textViews["presets.editor.content"]
        content.click()
        content.typeText("AT")
        button(app, "presets.editor.save").click()

        let preset = app.staticTexts["复位"]
        XCTAssertTrue(preset.waitForExistence(timeout: 3))

        let inspector = element(app, "presets.inspector")
        preset.firstMatch.click()
        XCTAssertTrue(waitForConsole(app, containing: "AT"))
        attachScreenshot(app, named: "preset-list")

        let actions = inspector.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "presets.actions."))
            .firstMatch
        XCTAssertTrue(actions.waitForExistence(timeout: 2))
        actions.click()
        let delete = app.menuItems.matching(NSPredicate(format: "identifier BEGINSWITH %@", "presets.delete.")).firstMatch
        XCTAssertTrue(delete.waitForExistence(timeout: 2))
        delete.click()
        XCTAssertFalse(app.staticTexts["复位"].waitForExistence(timeout: 2))
    }

    func testLoggingToggleReflectsRecordingState() {
        let app = launch(scenario: "echo")
        connect(app)
        XCTAssertTrue(waitForValue(element(app, "status.log"), "inactive"))

        button(app, "log.toggle").click()
        XCTAssertTrue(waitForValue(element(app, "status.log"), "recording", timeout: 3))

        button(app, "log.toggle").click()
        XCTAssertTrue(waitForValue(element(app, "status.log"), "inactive", timeout: 3))
    }

    func testAutoSendLoopCanStartAndStop() {
        let app = launch(scenario: "auto-send")
        connect(app)
        selectSegment(app, container: "send.format", title: "HEX")
        let editor = app.textViews["send.editor"]
        editor.click()
        editor.typeText("41")

        button(app, "auto-send.toggle").click()
        XCTAssertTrue(element(app, "auto-send.status").waitForExistence(timeout: 3))
        XCTAssertEqual(button(app, "auto-send.toggle").label, "停止循环")

        button(app, "auto-send.toggle").click()
        XCTAssertFalse(element(app, "auto-send.status").waitForExistence(timeout: 2))
    }

    func testSendFormatAndActionsStayUsableWithLargeFont() {
        let app = launch(scenario: "auto-send", extraArguments: ["-ui-testing-font-scale", "xlarge"])
        connect(app)
        ensurePresetInspector(app)
        let toolbar = element(app, "send.toolbar")
        let interval = app.textFields["auto-send.interval"].firstMatch
        let count = app.textFields["auto-send.count"].firstMatch
        let toggle = button(app, "auto-send.toggle")
        let actions = element(app, "send.actions")
        XCTAssertTrue(toolbar.waitForExistence(timeout: 3))
        XCTAssertTrue(actions.exists)
        for (row, controls) in [(toolbar, [element(app, "send.format"), element(app, "send.line-ending")]),
                                (actions, [interval, count, toggle, button(app, "send.button")])] {
            for control in controls {
                XCTAssertTrue(control.exists)
                XCTAssertTrue(control.isHittable)
                XCTAssertGreaterThanOrEqual(control.frame.minX, row.frame.minX - 1)
                XCTAssertLessThanOrEqual(control.frame.maxX, row.frame.maxX + 1)
                XCTAssertEqual(control.frame.midY, row.frame.midY, accuracy: 2)
            }
        }
        XCTAssertLessThanOrEqual(interval.frame.maxX, count.frame.minX)
        XCTAssertLessThanOrEqual(count.frame.maxX, toggle.frame.minX)
        XCTAssertFalse(button(app, "auto-send.settings-toggle").exists)
        count.click()
        count.typeText("20")
        XCTAssertEqual(count.value as? String, "20")

        let editor = app.textViews["send.editor"].firstMatch
        editor.click()
        editor.typeText("AT")
        toggle.click()
        XCTAssertTrue(element(app, "auto-send.status").waitForExistence(timeout: 3))
        assertWorkspaceAlignment(app)
        attachScreenshot(app, named: "send-actions-running")
        toggle.click()
        XCTAssertFalse(element(app, "auto-send.status").waitForExistence(timeout: 2))
    }

    func testMenuShortcutsConnectAndTogglePause() {
        let app = launch(scenario: "echo")
        XCTAssertTrue(element(app, "session.workspace").waitForExistence(timeout: 5))

        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "connected", timeout: 3))

        app.typeKey("p", modifierFlags: [.command, .shift])
        XCTAssertTrue(element(app, "console.paused-banner").waitForExistence(timeout: 2))

        app.typeKey("p", modifierFlags: [.command, .shift])
        XCTAssertFalse(element(app, "console.paused-banner").waitForExistence(timeout: 1))
    }

    func testCoreControlsExposeAccessibleLabelsAndValues() {
        let app = launch(scenario: "echo")
        XCTAssertTrue(element(app, "session.workspace").waitForExistence(timeout: 5))

        XCTAssertEqual(element(app, "session.connection-status").value as? String, "disconnected")
        XCTAssertEqual(button(app, "session.connect-button").label, "连接")
        XCTAssertTrue(button(app, "send.button").label.contains("发送"))
        for identifier in ["status.rx", "status.tx", "status.records", "status.log"] {
            XCTAssertTrue(element(app, identifier).exists, "Missing status element \(identifier)")
        }
        XCTAssertEqual(element(app, "status.log").value as? String, "inactive")
    }

    func testAppearanceModesKeepWorkspaceUsable() {
        for mode in ["Dark", "Light"] {
            let app = launch(scenario: "echo", extraArguments: ["-AppleInterfaceStyle", mode])
            XCTAssertTrue(element(app, "session.workspace").waitForExistence(timeout: 5), "\(mode) workspace missing")
            button(app, "session.connect-button").click()
            XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "connected"), "\(mode) failed to connect")
            attachScreenshot(app, named: "appearance-\(mode.lowercased())")
            app.terminate()
        }
    }

    func testGlobalFontScaleChangesTextSize() {
        let standard = launch(scenario: "echo")
        let standardPlaceholder = element(standard, "presets.placeholder")
        XCTAssertTrue(standardPlaceholder.waitForExistence(timeout: 5))
        let baseHeight = standardPlaceholder.frame.height
        XCTAssertGreaterThan(baseHeight, 0)
        standard.terminate()

        let enlarged = launch(scenario: "echo", extraArguments: ["-ui-testing-font-scale", "xlarge"])
        let enlargedPlaceholder = element(enlarged, "presets.placeholder")
        XCTAssertTrue(enlargedPlaceholder.waitForExistence(timeout: 5))
        XCTAssertGreaterThan(enlargedPlaceholder.frame.height, baseHeight, "全局字体“特大”应放大文本")
    }

    func testCaptureConnectionStateScreenshots() {
        let disconnected = launch(scenario: "echo")
        XCTAssertTrue(element(disconnected, "session.workspace").waitForExistence(timeout: 5))
        attachScreenshot(disconnected, named: "state-disconnected")

        let opening = launch(scenario: "opening")
        button(opening, "session.connect-button").click()
        XCTAssertTrue(waitForValue(element(opening, "session.connection-status"), "opening"))
        attachScreenshot(opening, named: "state-opening")

        let connected = launch(scenario: "echo")
        connect(connected)
        attachScreenshot(connected, named: "state-connected")

        let error = launch(scenario: "device-removal")
        connect(error)
        XCTAssertTrue(waitForValue(element(error, "session.connection-status"), "error", timeout: 6))
        attachScreenshot(error, named: "state-error")
    }

    @MainActor
    func testNewWindowKeepsAnIndependentSession() {
        let app = launch(scenario: "echo")
        XCTAssertTrue(element(app, "session.workspace").waitForExistence(timeout: 5))
        button(app, "session.connect-button").click()
        XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "connected"))

        app.typeKey("n", modifierFlags: .command)

        let statuses = app.descendants(matching: .any).matching(identifier: "session.connection-status")
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, statuses.count < 2 {
            usleep(200_000)
        }
        XCTAssertEqual(statuses.count, 2, "新建窗口应独立创建自己的会话")

        let values = (0..<statuses.count).compactMap { statuses.element(boundBy: $0).value as? String }
        XCTAssertTrue(values.contains("connected"), "原窗口应保持已连接")
        XCTAssertTrue(values.contains("disconnected"), "新窗口应是一个未连接的新会话")

        // 关闭新窗口只应结束它自己的会话，原窗口的连接必须保留。
        app.typeKey("w", modifierFlags: .command)
        let closeDeadline = Date().addingTimeInterval(5)
        while Date() < closeDeadline, statuses.count > 1 {
            usleep(200_000)
        }
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(statuses.element(boundBy: 0).value as? String, "connected")
    }

    private func launch(scenario: String, extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-testing-scenario", scenario] + extraArguments
        app.launch()
        return app
    }

    private func connect(_ app: XCUIApplication) {
        XCTAssertTrue(element(app, "session.workspace").waitForExistence(timeout: 5))
        button(app, "session.connect-button").click()
        XCTAssertTrue(waitForValue(element(app, "session.connection-status"), "connected"))
    }

    private func ensurePresetInspector(_ app: XCUIApplication) {
        if !element(app, "presets.inspector").waitForExistence(timeout: 2) {
            button(app, "session.presets-toggle").click()
            XCTAssertTrue(element(app, "presets.inspector").waitForExistence(timeout: 2))
        }
    }

    private func assertWorkspaceAlignment(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let console = element(app, "console.surface")
        let presets = element(app, "presets.surface")
        let editor = element(app, "send.surface")
        let actions = element(app, "send.actions")
        let send = button(app, "send.button")
        for surface in [console, presets, editor, actions, send] {
            XCTAssertTrue(surface.waitForExistence(timeout: 3), file: file, line: line)
            XCTAssertGreaterThan(surface.frame.height, 0, file: file, line: line)
        }
        let aligned = NSPredicate { _, _ in
            presets.frame.minX >= console.frame.maxX &&
                presets.frame.minY >= console.frame.minY &&
                presets.frame.maxY <= actions.frame.maxY + 1 &&
                abs(editor.frame.minX - actions.frame.minX) <= 1 &&
                abs(editor.frame.maxX - actions.frame.maxX) <= 1 &&
                send.frame.minY >= editor.frame.maxY &&
                abs(send.frame.maxX - editor.frame.maxX) <= 1 &&
                send.frame.height <= 40
        }
        XCTAssertTrue(
            XCTWaiter.wait(for: [expectation(for: aligned, evaluatedWith: app)], timeout: 3) == .completed,
            "Surface alignment: console=\(console.frame), presets=\(presets.frame), editor=\(editor.frame), actions=\(actions.frame), send=\(send.frame)",
            file: file, line: line
        )
    }

    private func selectSegment(_ app: XCUIApplication, container identifier: String, title: String) {
        let control = element(app, identifier)
        XCTAssertTrue(control.waitForExistence(timeout: 3), "Missing segmented control \(identifier)")
        if control.buttons[title].exists {
            control.buttons[title].click()
            return
        }
        if control.radioButtons[title].exists {
            control.radioButtons[title].click()
            return
        }
        // Some segmented pickers surface as a single toggle whose click advances
        // to the requested segment (e.g. the console ASCII/HEX control).
        if control.elementType == .checkBox {
            control.click()
            return
        }
        control.descendants(matching: .any).matching(NSPredicate(format: "label == %@", title)).firstMatch.click()
    }

    private func attachScreenshot(_ app: XCUIApplication, named name: String) {
        // Match UITestWindowPlacementBridge; window screenshots can fail off the primary display.
        let screens = XCUIScreen.screens
        let screenshot = screens.count > 1 ? screens[1].screenshot() : app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func switchValue(_ element: XCUIElement) -> Bool? {
        if let value = element.value as? NSNumber { return value.boolValue }
        switch element.value as? String {
        case "1", "on": return true
        case "0", "off": return false
        default: return nil
        }
    }

    private func button(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.buttons.matching(identifier: identifier).firstMatch
    }

    private func waitForValue(_ element: XCUIElement, _ value: String, timeout: TimeInterval = 2) -> Bool {
        NSPredicate(format: "value == %@", value).evaluate(with: element) ||
            XCTWaiter.wait(for: [expectation(for: NSPredicate(format: "value == %@", value), evaluatedWith: element)], timeout: timeout) == .completed
    }

    private func waitForConsole(_ app: XCUIApplication, containing value: String, timeout: TimeInterval = 3) -> Bool {
        let textView = app.textViews["console.records"]
        guard textView.waitForExistence(timeout: timeout) else { return false }
        let predicate = NSPredicate(format: "value CONTAINS %@", value)
        return XCTWaiter.wait(for: [expectation(for: predicate, evaluatedWith: textView)], timeout: timeout) == .completed
    }
}
