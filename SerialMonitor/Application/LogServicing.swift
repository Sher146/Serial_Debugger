import Foundation

struct LogConfiguration: Sendable, Equatable {
    let directory: URL
    let fileNamePrefix: String
    let portName: String?
    let fileFormat: LogFileFormat
    let rotationMaximumBytes: Int?
    let receiveDisplayFormat: DisplayFormat
    let textEncoding: TextEncodingPreference
    let hexPresentation: HexPresentation

    init(
        directory: URL,
        fileNamePrefix: String = "serial-monitor",
        portName: String? = nil,
        fileFormat: LogFileFormat = .ndjson,
        rotationMaximumBytes: Int? = nil,
        receiveDisplayFormat: DisplayFormat = .ascii,
        textEncoding: TextEncodingPreference = .utf8,
        hexPresentation: HexPresentation = HexPresentation()
    ) {
        self.directory = directory
        self.fileNamePrefix = SafeFileName.sanitize(fileNamePrefix)
        let trimmedPort = portName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.portName = trimmedPort.isEmpty ? nil : SafeFileName.sanitize(trimmedPort, fallback: "")
        self.fileFormat = fileFormat
        self.rotationMaximumBytes = rotationMaximumBytes
        self.receiveDisplayFormat = receiveDisplayFormat
        self.textEncoding = textEncoding
        self.hexPresentation = hexPresentation
    }
}

protocol LogServicing: Sendable {
    func start(configuration: LogConfiguration) async
    func append(_ record: CommunicationRecord) async
    func appendMarker(_ marker: RecordMarker) async
    func stop() async
    func flushAndClose() async
    func currentStatus() async -> LogStatus
    func currentFileInfo() async -> LogFileInfo?
}

extension LogServicing {
    func appendMarker(_ marker: RecordMarker) async {}
    func currentFileInfo() async -> LogFileInfo? { nil }
}

actor NullLogService: LogServicing {
    func start(configuration: LogConfiguration) async {}
    func append(_ record: CommunicationRecord) async {}
    func stop() async {}
    func flushAndClose() async {}
    func currentStatus() async -> LogStatus { .inactive }
}

