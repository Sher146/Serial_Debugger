import Foundation
import SerialCore

struct MCPSessionDisplayContext: Sendable, Equatable {
    var portPath: String
    var portName: String
    var baudRate: Int
    var receiveFormat: DisplayFormat
    var textEncoding: TextEncodingPreference
    var hexPresentation: HexPresentation
}

protocol MCPSessionBackend: Sendable {
    func subscribe() async -> AsyncStream<SessionEvent>
    func currentState() async -> SessionState
    func statisticsSnapshot() async -> RecordStatistics
    func indexedRecords(afterSequence: UInt64?) async -> [IndexedCommunicationRecord]
    func latestSequence() async -> UInt64
    func oldestSequence() async -> UInt64?
    func addMarker(label: String) async -> RecordMarker
    func latestMarker(matching label: String) async -> RecordMarker?
    func allMarkers() async -> [RecordMarker]
    func currentLogFileInfo() async -> LogFileInfo?
    func currentLogStatus() async -> LogStatus
    func sendForMCP(_ request: SendRequest) async -> SendResult
}

extension SessionCoordinator: MCPSessionBackend {}

struct MCPRegisteredSession: Sendable {
    let id: String
    let backend: any MCPSessionBackend
    var displayContext: MCPSessionDisplayContext
}

actor MCPSessionCatalog {
    private var sessions: [String: MCPRegisteredSession] = [:]
    private var orderedIDs: [String] = []
    private var activeID: String?

    func register(id: String, backend: any MCPSessionBackend, displayContext: MCPSessionDisplayContext) {
        sessions[id] = MCPRegisteredSession(id: id, backend: backend, displayContext: displayContext)
        if !orderedIDs.contains(id) {
            orderedIDs.append(id)
        }
        if activeID == nil {
            activeID = id
        }
    }

    func updateDisplayContext(id: String, _ context: MCPSessionDisplayContext) {
        guard var existing = sessions[id] else { return }
        existing.displayContext = context
        sessions[id] = existing
    }

    func activate(id: String) {
        guard sessions[id] != nil else { return }
        activeID = id
    }

    func unregister(id: String) {
        sessions.removeValue(forKey: id)
        orderedIDs.removeAll { $0 == id }
        if activeID == id {
            activeID = orderedIDs.first
        }
    }

    func allSessions() -> (activeID: String?, sessions: [MCPRegisteredSession]) {
        let list = orderedIDs.compactMap { sessions[$0] }
        return (activeID, list)
    }

    func resolveSession(id: String?) -> MCPRegisteredSession? {
        if let id, !id.isEmpty {
            return sessions[id]
        }
        if let activeID, let active = sessions[activeID] {
            return active
        }
        if let firstID = orderedIDs.first {
            return sessions[firstID]
        }
        return nil
    }
}

