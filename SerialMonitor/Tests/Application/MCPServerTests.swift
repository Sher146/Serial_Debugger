import Foundation
import XCTest
import SerialCore
@testable import SerialMonitor

final class MCPServerTests: XCTestCase {
    func testRecordStoreTracksMonotonicSequenceAndMarkersAcrossTrims() async {
        let store = RecordStore(maximumRecords: 2, maximumBytes: 1_024)
        let s1 = await store.append(CommunicationRecord(direction: .received, rawBytes: Data("one\n".utf8), displayFormat: .ascii))
        let marker = await store.addMarker(label: "phase-1")
        let s2 = await store.append(CommunicationRecord(direction: .received, rawBytes: Data("two\n".utf8), displayFormat: .ascii))
        let s3 = await store.append(CommunicationRecord(direction: .received, rawBytes: Data("three\n".utf8), displayFormat: .ascii))

        XCTAssertEqual(s1, 1)
        XCTAssertEqual(marker.sequence, 2)
        XCTAssertEqual(s2, 3)
        XCTAssertEqual(s3, 4)
        let oldest = await store.oldestSequence()
        let latest = await store.latestSequence()
        XCTAssertEqual(oldest, 3)
        XCTAssertEqual(latest, 4)

        let afterMarker = await store.indexedRecords(afterSequence: marker.sequence)
        XCTAssertEqual(afterMarker.map(\.sequence), [3, 4])

        let matchedMarker = await store.latestMarker(matching: "PHASE-1")
        XCTAssertEqual(matchedMarker?.sequence, marker.sequence)
    }

    func testMCPProtocolRouterInitializeListAndReadTools() async throws {
        let port = MockSerialPort()
        await port.setPorts([SerialPortDescriptor(path: "/dev/cu.mcp-test", displayName: "cu.mcp-test")])
        let logger = FileLogService()
        let coordinator = SessionCoordinator(serialPort: port, logService: logger)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mcp-test", baudRate: 115_200))

        let logDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("serial-monitor-mcp-log-\(UUID().uuidString)", isDirectory: true)
        await coordinator.startLogging(configuration: LogConfiguration(
            directory: logDir,
            fileNamePrefix: "mcp",
            portName: "cu.mcp-test",
            fileFormat: .txt
        ))

        let catalog = MCPSessionCatalog()
        await catalog.register(
            id: "win-1",
            backend: coordinator,
            displayContext: MCPSessionDisplayContext(
                portPath: "/dev/cu.mcp-test",
                portName: "cu.mcp-test",
                baudRate: 115_200,
                receiveFormat: .ascii,
                textEncoding: .utf8,
                hexPresentation: HexPresentation()
            )
        )
        let router = MCPProtocolRouter(catalog: catalog, allowSend: false, serverVersion: "1.0.8")

        // Initialize + tools/list
        let initResponse = try await rpc(router, method: "initialize", id: 1)
        XCTAssertEqual(initResponse["result"]?.objectValue?["serverInfo"]?.objectValue?["name"]?.stringValue, "serial-monitor")

        let listToolsResponse = try await rpc(router, method: "tools/list", id: 2)
        let tools = listToolsResponse["result"]?.objectValue?["tools"]
        if case .array(let items)? = tools {
            XCTAssertEqual(items.count, 7)
        } else {
            XCTFail("Expected 7 tools in tools/list")
        }

        // Inject incoming serial bytes + marker
        await port.emitIncoming(Data("BOOT OK\r\n".utf8))
        try await waitUntil { await coordinator.latestSequence() >= 1 }

        let markerPayload = try await callTool(router, name: "add_marker", arguments: ["label": .string("after-boot")])
        XCTAssertEqual(markerPayload.isError, false)

        await port.emitIncoming(Data("WIFI_ERR code=42\r\n".utf8))
        try await waitUntil { await coordinator.latestSequence() >= 3 }

        // list_sessions
        let sessionsResult = try await callTool(router, name: "list_sessions")
        XCTAssertEqual(sessionsResult.isError, false)
        XCTAssertEqual(sessionsResult.json["active_session_id"]?.stringValue, "win-1")

        // read_output since_marker
        let readResult = try await callTool(router, name: "read_output", arguments: [
            "since_marker": .string("after-boot"),
            "include_timestamps": .bool(false)
        ])
        XCTAssertEqual(readResult.isError, false)
        if case .array(let lines)? = readResult.json["lines"] {
            XCTAssertEqual(lines.count, 1)
            XCTAssertEqual(lines[0].stringValue, "[RX] WIFI_ERR code=42")
        } else {
            XCTFail("Expected lines array")
        }

        // search_output with regex
        let searchResult = try await callTool(router, name: "search_output", arguments: [
            "query": .string("code=\\d+"),
            "is_regex": .bool(true)
        ])
        XCTAssertEqual(searchResult.isError, false)
        XCTAssertEqual(searchResult.json["total_matches"]?.intValue, 1)

        // get_log_file_info
        let logInfoResult = try await callTool(router, name: "get_log_file_info")
        XCTAssertEqual(logInfoResult.isError, false)
        XCTAssertEqual(logInfoResult.json["has_log_file"]?.boolValue, true)
        XCTAssertEqual(logInfoResult.json["format"]?.stringValue, "txt")

        // send_data must be blocked when allowSend is false
        let blockedSend = try await callTool(router, name: "send_data", arguments: ["payload": .string("AT")])
        XCTAssertEqual(blockedSend.isError, true)

        await coordinator.shutdown()
    }

