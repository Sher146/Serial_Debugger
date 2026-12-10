import Foundation
import SerialCore
@testable import SerialMonitor

actor MockSerialPort: SerialPorting {
    private var ports = [SerialPortDescriptor(path: "/dev/cu.mock")]
    private var writesStorage: [Data] = []
    private var openDelay: Duration?
    private var writeDelay: Duration?
    private var writeError: Error?
    private var openError: Error?
    private var openConfigurationsStorage: [SerialConfiguration] = []
    private var isOpen = false
    private var incomingPair = AsyncThrowingStream<Data, Error>.makeStream()
    private var eventPair = AsyncStream<SerialConnectionEvent>.makeStream()

    func availablePorts() async -> [SerialPortDescriptor] { ports }

    func open(configuration: SerialConfiguration) async throws {
        openConfigurationsStorage.append(configuration)
        if let openDelay { try await Task.sleep(for: openDelay) }
        if let openError { throw openError }
        incomingPair = AsyncThrowingStream<Data, Error>.makeStream()
        eventPair = AsyncStream<SerialConnectionEvent>.makeStream()
        isOpen = true
    }

    func close() async {
        isOpen = false
        incomingPair.continuation.finish()
        eventPair.continuation.finish()
    }

    func write(_ data: Data, deadline: ContinuousClock.Instant) async throws {
        guard isOpen else {
            throw SerialError(category: .writeFailed, operation: "write", message: "not open")
        }
        if let writeDelay { try await Task.sleep(for: writeDelay) }
        if let writeError { throw writeError }
        writesStorage.append(data)
    }

    func incomingBytes() async -> AsyncThrowingStream<Data, Error> { incomingPair.stream }
    func connectionEvents() async -> AsyncStream<SerialConnectionEvent> { eventPair.stream }

    func configure(openDelay: Duration? = nil, writeDelay: Duration? = nil, writeError: Error? = nil, openError: Error? = nil) {
        self.openDelay = openDelay
        self.writeDelay = writeDelay
        self.writeError = writeError
        self.openError = openError
    }

    func emitIncoming(_ data: Data) { incomingPair.continuation.yield(data) }
    func emitEvent(_ event: SerialConnectionEvent) { eventPair.continuation.yield(event) }
    func setPorts(_ newPorts: [SerialPortDescriptor]) { ports = newPorts }
    func writes() -> [Data] { writesStorage }
    func openConfigurations() -> [SerialConfiguration] { openConfigurationsStorage }
}

/// In-memory `KeyValueStore` for tests. Unlike `UserDefaults(suiteName:)` it
/// never writes to `~/Library/Preferences`, so repeated runs cannot accumulate
/// `serial-monitor-*.plist` files.
final class InMemoryKeyValueStore: KeyValueStore {
    private var storage: [String: Any] = [:]

    func data(forKey key: String) -> Data? {
        storage[key] as? Data
    }

    func set(_ value: Any?, forKey key: String) {
        if let value {
            storage[key] = value
        } else {
            storage.removeValue(forKey: key)
        }
    }

    func removeObject(forKey key: String) {
        storage.removeValue(forKey: key)
    }
}