enum MCPJSONValue: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MCPJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: MCPJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): Int(exactly: value)
        case .double(let value): Int(exactly: value)
        default: nil
        }
    }

    var uint64Value: UInt64? {
        switch self {
        case .int(let value) where value >= 0: UInt64(value)
        case .double(let value) where value >= 0: UInt64(exactly: value)
        default: nil
        }
    }

    var objectValue: [String: MCPJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

struct MCPHTTPHandlerResponse: Sendable, Equatable {
    let statusCode: Int
    let contentType: String
    let body: Data
}

struct MCPProjectedLine: Sendable, Equatable {
    let sequence: UInt64
    let timestamp: Date
    let tag: String
    let text: String
}

enum MCPLineProjector {
    enum OutputFormat: String, Sendable {
        case ascii
        case hex
        case both
    }

    enum DirectionFilter: String, Sendable {
        case all
        case rx
        case tx
    }

    static func project(
        records: [IndexedCommunicationRecord],
        markers: [RecordMarker] = [],
        format: OutputFormat,
        direction: DirectionFilter,
        textEncoding: TextEncodingPreference,
        hexPresentation: HexPresentation
    ) -> [MCPProjectedLine] {
        var result: [MCPProjectedLine] = []
        var pendingBytes: [UInt8] = []
        var pendingTimestamp = Date.distantPast
        var pendingSeq: UInt64 = 0

        func flushPending() {
            guard !pendingBytes.isEmpty else { return }
            let data = Data(pendingBytes)
            pendingBytes.removeAll(keepingCapacity: true)
            let decoded = trimLineEndings(TextPayloadCodec.decodeForDisplay(data, encoding: textEncoding))
            let rendered: String
            switch format {
            case .ascii:
                rendered = decoded
            case .hex:
                rendered = HexCodec.encode(data, presentation: hexPresentation)
            case .both:
                rendered = "\(decoded)  |  \(HexCodec.encode(data, presentation: hexPresentation))"
            }
            result.append(MCPProjectedLine(sequence: pendingSeq, timestamp: pendingTimestamp, tag: "RX", text: rendered))
            pendingTimestamp = .distantPast
            pendingSeq = 0
        }

        let sortedMarkers = direction == .all ? markers.sorted { $0.sequence < $1.sequence } : []
        var markerIndex = 0

        func emitMarkers(upTo sequence: UInt64) {
            while markerIndex < sortedMarkers.count && sortedMarkers[markerIndex].sequence < sequence {
                flushPending()
                let marker = sortedMarkers[markerIndex]
                result.append(MCPProjectedLine(sequence: marker.sequence, timestamp: marker.timestamp, tag: "MARKER", text: marker.label))
                markerIndex += 1
            }
        }

        for entry in records {
            emitMarkers(upTo: entry.sequence)
            let record = entry.record
            if direction == .rx && record.direction != .received { continue }
            if direction == .tx && record.direction != .transmitted { continue }

            if record.direction == .received && (format == .ascii || format == .both) {
                if pendingBytes.isEmpty {
                    pendingTimestamp = record.timestamp
                }
                pendingSeq = entry.sequence
                pendingBytes.append(contentsOf: record.rawBytes)
                while let newlineIndex = pendingBytes.firstIndex(of: 0x0A) {
                    let lineData = Data(pendingBytes[0..<newlineIndex])
                    pendingBytes.removeSubrange(0...newlineIndex)
                    let decoded = trimLineEndings(TextPayloadCodec.decodeForDisplay(lineData, encoding: textEncoding))
                    let rendered = format == .both
                        ? "\(decoded)  |  \(HexCodec.encode(lineData, presentation: hexPresentation))"
                        : decoded
                    result.append(MCPProjectedLine(sequence: entry.sequence, timestamp: pendingTimestamp, tag: "RX", text: rendered))
                    if !pendingBytes.isEmpty {
                        pendingTimestamp = record.timestamp
                    }
                }
                continue
            }

            flushPending()

            if record.direction == .received {
                let hex = HexCodec.encode(record.rawBytes, presentation: hexPresentation)
                if !hex.isEmpty {
                    result.append(MCPProjectedLine(sequence: entry.sequence, timestamp: record.timestamp, tag: "RX", text: hex))
                }
                continue
            }

            let tag = record.source == .mcp ? "TX][AI" : "TX"
            var rendered: String
            switch format {
            case .ascii:
                rendered = trimLineEndings(TextPayloadCodec.decodeForDisplay(record.rawBytes, encoding: textEncoding))
            case .hex:
                rendered = HexCodec.encode(record.rawBytes, presentation: hexPresentation)
            case .both:
                let decoded = trimLineEndings(TextPayloadCodec.decodeForDisplay(record.rawBytes, encoding: textEncoding))
                let hex = HexCodec.encode(record.rawBytes, presentation: hexPresentation)
                rendered = "\(decoded)  |  \(hex)"
            }
            if case .failed(let error)? = record.sendResult {
                rendered += " [发送失败: \(error.localizedDescription)]"
            }
            result.append(MCPProjectedLine(sequence: entry.sequence, timestamp: record.timestamp, tag: tag, text: rendered))
        }

        flushPending()
        while markerIndex < sortedMarkers.count {
            let marker = sortedMarkers[markerIndex]
            result.append(MCPProjectedLine(sequence: marker.sequence, timestamp: marker.timestamp, tag: "MARKER", text: marker.label))
            markerIndex += 1
        }
        return result
    }

    static func formatLine(_ line: MCPProjectedLine, includeTimestamp: Bool, formatter: DateFormatter) -> String {
        if includeTimestamp {
            return "\(formatter.string(from: line.timestamp)) [\(line.tag)] \(line.text)"
        }
        return "[\(line.tag)] \(line.text)"
    }

    private static func trimLineEndings(_ text: String) -> String {
        var scalars = text.unicodeScalars
        while let last = scalars.last, last == "\r" || last == "\n" {
            scalars.removeLast()
        }
        return String(scalars)
    }
}

actor MCPProtocolRouter {
    private static let protocolVersion = "2025-03-26"
    private static let maxSendPayloadBytes = 64 * 1_024
    private static let maxSendsPerWindow = 30
    private static let rateLimitWindow: Duration = .seconds(10)

    private let catalog: MCPSessionCatalog
    private let serverVersion: String
    private var allowSend: Bool
    private var recentSendInstants: [ContinuousClock.Instant] = []
    private let clock = ContinuousClock()
    private let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    init(catalog: MCPSessionCatalog, allowSend: Bool = false, serverVersion: String = "1.0.10") {
        self.catalog = catalog
        self.allowSend = allowSend
        self.serverVersion = serverVersion
    }

    func setAllowSend(_ allowed: Bool) {
        allowSend = allowed
    }

    func isSendAllowed() -> Bool {
        allowSend
    }

    func handleHTTPJSONRPC(_ data: Data) async -> MCPHTTPHandlerResponse {
        let request: JSONRPCRequest
        do {
            request = try JSONDecoder().decode(JSONRPCRequest.self, from: data)
        } catch {
            return jsonRPCError(id: nil, code: -32_700, message: "Parse error: \(error.localizedDescription)")
        }

        // JSON-RPC notifications have no id and require 202 Accepted with empty body.
        guard let requestID = request.id else {
            return MCPHTTPHandlerResponse(statusCode: 202, contentType: "application/json", body: Data())
        }

        switch request.method {
        case "initialize":
            let result: MCPJSONValue = .object([
                "protocolVersion": .string(Self.protocolVersion),
                "capabilities": .object([
                    "tools": .object([:])
                ]),
                "serverInfo": .object([
                    "name": .string("serial-monitor"),
                    "version": .string(serverVersion)
                ])
            ])
            return jsonRPCResult(id: requestID, result: result)

        case "ping":
            return jsonRPCResult(id: requestID, result: .object([:]))

        case "tools/list":
            return jsonRPCResult(id: requestID, result: .object(["tools": .array(Self.toolDefinitions)]))

        case "tools/call":
            guard let params = request.params?.objectValue,
                  let name = params["name"]?.stringValue else {
                return jsonRPCError(id: requestID, code: -32_602, message: "Missing tool name")
            }
            let arguments = params["arguments"]?.objectValue ?? [:]
            let toolResponse = await callTool(name: name, arguments: arguments)
            return jsonRPCResult(id: requestID, result: toolResponse)

        default:
            return jsonRPCError(id: requestID, code: -32_601, message: "Method not found: \(request.method)")
        }
    }

    private func callTool(name: String, arguments: [String: MCPJSONValue]) async -> MCPJSONValue {
        switch name {
        case "list_sessions":
            return await toolListSessions()
        case "read_output":
            return await toolReadOutput(arguments: arguments)
        case "search_output":
            return await toolSearchOutput(arguments: arguments)
        case "wait_for_output":
            return await toolWaitForOutput(arguments: arguments)
        case "add_marker":
            return await toolAddMarker(arguments: arguments)
        case "send_data":
            return await toolSendData(arguments: arguments)
        case "get_log_file_info":
            return await toolGetLogFileInfo(arguments: arguments)
        default:
            return toolResult(.object(["error": .string("Unknown tool: \(name)")]), isError: true)
        }
    }

    private func toolListSessions() async -> MCPJSONValue {
        let (activeID, sessions) = await catalog.allSessions()
        var items: [MCPJSONValue] = []
        for session in sessions {
            let state = await session.backend.currentState()
            let stats = await session.backend.statisticsSnapshot()
            let latestSeq = await session.backend.latestSequence()
            let oldestSeq = await session.backend.oldestSequence()
            let logStatus = await session.backend.currentLogStatus()
            let markers = await session.backend.allMarkers()

            let stateLabel: String
            switch state {
            case .disconnected: stateLabel = "disconnected"
            case .opening: stateLabel = "opening"
            case .connected: stateLabel = "connected"
            case .reconnecting: stateLabel = "reconnecting"
            case .closing: stateLabel = "closing"
            case .error: stateLabel = "error"
            }

            let logLabel: String
            switch logStatus {
            case .inactive: logLabel = "inactive"
            case .recording: logLabel = "recording"
            case .failed: logLabel = "failed"
            }

            items.append(.object([
                "session_id": .string(session.id),
                "port_path": .string(session.displayContext.portPath),
                "port_name": .string(session.displayContext.portName),
                "baud_rate": .int(Int64(session.displayContext.baudRate)),
                "state": .string(stateLabel),
                "receive_format": .string(session.displayContext.receiveFormat.rawValue),
                "text_encoding": .string(session.displayContext.textEncoding.rawValue),
                "latest_seq": .int(Int64(latestSeq)),
                "oldest_seq": oldestSeq.map { .int(Int64($0)) } ?? .null,
                "record_count": .int(Int64(stats.recordCount)),
                "rx_bytes": .int(Int64(stats.receivedByteCount)),
                "tx_bytes": .int(Int64(stats.transmittedByteCount)),
                "log_status": .string(logLabel),
                "marker_count": .int(Int64(markers.count)),
                "allow_ai_send": .bool(allowSend)
            ]))
        }

        return toolResult(.object([
            "active_session_id": activeID.map(MCPJSONValue.string) ?? .null,
            "allow_ai_send": .bool(allowSend),
            "sessions": .array(items)
        ]), isError: false)
    }

    private func toolReadOutput(arguments: [String: MCPJSONValue]) async -> MCPJSONValue {
        guard let session = await resolveSession(from: arguments) else {
            return toolResult(.object(["error": .string("没有可用的串口会话窗口")]), isError: true)
        }

        let format = parseOutputFormat(arguments["format"]?.stringValue, fallback: session.displayContext.receiveFormat)
        let direction = parseDirection(arguments["direction"]?.stringValue)
        let includeTimestamps = arguments["include_timestamps"]?.boolValue ?? true
        let tailLines = min(1_000, max(1, arguments["tail_lines"]?.intValue ?? 100))
        let maxChars = min(200_000, max(32, arguments["max_chars"]?.intValue ?? 24_000))

        var effectiveAfterSeq = arguments["after_seq"]?.uint64Value
        if let markerLabel = arguments["since_marker"]?.stringValue, !markerLabel.isEmpty {
            guard let marker = await session.backend.latestMarker(matching: markerLabel) else {
                return toolResult(.object(["error": .string("未找到匹配的标记：\(markerLabel)")]), isError: true)
            }
            effectiveAfterSeq = max(effectiveAfterSeq ?? 0, marker.sequence)
        }

        let oldestSeq = await session.backend.oldestSequence()
        let latestSeq = await session.backend.latestSequence()
        let droppedBeforeSeq: UInt64?
        if let afterSeq = effectiveAfterSeq, let oldestSeq, afterSeq > 0, afterSeq + 1 < oldestSeq {
            droppedBeforeSeq = oldestSeq
        } else {
            droppedBeforeSeq = nil
        }

        let records = await session.backend.indexedRecords(afterSequence: effectiveAfterSeq)
        let allMarkers = await session.backend.allMarkers()
        let relevantMarkers = effectiveAfterSeq.map { seq in allMarkers.filter { $0.sequence > seq } } ?? allMarkers

        var projected = MCPLineProjector.project(
            records: records,
            markers: relevantMarkers,
            format: format,
            direction: direction,
            textEncoding: session.displayContext.textEncoding,
            hexPresentation: session.displayContext.hexPresentation
        )

        var truncatedByTail = false
        if effectiveAfterSeq == nil && projected.count > tailLines {
            projected = Array(projected.suffix(tailLines))
            truncatedByTail = true
        }

        // Group contiguous lines sharing the same sequence so max_chars never
        // splits a multi-line record mid-sequence and skips its remaining lines
        // on the next after_seq call.
        var groups: [(sequence: UInt64, lines: [String], charCount: Int)] = []
        for line in projected {
            let text = MCPLineProjector.formatLine(line, includeTimestamp: includeTimestamps, formatter: timestampFormatter)
            let cost = text.count + 1
            if let last = groups.last, last.sequence == line.sequence {
                groups[groups.count - 1].lines.append(text)
                groups[groups.count - 1].charCount += cost
            } else {
                groups.append((sequence: line.sequence, lines: [text], charCount: cost))
            }
        }

        var formattedLines: [String] = []
        var totalChars = 0
        var lastReturnedSeq: UInt64?
        var truncatedByChars = false
        for group in groups {
            if !formattedLines.isEmpty && totalChars + group.charCount > maxChars {
                truncatedByChars = true
                break
            }
            formattedLines.append(contentsOf: group.lines)
            totalChars += group.charCount
            lastReturnedSeq = group.sequence
        }

        let truncated = truncatedByTail || truncatedByChars
        let nextSeq: UInt64
        if truncatedByChars, let lastReturnedSeq {
            nextSeq = lastReturnedSeq
        } else {
            nextSeq = latestSeq
        }
        return toolResult(.object([
            "session_id": .string(session.id),
            "next_seq": .int(Int64(nextSeq)),
            "latest_seq": .int(Int64(latestSeq)),
            "dropped_before_seq": droppedBeforeSeq.map { .int(Int64($0)) } ?? .null,
            "truncated": .bool(truncated),
            "line_count": .int(Int64(formattedLines.count)),
            "lines": .array(formattedLines.map(MCPJSONValue.string))
        ]), isError: false)
    }

    private func toolSearchOutput(arguments: [String: MCPJSONValue]) async -> MCPJSONValue {
        guard let session = await resolveSession(from: arguments) else {
            return toolResult(.object(["error": .string("没有可用的串口会话窗口")]), isError: true)
        }
        guard let query = arguments["query"]?.stringValue, !query.isEmpty else {
            return toolResult(.object(["error": .string("缺少搜索关键字 query")]), isError: true)
        }

        let isRegex = arguments["is_regex"]?.boolValue ?? false
        let caseSensitive = arguments["case_sensitive"]?.boolValue ?? false
        let contextLines = min(10, max(0, arguments["context_lines"]?.intValue ?? 2))
        let maxMatches = min(200, max(1, arguments["max_matches"]?.intValue ?? 50))
        let direction = parseDirection(arguments["direction"]?.stringValue)
        let format = parseOutputFormat(arguments["format"]?.stringValue, fallback: session.displayContext.receiveFormat)

        let records = await session.backend.indexedRecords(afterSequence: nil)
        let markers = await session.backend.allMarkers()
        let projected = MCPLineProjector.project(
            records: records,
            markers: markers,
            format: format,
            direction: direction,
            textEncoding: session.displayContext.textEncoding,
            hexPresentation: session.displayContext.hexPresentation
        )
        let formatted = projected.map { MCPLineProjector.formatLine($0, includeTimestamp: true, formatter: timestampFormatter) }

        let options = ConsoleSearchOptions(isCaseSensitive: caseSensitive, usesRegularExpression: isRegex)
        var hitIndices: [Int] = []
        var totalHits = 0
        for (index, line) in formatted.enumerated() {
            let result = ConsoleSearchEngine.search(in: line, query: query, options: options, maximumMatches: 1)
            if let errorMessage = result.errorMessage {
                return toolResult(.object(["error": .string("正则表达式无效：\(errorMessage)")]), isError: true)
            }
            if !result.matches.isEmpty {
                totalHits += 1
                if hitIndices.count < maxMatches {
                    hitIndices.append(index)
                }
            }
        }

        let matchObjects: [MCPJSONValue] = hitIndices.map { index in
            let start = max(0, index - contextLines)
            let end = min(formatted.count - 1, index + contextLines)
            let contextSlice = (start...end).map { MCPJSONValue.string(formatted[$0]) }
            return .object([
                "line_index": .int(Int64(index + 1)),
                "sequence": .int(Int64(projected[index].sequence)),
                "line": .string(formatted[index]),
                "context": .array(contextSlice)
            ])
        }

        return toolResult(.object([
            "session_id": .string(session.id),
            "query": .string(query),
            "total_matches": .int(Int64(totalHits)),
            "returned_matches": .int(Int64(matchObjects.count)),
            "truncated": .bool(totalHits > matchObjects.count),
            "matches": .array(matchObjects)
        ]), isError: false)
    }

    private func toolWaitForOutput(arguments: [String: MCPJSONValue]) async -> MCPJSONValue {
        guard let session = await resolveSession(from: arguments) else {
            return toolResult(.object(["error": .string("没有可用的串口会话窗口")]), isError: true)
        }
        guard let pattern = arguments["pattern"]?.stringValue, !pattern.isEmpty else {
            return toolResult(.object(["error": .string("缺少匹配模式 pattern")]), isError: true)
        }

        let isRegex = arguments["is_regex"]?.boolValue ?? true
        let caseSensitive = arguments["case_sensitive"]?.boolValue ?? false
        let timeoutMs = min(60_000, max(100, arguments["timeout_ms"]?.intValue ?? 10_000))
        let format = parseOutputFormat(arguments["format"]?.stringValue, fallback: session.displayContext.receiveFormat)
        let afterSeq: UInt64
        if let provided = arguments["after_seq"]?.uint64Value {
            afterSeq = provided
        } else {
            afterSeq = await session.backend.latestSequence()
        }

        let waitResult = await waitForOutput(
            session: session,
            pattern: pattern,
            isRegex: isRegex,
            caseSensitive: caseSensitive,
            afterSeq: afterSeq,
            format: format,
            timeoutMs: timeoutMs
        )
        switch waitResult {
        case .success(let payload):
            return toolResult(payload, isError: false)
        case .failure(let message):
            return toolResult(.object(["error": .string(message)]), isError: true)
        }
    }

    private func toolAddMarker(arguments: [String: MCPJSONValue]) async -> MCPJSONValue {
        guard let session = await resolveSession(from: arguments) else {
            return toolResult(.object(["error": .string("没有可用的串口会话窗口")]), isError: true)
        }
        let label = arguments["label"]?.stringValue ?? "Marker"
        let marker = await session.backend.addMarker(label: label)
        return toolResult(.object([
            "session_id": .string(session.id),
            "marker_seq": .int(Int64(marker.sequence)),
            "label": .string(marker.label),
            "timestamp": .string(timestampFormatter.string(from: marker.timestamp))
        ]), isError: false)
    }

    private func toolSendData(arguments: [String: MCPJSONValue]) async -> MCPJSONValue {
        guard allowSend else {
            return toolResult(.object([
                "error": .string("AI 发送权限未开启。请在 Serial Monitor「设置 → AI 协作（MCP）」中启用“允许 AI 向串口发送数据”。")
            ]), isError: true)
        }
        guard let session = await resolveSession(from: arguments) else {
            return toolResult(.object(["error": .string("没有可用的串口会话窗口")]), isError: true)
        }
        guard let payloadText = arguments["payload"]?.stringValue else {
            return toolResult(.object(["error": .string("缺少发送内容 payload")]), isError: true)
        }

        let formatRaw = arguments["format"]?.stringValue?.lowercased() ?? "ascii"
        let format: DisplayFormat = formatRaw == "hex" ? .hex : .ascii
        let lineEndingRaw = arguments["line_ending"]?.stringValue?.lowercased() ?? (format == .hex ? "none" : "crlf")
        let lineEnding: LineEnding
        switch lineEndingRaw {
        case "none": lineEnding = .none
        case "cr": lineEnding = .cr
        case "lf": lineEnding = .lf
        case "crlf": lineEnding = .crlf
        default:
            return toolResult(.object(["error": .string("不支持的行结束符：\(lineEndingRaw)")]), isError: true)
        }

        let request: SendRequest
        do {
            request = try SendPayloadEncoder.encode(
                text: payloadText,
                format: format,
                lineEnding: lineEnding,
                textEncoding: session.displayContext.textEncoding,
                source: .mcp
            )
        } catch {
            return toolResult(.object(["error": .string(error.localizedDescription)]), isError: true)
        }

        guard request.payload.count <= Self.maxSendPayloadBytes else {
            return toolResult(.object(["error": .string("单次发送数据不能超过 \(Self.maxSendPayloadBytes) 字节")]), isError: true)
        }

        let waitPattern: String?
        if let rawPattern = arguments["wait_for_pattern"]?.stringValue, !rawPattern.isEmpty {
            waitPattern = rawPattern
        } else {
            waitPattern = nil
        }
        let waitIsRegex = arguments["is_regex"]?.boolValue ?? true
        let waitCaseSensitive = arguments["case_sensitive"]?.boolValue ?? false
        if let waitPattern,
           let patternError = validateSearchPattern(
               waitPattern,
               options: ConsoleSearchOptions(isCaseSensitive: waitCaseSensitive, usesRegularExpression: waitIsRegex)
           ) {
            return toolResult(.object(["error": .string(patternError)]), isError: true)
        }

        guard checkSendRateLimit() else {
            return toolResult(.object(["error": .string("发送频率超出限制，请稍后重试")]), isError: true)
        }

        let beforeSeq = await session.backend.latestSequence()
        let sendResult = await session.backend.sendForMCP(request)
        switch sendResult {
        case .failed(let error):
            return toolResult(.object([
                "session_id": .string(session.id),
                "sent": .bool(false),
                "error": .string(error.localizedDescription)
            ]), isError: true)
        case .pending, .sent:
            break
        }

        var responseFields: [String: MCPJSONValue] = [
            "session_id": .string(session.id),
            "sent": .bool(true),
            "bytes_written": .int(Int64(request.payload.count)),
            "latest_seq": .int(Int64(await session.backend.latestSequence()))
        ]

        if let waitPattern {
            let timeoutMs = min(30_000, max(100, arguments["timeout_ms"]?.intValue ?? 5_000))
            let waitFormat = parseOutputFormat(arguments["wait_format"]?.stringValue, fallback: session.displayContext.receiveFormat)
            let waitOutcome = await waitForOutput(
                session: session,
                pattern: waitPattern,
                isRegex: waitIsRegex,
                caseSensitive: waitCaseSensitive,
                afterSeq: beforeSeq,
                format: waitFormat,
                timeoutMs: timeoutMs
            )
            switch waitOutcome {
            case .success(let waitPayload):
                responseFields["wait_result"] = waitPayload
            case .failure(let message):
                return toolResult(.object(["error": .string(message)]), isError: true)
            }
        }

        return toolResult(.object(responseFields), isError: false)
    }

    private func toolGetLogFileInfo(arguments: [String: MCPJSONValue]) async -> MCPJSONValue {
        guard let session = await resolveSession(from: arguments) else {
            return toolResult(.object(["error": .string("没有可用的串口会话窗口")]), isError: true)
        }
        let info = await session.backend.currentLogFileInfo()
        guard let info else {
            return toolResult(.object([
                "session_id": .string(session.id),
                "has_log_file": .bool(false),
                "is_recording": .bool(false),
                "path": .null,
                "format": .null
            ]), isError: false)
        }
        return toolResult(.object([
            "session_id": .string(session.id),
            "has_log_file": .bool(true),
            "is_recording": .bool(info.isRecording),
            "path": .string(info.path),
            "format": .string(info.format.rawValue)
        ]), isError: false)
    }

    private enum WaitOutcome {
        case success(MCPJSONValue)
        case failure(String)
    }

    private func validateSearchPattern(_ pattern: String, options: ConsoleSearchOptions) -> String? {
        guard options.usesRegularExpression else { return nil }
        let validation = ConsoleSearchEngine.search(in: "probe", query: pattern, options: options, maximumMatches: 1)
        if let errorMessage = validation.errorMessage {
            return "正则表达式无效：\(errorMessage)"
        }
        return nil
    }

    private func waitForOutput(
        session: MCPRegisteredSession,
        pattern: String,
        isRegex: Bool,
        caseSensitive: Bool,
        afterSeq: UInt64,
        format: MCPLineProjector.OutputFormat,
        timeoutMs: Int
    ) async -> WaitOutcome {
        let options = ConsoleSearchOptions(isCaseSensitive: caseSensitive, usesRegularExpression: isRegex)
        if let patternError = validateSearchPattern(pattern, options: options) {
            return .failure(patternError)
        }

        let stream = await session.backend.subscribe()

        func evaluateCurrent() async -> (matchedLine: String?, lines: [String], nextSeq: UInt64) {
            let records = await session.backend.indexedRecords(afterSequence: afterSeq)
            let projected = MCPLineProjector.project(
                records: records,
                markers: [],
                format: format,
                direction: .rx,
                textEncoding: session.displayContext.textEncoding,
                hexPresentation: session.displayContext.hexPresentation
            )
            let formatted = projected.map { MCPLineProjector.formatLine($0, includeTimestamp: true, formatter: timestampFormatter) }
            let nextSeq = projected.last?.sequence ?? afterSeq
            for line in formatted {
                let res = ConsoleSearchEngine.search(in: line, query: pattern, options: options, maximumMatches: 1)
                if !res.matches.isEmpty {
                    return (line, formatted, nextSeq)
                }
            }
            return (nil, formatted, nextSeq)
        }

        let initial = await evaluateCurrent()
        if let matched = initial.matchedLine {
            return .success(.object([
                "session_id": .string(session.id),
                "matched": .bool(true),
                "timed_out": .bool(false),
                "matched_line": .string(matched),
                "next_seq": .int(Int64(initial.nextSeq)),
                "lines": .array(initial.lines.suffix(100).map(MCPJSONValue.string))
            ]))
        }

        let deadline = clock.now.advanced(by: .milliseconds(timeoutMs))
        let matched = await withTaskGroup(of: (matchedLine: String?, lines: [String], nextSeq: UInt64)?.self) { group in
            group.addTask {
                for await event in stream {
                    guard !Task.isCancelled else { return nil }
                    if case .recordsAppended = event {
                        let check = await evaluateCurrent()
                        if check.matchedLine != nil {
                            return check
                        }
                    }
                }
                return nil
            }
            group.addTask { [clock] in
                try? await clock.sleep(until: deadline)
                return nil
            }

            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }

        if let hit = matched, let matchedLine = hit.matchedLine {
            return .success(.object([
                "session_id": .string(session.id),
                "matched": .bool(true),
                "timed_out": .bool(false),
                "matched_line": .string(matchedLine),
                "next_seq": .int(Int64(hit.nextSeq)),
                "lines": .array(hit.lines.suffix(100).map(MCPJSONValue.string))
            ]))
        }

        let finalCheck = await evaluateCurrent()
        return .success(.object([
            "session_id": .string(session.id),
            "matched": .bool(finalCheck.matchedLine != nil),
            "timed_out": .bool(finalCheck.matchedLine == nil),
            "matched_line": finalCheck.matchedLine.map(MCPJSONValue.string) ?? .null,
            "next_seq": .int(Int64(finalCheck.nextSeq)),
            "lines": .array(finalCheck.lines.suffix(100).map(MCPJSONValue.string))
        ]))
    }

    private func resolveSession(from arguments: [String: MCPJSONValue]) async -> MCPRegisteredSession? {
        await catalog.resolveSession(id: arguments["session_id"]?.stringValue)
    }

    private func parseOutputFormat(_ raw: String?, fallback: DisplayFormat) -> MCPLineProjector.OutputFormat {
        guard let raw = raw?.lowercased() else {
            return fallback == .hex ? .hex : .ascii
        }
        return MCPLineProjector.OutputFormat(rawValue: raw) ?? (fallback == .hex ? .hex : .ascii)
    }

    private func parseDirection(_ raw: String?) -> MCPLineProjector.DirectionFilter {
        guard let raw = raw?.lowercased() else { return .all }
        return MCPLineProjector.DirectionFilter(rawValue: raw) ?? .all
    }

    private func checkSendRateLimit() -> Bool {
        let now = clock.now
        let cutoff = now.advanced(by: .zero - Self.rateLimitWindow)
        recentSendInstants.removeAll { $0 < cutoff }
        guard recentSendInstants.count < Self.maxSendsPerWindow else { return false }
        recentSendInstants.append(now)
        return true
    }

    private func toolResult(_ payload: MCPJSONValue, isError: Bool) -> MCPJSONValue {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let text: String
        if let data = try? encoder.encode(payload), let string = String(data: data, encoding: .utf8) {
            text = string
        } else {
            text = "{}"
        }
        return .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text)
                ])
            ]),
            "isError": .bool(isError)
        ])
    }

    private func jsonRPCResult(id: MCPJSONValue, result: MCPJSONValue) -> MCPHTTPHandlerResponse {
        let envelope: MCPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id,
            "result": result
        ])
        let data = (try? JSONEncoder().encode(envelope)) ?? Data()
        return MCPHTTPHandlerResponse(statusCode: 200, contentType: "application/json; charset=utf-8", body: data)
    }

    private func jsonRPCError(id: MCPJSONValue?, code: Int, message: String) -> MCPHTTPHandlerResponse {
        let envelope: MCPJSONValue = .object([
            "jsonrpc": .string("2.0"),
            "id": id ?? .null,
            "error": .object([
                "code": .int(Int64(code)),
                "message": .string(message)
            ])
        ])
        let data = (try? JSONEncoder().encode(envelope)) ?? Data()
        return MCPHTTPHandlerResponse(statusCode: 200, contentType: "application/json; charset=utf-8", body: data)
    }

    private static let toolDefinitions: [MCPJSONValue] = [
        .object([
            "name": .string("list_sessions"),
            "description": .string("列出当前打开的所有 Serial Monitor 串口会话窗口、端口信息、连接状态、最新序列号与日志状态。"),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([:])
            ])
        ]),
        .object([
            "name": .string("read_output"),
            "description": .string("读取或按序号游标增量拉取串口输出，支持按标记切片、方向过滤与 ASCII/HEX 格式投影。"),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "session_id": .object(["type": .string("string"), "description": .string("目标会话 ID，省略时使用当前活动窗口")]),
                    "after_seq": .object(["type": .string("integer"), "description": .string("仅返回 sequence 大于此值的新增记录（用于增量拉取）")]),
                    "tail_lines": .object(["type": .string("integer"), "description": .string("未提供 after_seq 时返回末尾行数，默认 100，最大 1000")]),
                    "since_marker": .object(["type": .string("string"), "description": .string("仅返回最近一条匹配该名称的标记之后的记录")]),
                    "direction": .object(["type": .string("string"), "enum": .array([.string("all"), .string("rx"), .string("tx")])]),
                    "format": .object(["type": .string("string"), "enum": .array([.string("ascii"), .string("hex"), .string("both")])]),
                    "include_timestamps": .object(["type": .string("boolean")]),
                    "max_chars": .object(["type": .string("integer"), "description": .string("单次最大返回字符数，默认 24000")])
                ])
            ])
        ]),
        .object([
            "name": .string("search_output"),
            "description": .string("在串口内存输出中按关键字或正则表达式搜索，返回命中行及前后上下文。"),
            "inputSchema": .object([
                "type": .string("object"),
                "required": .array([.string("query")]),
                "properties": .object([
                    "session_id": .object(["type": .string("string")]),
                    "query": .object(["type": .string("string"), "description": .string("搜索关键字或正则表达式")]),
                    "is_regex": .object(["type": .string("boolean")]),
                    "case_sensitive": .object(["type": .string("boolean")]),
                    "context_lines": .object(["type": .string("integer"), "description": .string("每条命中的前后上下文行数，默认 2，最大 10")]),
                    "max_matches": .object(["type": .string("integer"), "description": .string("最大返回命中数，默认 50，最大 200")]),
                    "direction": .object(["type": .string("string"), "enum": .array([.string("all"), .string("rx"), .string("tx")])]),
                    "format": .object(["type": .string("string"), "enum": .array([.string("ascii"), .string("hex"), .string("both")])])
                ])
            ])
        ]),
        .object([
            "name": .string("wait_for_output"),
            "description": .string("等待串口收到匹配指定模式（默认正则）的输出行或超时，适用于烧录重启后等待设备就绪。"),
            "inputSchema": .object([
                "type": .string("object"),
                "required": .array([.string("pattern")]),
                "properties": .object([
                    "session_id": .object(["type": .string("string")]),
                    "pattern": .object(["type": .string("string"), "description": .string("匹配的正则或子串")]),
                    "is_regex": .object(["type": .string("boolean"), "description": .string("默认 true")]),
                    "case_sensitive": .object(["type": .string("boolean")]),
                    "after_seq": .object(["type": .string("integer"), "description": .string("从指定序号之后开始匹配，省略则从当前最新序号开始")]),
                    "timeout_ms": .object(["type": .string("integer"), "description": .string("超时毫秒数，默认 10000，最大 60000")]),
                    "format": .object(["type": .string("string"), "enum": .array([.string("ascii"), .string("hex"), .string("both")])])
                ])
            ])
        ]),
        .object([
            "name": .string("add_marker"),
            "description": .string("在指定会话的内存记录与日志文件中插入一条时间戳标记，便于后续使用 since_marker 分段读取。"),
            "inputSchema": .object([
                "type": .string("object"),
                "required": .array([.string("label")]),
                "properties": .object([
                    "session_id": .object(["type": .string("string")]),
                    "label": .object(["type": .string("string"), "description": .string("标记文本")])
                ])
            ])
        ]),
        .object([
            "name": .string("send_data"),
            "description": .string("向已连接的串口发送 ASCII 或 HEX 数据（需在设置中开启“允许 AI 向串口发送数据”），可选同步等待匹配回包。"),
            "inputSchema": .object([
                "type": .string("object"),
                "required": .array([.string("payload")]),
                "properties": .object([
                    "session_id": .object(["type": .string("string")]),
                    "payload": .object(["type": .string("string"), "description": .string("要发送的文本或十六进制字符串")]),
                    "format": .object(["type": .string("string"), "enum": .array([.string("ascii"), .string("hex")])]),
                    "line_ending": .object(["type": .string("string"), "enum": .array([.string("none"), .string("cr"), .string("lf"), .string("crlf")])]),
                    "wait_for_pattern": .object(["type": .string("string"), "description": .string("可选：发送后等待串口返回匹配该模式的输出")]),
                    "timeout_ms": .object(["type": .string("integer"), "description": .string("等待回包超时毫秒数，默认 5000，最大 30000")]),
                    "is_regex": .object(["type": .string("boolean")]),
                    "case_sensitive": .object(["type": .string("boolean")])
                ])
            ])
        ]),
        .object([
            "name": .string("get_log_file_info"),
            "description": .string("获取当前或最近一次保存的日志文件路径与格式。"),
            "inputSchema": .object([
                "type": .string("object"),
                "properties": .object([
                    "session_id": .object(["type": .string("string")])
                ])
            ])
        ])
    ]
}

private struct JSONRPCRequest: Decodable {
    let jsonrpc: String?
    let id: MCPJSONValue?
    let method: String
    let params: MCPJSONValue?
}
