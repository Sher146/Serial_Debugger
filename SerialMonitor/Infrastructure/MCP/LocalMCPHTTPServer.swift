import Foundation
import Network

struct MCPHTTPRequest: Sendable, Equatable {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

enum MCPHTTPParseResult: Sendable, Equatable {
    case incomplete
    case complete(MCPHTTPRequest)
    case invalid(statusCode: Int, message: String)
}

enum MCPHTTPCodec {
    static let maxHeaderBytes = 16 * 1_024
    static let maxBodyBytes = 1_024 * 1_024

    static func parseRequest(from buffer: Data) -> MCPHTTPParseResult {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerEndRange = buffer.range(of: delimiter) else {
            if buffer.count > maxHeaderBytes {
                return .invalid(statusCode: 431, message: "Request headers too large")
            }
            return .incomplete
        }

        let headerData = buffer[..<headerEndRange.lowerBound]
        if headerData.count > maxHeaderBytes {
            return .invalid(statusCode: 431, message: "Request headers too large")
        }
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .invalid(statusCode: 400, message: "Invalid UTF-8 headers")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .invalid(statusCode: 400, message: "Missing request line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return .invalid(statusCode: 400, message: "Malformed request line")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid(statusCode: 400, message: "Malformed header line")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let contentLength: Int
        if let lengthValue = headers["content-length"] {
            guard let parsed = Int(lengthValue), parsed >= 0 else {
                return .invalid(statusCode: 400, message: "Invalid Content-Length")
            }
            if parsed > maxBodyBytes {
                return .invalid(statusCode: 413, message: "Payload too large")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        let bodyStart = headerEndRange.upperBound
        let availableBody = buffer.count - bodyStart
        guard availableBody >= contentLength else {
            return .incomplete
        }

        let body = Data(buffer[bodyStart..<(bodyStart + contentLength)])
        return .complete(MCPHTTPRequest(method: method, path: path, headers: headers, body: body))
    }

    static func isAllowedHost(_ host: String?) -> Bool {
        guard let host = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !host.isEmpty else {
            return true
        }
        if host == "127.0.0.1" || host == "localhost" || host == "[::1]" {
            return true
        }
        if host.hasPrefix("127.0.0.1:") || host.hasPrefix("localhost:") || host.hasPrefix("[::1]:") {
            return true
        }
        return false
    }

    static func isAllowedOrigin(_ origin: String?) -> Bool {
        guard let origin = origin?.trimmingCharacters(in: .whitespacesAndNewlines), !origin.isEmpty else {
            return true
        }
        guard let url = URL(string: origin), let host = url.host?.lowercased() else {
            return false
        }
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    static func isAuthorized(authorizationHeader: String?, expectedToken: String) -> Bool {
        guard !expectedToken.isEmpty, let header = authorizationHeader else { return false }
        let prefix = "Bearer "
        guard header.hasPrefix(prefix) else { return false }
        let provided = String(header.dropFirst(prefix.count))
        return constantTimeEquals(provided, expectedToken)
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for index in a.indices {
            diff |= a[index] ^ b[index]
        }
        return diff == 0
    }

    static func encodeResponse(
        statusCode: Int,
        contentType: String = "application/json; charset=utf-8",
        extraHeaders: [String: String] = [:],
        body: Data
    ) -> Data {
        let reason = statusReason(for: statusCode)
        var lines = [
            "HTTP/1.1 \(statusCode) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Connection: close"
        ]
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            lines.append("\(key): \(value)")
        }
        lines.append("")
        lines.append("")
        var data = Data(lines.joined(separator: "\r\n").utf8)
        data.append(body)
        return data
    }

    private static func statusReason(for code: Int) -> String {
        switch code {
        case 200: "OK"
        case 202: "Accepted"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 413: "Payload Too Large"
        case 431: "Request Header Fields Too Large"
        case 503: "Service Unavailable"
        default: "Internal Server Error"
        }
    }
}

actor LocalMCPHTTPServer {
    static let defaultMaxActiveConnections = 32
    static let defaultReadTimeoutSeconds: TimeInterval = 10

    private let router: MCPProtocolRouter
    private let maxActiveConnections: Int
    private let readTimeoutSeconds: TimeInterval
    private let queue = DispatchQueue(label: "com.serialmonitor.mcp.http", qos: .userInitiated)
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: ConnectionHandler] = [:]
    private var authToken = ""
    private var activePort: Int?
    private var statusHandler: (@Sendable (MCPServerStatus) -> Void)?

    init(
        router: MCPProtocolRouter,
        maxActiveConnections: Int = LocalMCPHTTPServer.defaultMaxActiveConnections,
        readTimeoutSeconds: TimeInterval = LocalMCPHTTPServer.defaultReadTimeoutSeconds
    ) {
        self.router = router
        self.maxActiveConnections = max(1, maxActiveConnections)
        self.readTimeoutSeconds = max(0.05, readTimeoutSeconds)
    }

    func setStatusHandler(_ handler: (@Sendable (MCPServerStatus) -> Void)?) {
        statusHandler = handler
    }

    func updateAuthToken(_ token: String) {
        authToken = token
    }

    func boundPort() -> Int? {
        activePort
    }

    func activeConnectionCount() -> Int {
        activeConnections.count
    }

    func start(port: Int, authToken: String) async {
        stop()
        self.authToken = authToken
        guard (0...65_535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            publishStatus(.failed("无效端口：\(port)"))
            return
        }

        publishStatus(.starting(port: port))
        do {
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)

            let listener = try NWListener(using: parameters)
            listener.stateUpdateHandler = { [weak self] state in
                Task { [weak self] in
                    await self?.handleListenerState(state, requestedPort: port)
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { [weak self] in
                    await self?.accept(connection)
                }
            }
            self.listener = listener
            listener.start(queue: queue)
        } catch {
            publishStatus(.failed("无法启动本地 MCP 服务：\(error.localizedDescription)"))
        }
    }

    func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        let connections = Array(activeConnections.values)
        activeConnections.removeAll()
        for handler in connections {
            handler.cancel()
        }
        activePort = nil
        publishStatus(.stopped)
    }

    private func handleListenerState(_ state: NWListener.State, requestedPort: Int) {
        switch state {
        case .ready:
            let actualPort = listener?.port.map { Int($0.rawValue) } ?? requestedPort
            activePort = actualPort
            publishStatus(.running(port: actualPort))
        case .failed(let error):
            activePort = nil
            publishStatus(.failed("本地 MCP 服务异常：\(error.localizedDescription)"))
        case .waiting(let error):
            publishStatus(.failed("端口 \(requestedPort) 暂不可用：\(error.localizedDescription)"))
        case .cancelled:
            activePort = nil
            publishStatus(.stopped)
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard listener != nil, activeConnections.count < maxActiveConnections else {
            connection.cancel()
            return
        }
        let handler = ConnectionHandler(
            connection: connection,
            queue: queue,
            readTimeoutSeconds: readTimeoutSeconds,
            responder: { [weak self] request in
                guard let self else {
                    return MCPHTTPCodec.encodeResponse(statusCode: 500, body: Data("{\"error\":\"Server stopped\"}".utf8))
                }
                return await self.handle(request)
            },
            onClose: { [weak self] id in
                Task { [weak self] in
                    await self?.removeConnection(id)
                }
            }
        )
        activeConnections[handler.id] = handler
        handler.start()
    }

    private func removeConnection(_ id: ObjectIdentifier) {
        activeConnections.removeValue(forKey: id)
    }

    func handle(_ request: MCPHTTPRequest) async -> Data {
        guard MCPHTTPCodec.isAllowedHost(request.headers["host"]) else {
            return MCPHTTPCodec.encodeResponse(
                statusCode: 403,
                body: Data("{\"error\":\"Forbidden Host header\"}".utf8)
            )
        }
        guard MCPHTTPCodec.isAllowedOrigin(request.headers["origin"]) else {
            return MCPHTTPCodec.encodeResponse(
                statusCode: 403,
                body: Data("{\"error\":\"Forbidden Origin header\"}".utf8)
            )
        }

        if request.path == "/health" && request.method == "GET" {
            return MCPHTTPCodec.encodeResponse(
                statusCode: 200,
                body: Data("{\"status\":\"ok\",\"service\":\"serial-monitor-mcp\"}".utf8)
            )
        }

        guard request.path == "/mcp" else {
            return MCPHTTPCodec.encodeResponse(
                statusCode: 404,
                body: Data("{\"error\":\"Not found\"}".utf8)
            )
        }

        guard MCPHTTPCodec.isAuthorized(authorizationHeader: request.headers["authorization"], expectedToken: authToken) else {
            return MCPHTTPCodec.encodeResponse(
                statusCode: 401,
                extraHeaders: ["WWW-Authenticate": "Bearer realm=\"serial-monitor-mcp\""],
                body: Data("{\"error\":\"Unauthorized\"}".utf8)
            )
        }

        switch request.method {
        case "POST":
            let response = await router.handleHTTPJSONRPC(request.body)
            return MCPHTTPCodec.encodeResponse(
                statusCode: response.statusCode,
                contentType: response.contentType,
                body: response.body
            )
        case "DELETE":
            return MCPHTTPCodec.encodeResponse(statusCode: 200, body: Data())
        case "GET":
            return MCPHTTPCodec.encodeResponse(
                statusCode: 405,
                extraHeaders: ["Allow": "POST, DELETE"],
                body: Data("{\"error\":\"Method not allowed; use POST /mcp\"}".utf8)
            )
        default:
            return MCPHTTPCodec.encodeResponse(
                statusCode: 405,
                extraHeaders: ["Allow": "POST, DELETE"],
                body: Data("{\"error\":\"Method not allowed\"}".utf8)
            )
        }
    }

    private func publishStatus(_ status: MCPServerStatus) {
        statusHandler?(status)
    }
}

/// Manages a single HTTP/1.1 connection exclusively on `queue`.
private final class ConnectionHandler: @unchecked Sendable {
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let readTimeoutSeconds: TimeInterval
    private let responder: @Sendable (MCPHTTPRequest) async -> Data
    private let onClose: @Sendable (ObjectIdentifier) -> Void
    private var buffer = Data()
    private var requestDispatched = false
    private var closed = false
    private var readTimeoutWorkItem: DispatchWorkItem?
    private var closeFallbackWorkItem: DispatchWorkItem?
    private var responseTask: Task<Void, Never>?

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        readTimeoutSeconds: TimeInterval,
        responder: @escaping @Sendable (MCPHTTPRequest) async -> Data,
        onClose: @escaping @Sendable (ObjectIdentifier) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.readTimeoutSeconds = readTimeoutSeconds
        self.responder = responder
        self.onClose = onClose
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .failed, .cancelled:
                    self.closeConnection()
                default:
                    break
                }
            }
            self.connection.start(queue: self.queue)
            self.scheduleReadTimeout()
            self.receiveNext()
        }
    }

    func cancel() {
        queue.async { [weak self] in
            self?.closeConnection()
        }
    }

    private func scheduleReadTimeout() {
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard let self, !self.closed, !self.requestDispatched else { return }
            self.requestDispatched = true
            let payload = Data("{\"error\":\"Request timeout\"}".utf8)
            self.sendAndClose(MCPHTTPCodec.encodeResponse(statusCode: 408, body: payload))
        }
        readTimeoutWorkItem = timeoutWork
        queue.asyncAfter(deadline: .now() + readTimeoutSeconds, execute: timeoutWork)
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed, !self.requestDispatched else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                switch MCPHTTPCodec.parseRequest(from: self.buffer) {
                case .complete(let request):
                    self.requestDispatched = true
                    self.readTimeoutWorkItem?.cancel()
                    self.readTimeoutWorkItem = nil
                    self.responseTask = Task { [weak self] in
                        guard let self else { return }
                        let response = await self.responder(request)
                        guard !Task.isCancelled else { return }
                        self.queue.async { [weak self] in
                            self?.sendAndClose(response)
                        }
                    }
                    return
                case .invalid(let code, let message):
                    self.requestDispatched = true
                    self.readTimeoutWorkItem?.cancel()
                    self.readTimeoutWorkItem = nil
                    let payload = Data("{\"error\":\"\(message)\"}".utf8)
                    self.sendAndClose(MCPHTTPCodec.encodeResponse(statusCode: code, body: payload))
                    return
                case .incomplete:
                    break
                }
            }
            if isComplete || error != nil {
                self.closeConnection()
                return
            }
            self.receiveNext()
        }
    }

    private func sendAndClose(_ data: Data) {
        guard !closed else { return }
        let fallback = DispatchWorkItem { [weak self] in
            self?.closeConnection()
        }
        closeFallbackWorkItem?.cancel()
        closeFallbackWorkItem = fallback
        queue.asyncAfter(deadline: .now() + 1.0, execute: fallback)

        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.closeConnection()
        })
    }

    private func closeConnection() {
        guard !closed else { return }
        closed = true
        requestDispatched = true
        readTimeoutWorkItem?.cancel()
        readTimeoutWorkItem = nil
        closeFallbackWorkItem?.cancel()
        closeFallbackWorkItem = nil
        responseTask?.cancel()
        responseTask = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose(id)
    }
}