    func testMCPSendDataAndWaitForOutputWhenSendAllowed() async throws {
        let port = MockSerialPort()
        await port.setPorts([SerialPortDescriptor(path: "/dev/cu.mcp-send", displayName: "cu.mcp-send")])
        let coordinator = SessionCoordinator(serialPort: port)
        await coordinator.connect(configuration: SerialConfiguration(path: "/dev/cu.mcp-send", baudRate: 115_200))

        let catalog = MCPSessionCatalog()
        await catalog.register(
            id: "win-1",
            backend: coordinator,
            displayContext: MCPSessionDisplayContext(
                portPath: "/dev/cu.mcp-send",
                portName: "cu.mcp-send",
                baudRate: 115_200,
                receiveFormat: .ascii,
                textEncoding: .utf8,
                hexPresentation: HexPresentation()
            )
        )
        let router = MCPProtocolRouter(catalog: catalog, allowSend: true, serverVersion: "1.0.8")

        // Simulate device replying shortly after write.
        Task {
            try? await Task.sleep(for: .milliseconds(80))
            await port.emitIncoming(Data("OK v1.2.3\r\n".utf8))
        }

        let sendResult = try await callTool(router, name: "send_data", arguments: [
            "payload": .string("AT+GMR"),
            "format": .string("ascii"),
            "line_ending": .string("crlf"),
            "wait_for_pattern": .string("OK v\\d+\\.\\d+\\.\\d+"),
            "timeout_ms": .int(3_000)
        ])
        XCTAssertEqual(sendResult.isError, false)
        XCTAssertEqual(sendResult.json["sent"]?.boolValue, true)
        XCTAssertEqual(sendResult.json["wait_result"]?.objectValue?["matched"]?.boolValue, true)

        let written = await port.writes()
        XCTAssertEqual(written, [Data("AT+GMR\r\n".utf8)])
        let records = await coordinator.recordsSnapshot()
        XCTAssertTrue(records.contains(where: { $0.direction == .transmitted && $0.source == .mcp }))

        await coordinator.shutdown()
    }

    func testMCPHTTPCodecSecurityAndServerRouting() async {
        XCTAssertTrue(MCPHTTPCodec.isAllowedHost("127.0.0.1:47321"))
        XCTAssertTrue(MCPHTTPCodec.isAllowedHost("localhost:47321"))
        XCTAssertFalse(MCPHTTPCodec.isAllowedHost("evil.example.com:47321"))

        XCTAssertTrue(MCPHTTPCodec.isAllowedOrigin(nil))
        XCTAssertTrue(MCPHTTPCodec.isAllowedOrigin("http://127.0.0.1:3000"))
        XCTAssertFalse(MCPHTTPCodec.isAllowedOrigin("https://evil.example.com"))

        XCTAssertTrue(MCPHTTPCodec.isAuthorized(authorizationHeader: "Bearer secret-token", expectedToken: "secret-token"))
        XCTAssertFalse(MCPHTTPCodec.isAuthorized(authorizationHeader: "Bearer wrong", expectedToken: "secret-token"))
        XCTAssertFalse(MCPHTTPCodec.isAuthorized(authorizationHeader: nil, expectedToken: "secret-token"))

        let router = MCPProtocolRouter(catalog: MCPSessionCatalog())
        let server = LocalMCPHTTPServer(router: router)
        await server.updateAuthToken("tok-123")

        let unauth = await server.handle(MCPHTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: ["host": "127.0.0.1:47321"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        ))
        XCTAssertTrue(String(decoding: unauth, as: UTF8.self).hasPrefix("HTTP/1.1 401"))

        let badOrigin = await server.handle(MCPHTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: ["host": "127.0.0.1:47321", "origin": "https://attacker.test", "authorization": "Bearer tok-123"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        ))
        XCTAssertTrue(String(decoding: badOrigin, as: UTF8.self).hasPrefix("HTTP/1.1 403"))

        let ok = await server.handle(MCPHTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: ["host": "127.0.0.1:47321", "authorization": "Bearer tok-123"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        ))
        XCTAssertTrue(String(decoding: ok, as: UTF8.self).hasPrefix("HTTP/1.1 200"))
    }

    private func rpc(_ router: MCPProtocolRouter, method: String, id: Int64, params: MCPJSONValue? = nil) async throws -> [String: MCPJSONValue] {
        var payload: [String: MCPJSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .int(id),
            "method": .string(method)
        ]
        if let params { payload["params"] = params }
        let data = try JSONEncoder().encode(MCPJSONValue.object(payload))
        let response = await router.handleHTTPJSONRPC(data)
        XCTAssertEqual(response.statusCode, 200)
        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: response.body)
        return try XCTUnwrap(decoded.objectValue)
    }

    private func callTool(
        _ router: MCPProtocolRouter,
        name: String,
        arguments: [String: MCPJSONValue] = [:]
    ) async throws -> (isError: Bool, json: [String: MCPJSONValue]) {
        let envelope = try await rpc(
            router,
            method: "tools/call",
            id: 99,
            params: .object([
                "name": .string(name),
                "arguments": .object(arguments)
            ])
        )
        let result = try XCTUnwrap(envelope["result"]?.objectValue)
        let isError = result["isError"]?.boolValue ?? false
        if case .array(let content)? = result["content"],
           let text = content.first?.objectValue?["text"]?.stringValue,
           let parsed = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8)).objectValue {
            return (isError, parsed)
        }
        XCTFail("Malformed tool result")
        return (true, [:])
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition not met in time")
    }
}