/// Append-only file logger supporting NDJSON and plain-text formats. A log
/// failure is isolated to the logger and surfaced through `currentStatus`; it
/// never fails the session.
actor FileLogService: LogServicing {
    private var handle: FileHandle?
    private var status: LogStatus = .inactive
    private var configuration: LogConfiguration?
    private var fileStem = ""
    private var rotationIndex = 0
    private var currentFileBytes = 0
    private var pendingTextBytes: [UInt8] = []
    private var pendingTextTimestamp = Date.distantPast
    private var lastFileURL: URL?
    private var lastFileFormat: LogFileFormat?
    private let textTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()

    func start(configuration: LogConfiguration) async {
        await flushAndClose()
        self.configuration = configuration
        rotationIndex = 0
        pendingTextBytes.removeAll(keepingCapacity: true)
        pendingTextTimestamp = .distantPast
        do {
            try FileManager.default.createDirectory(at: configuration.directory, withIntermediateDirectories: true)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
            if let portName = configuration.portName, !portName.isEmpty {
                fileStem = "\(configuration.fileNamePrefix)-\(portName)-\(stamp)"
            } else {
                fileStem = "\(configuration.fileNamePrefix)-\(stamp)"
            }
            try openNextFile()
            status = .recording
        } catch {
            handle = nil
            self.configuration = nil
            status = .failed(error.localizedDescription)
        }
    }

    func append(_ record: CommunicationRecord) async {
        guard handle != nil, let configuration else { return }
        do {
            switch configuration.fileFormat {
            case .ndjson:
                let entry = NDJSONLogEntry(record: record)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(entry) + Data([0x0A])
                try writeData(data)
            case .txt:
                try appendText(record, configuration: configuration)
            }
        } catch {
            if let activeHandle = self.handle {
                try? activeHandle.close()
            }
            self.handle = nil
            pendingTextBytes.removeAll(keepingCapacity: true)
            pendingTextTimestamp = .distantPast
            status = .failed(error.localizedDescription)
        }
    }

    func appendMarker(_ marker: RecordMarker) async {
        guard handle != nil, let configuration else { return }
        do {
            switch configuration.fileFormat {
            case .ndjson:
                let entry = NDJSONMarkerEntry(timestamp: marker.timestamp, sequence: marker.sequence, label: marker.label)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(entry) + Data([0x0A])
                try writeData(data)
            case .txt:
                try flushPendingTextLine(configuration: configuration)
                let line = "\(textTimestampFormatter.string(from: marker.timestamp)) [MARKER] \(marker.label)\n"
                try writeData(Data(line.utf8))
            }
        } catch {
            if let activeHandle = self.handle {
                try? activeHandle.close()
            }
            self.handle = nil
            pendingTextBytes.removeAll(keepingCapacity: true)
            pendingTextTimestamp = .distantPast
            status = .failed(error.localizedDescription)
        }
    }

    func stop() async {
        await flushAndClose()
        if case .recording = status { status = .inactive }
    }

    func flushAndClose() async {
        if handle != nil, let configuration, configuration.fileFormat == .txt {
            try? flushPendingTextLine(configuration: configuration)
        }
        pendingTextBytes.removeAll(keepingCapacity: true)
        pendingTextTimestamp = .distantPast
        guard let handle else { return }
        try? handle.synchronize()
        try? handle.close()
        self.handle = nil
        currentFileBytes = 0
    }

    func currentStatus() async -> LogStatus { status }

    func currentFileInfo() async -> LogFileInfo? {
        guard let lastFileURL, let lastFileFormat else { return nil }
        let isRecording: Bool
        if case .recording = status { isRecording = true } else { isRecording = false }
        return LogFileInfo(path: lastFileURL.path, format: lastFileFormat, isRecording: isRecording)
    }

    private func writeData(_ data: Data) throws {
        if let limit = configuration?.rotationMaximumBytes,
           currentFileBytes > 0,
           currentFileBytes + data.count > limit {
            if let activeHandle = self.handle {
                try activeHandle.close()
            }
            self.handle = nil
            rotationIndex += 1
            try openNextFile()
        }
        if let activeHandle = self.handle {
            try activeHandle.write(contentsOf: data)
        }
        currentFileBytes += data.count
    }

    private func appendText(_ record: CommunicationRecord, configuration: LogConfiguration) throws {
        if record.direction == .received, configuration.receiveDisplayFormat == .ascii {
            if pendingTextBytes.isEmpty {
                pendingTextTimestamp = record.timestamp
            }
            pendingTextBytes.append(contentsOf: record.rawBytes)
            while let newlineIndex = pendingTextBytes.firstIndex(of: 0x0A) {
                let lineBytes = Data(pendingTextBytes[0..<newlineIndex])
                pendingTextBytes.removeSubrange(0...newlineIndex)
                let text = trimLineEndings(TextPayloadCodec.decodeForDisplay(lineBytes, encoding: configuration.textEncoding))
                try writeTextLine(timestamp: pendingTextTimestamp, direction: .received, text: text)
                if !pendingTextBytes.isEmpty {
                    pendingTextTimestamp = record.timestamp
                }
            }
            return
        }

        try flushPendingTextLine(configuration: configuration)

        if record.direction == .received {
            let text = HexCodec.encode(record.rawBytes, presentation: configuration.hexPresentation)
            if !text.isEmpty {
                try writeTextLine(timestamp: record.timestamp, direction: .received, text: text)
            }
            return
        }

        var text: String
        switch record.displayFormat {
        case .ascii:
            text = trimLineEndings(TextPayloadCodec.decodeForDisplay(record.rawBytes, encoding: configuration.textEncoding))
        case .hex:
            text = HexCodec.encode(record.rawBytes, presentation: configuration.hexPresentation)
        }
        if case .failed(let error)? = record.sendResult {
            text += " [发送失败: \(error.localizedDescription)]"
        }
        let tag = record.source == .mcp ? "TX][AI" : "TX"
        try writeTextLine(timestamp: record.timestamp, tag: tag, text: text)
    }

    private func flushPendingTextLine(configuration: LogConfiguration) throws {
        guard !pendingTextBytes.isEmpty else { return }
        let bytes = Data(pendingTextBytes)
        pendingTextBytes.removeAll(keepingCapacity: true)
        let timestamp = pendingTextTimestamp == .distantPast ? Date() : pendingTextTimestamp
        pendingTextTimestamp = .distantPast
        let text = trimLineEndings(TextPayloadCodec.decodeForDisplay(bytes, encoding: configuration.textEncoding))
        try writeTextLine(timestamp: timestamp, direction: .received, text: text)
    }

    private func writeTextLine(timestamp: Date, direction: RecordDirection, text: String) throws {
        try writeTextLine(timestamp: timestamp, tag: direction.rawValue, text: text)
    }

    private func writeTextLine(timestamp: Date, tag: String, text: String) throws {
        let line = "\(textTimestampFormatter.string(from: timestamp)) [\(tag)] \(text)\n"
        try writeData(Data(line.utf8))
    }

    private func trimLineEndings(_ text: String) -> String {
        var scalars = text.unicodeScalars
        while let last = scalars.last, last == "\r" || last == "\n" {
            scalars.removeLast()
        }
        return String(scalars)
    }

    private func openNextFile() throws {
        guard let configuration else { return }
        let suffix = rotationIndex == 0 ? "" : String(format: "-%03d", rotationIndex)
        let url = configuration.directory.appendingPathComponent("\(fileStem)\(suffix).\(configuration.fileFormat.fileExtension)")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        lastFileURL = url
        lastFileFormat = configuration.fileFormat
        currentFileBytes = 0
    }
}

private struct NDJSONMarkerEntry: Encodable {
    let timestamp: Date
    let direction = "MARKER"
    let sequence: UInt64
    let label: String
}

private struct NDJSONLogEntry: Encodable {
    let timestamp: Date
    let direction: String
    let rawHex: String
    let displayFormat: String
    let source: String?
    let preset: PresetLogEntry?
    let sendResult: SendResultLogEntry?

    init(record: CommunicationRecord) {
        timestamp = record.timestamp
        direction = record.direction.rawValue
        rawHex = HexCodec.encode(record.rawBytes)
        displayFormat = record.displayFormat.rawValue
        source = record.source?.rawValue
        preset = record.presetSnapshot.map(PresetLogEntry.init)
        sendResult = record.sendResult.map(SendResultLogEntry.init)
    }
}

private struct PresetLogEntry: Encodable {
    let id: UUID
    let name: String
    let content: String
    let format: String
    let lineEnding: String

    init(_ preset: PresetSnapshot) {
        id = preset.id
        name = preset.name
        content = preset.content
        format = preset.format.rawValue
        lineEnding = preset.lineEnding.rawValue
    }
}

private struct SendResultLogEntry: Encodable {
    let state: String
    let error: String?

    init(_ result: SendResult) {
        switch result {
        case .pending: state = "pending"; error = nil
        case .sent: state = "sent"; error = nil
        case .failed(let sessionError): state = "failed"; error = sessionError.localizedDescription
        }
    }
}
