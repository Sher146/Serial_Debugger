import Darwin
import Foundation
import os
import XCTest
@testable import SerialMonitor
@testable import SerialCore

/// Xcode test target 启用后，将本文件与 Infrastructure target 链接以验证：
/// 打开/配置、双向读写、占用、拔出事件顺序、重复 close、连接中取消与写 deadline。
final class POSIXSerialPortAdapterPTYTests: XCTestCase {
    func testBaudRatePlanUsesTermiosForStandardRatesAndIOSSIOSPEEDForCustomRates() {
        XCTAssertEqual(POSIXBaudRatePlan.make(for: 50), .standard)
        XCTAssertEqual(POSIXBaudRatePlan.make(for: 230_400), .standard)
        XCTAssertEqual(POSIXBaudRatePlan.make(for: 921_600), .custom(921_600))
        XCTAssertEqual(POSIXBaudRatePlan.make(for: 250_000), .custom(250_000))
        XCTAssertNil(POSIXBaudRatePlan.make(for: 0))
    }

    func testCustomBaudRateUsesInjectedIOSSIOSPEEDSetter() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter(setCustomBaudRate: { _, baudRate in
            baudRate == 921_600 ? 0 : -1
        })
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath, baudRate: 921_600))
        await adapter.close()
    }

    func testCustomBaudRateDriverRejectionIsConfigurationError() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter(setCustomBaudRate: { _, _ in -1 })
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        do {
            try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath, baudRate: 921_600))
            XCTFail("Expected custom baud rate to be rejected")
        } catch let error as SerialError {
            XCTAssertEqual(error.category, .configurationUnsupported)
            XCTAssertTrue(error.message.contains("921,600 bps"))
        }
    }

    func testPTYFixtureProvidesSlavePath() throws {
        let terminal = try PseudoTerminal()
        defer { terminal.closeMaster(); terminal.closeSlave() }
        XCTAssertTrue(terminal.slavePath.hasPrefix("/dev/"))
    }

    func testWriteReachesPTYMaster() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter()
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath))
        let payload = Data([0x53, 0x4D, 0x0A])
        try await adapter.write(payload, deadline: ContinuousClock().now.advanced(by: .seconds(1)))

        var received = [UInt8](repeating: 0, count: payload.count)
        let count = Darwin.read(terminal.master, &received, received.count)
        await adapter.close()

        XCTAssertEqual(count, payload.count)
        XCTAssertEqual(Data(received), payload)
    }

    func testReadFromPTYReachesIncomingStream() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter()
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath))
        var iterator = (await adapter.incomingBytes()).makeAsyncIterator()
        try await Task.sleep(for: .milliseconds(25))
        let payload = Data([0x52, 0x58, 0x0A])
        let written = payload.withUnsafeBytes { Darwin.write(terminal.master, $0.baseAddress, payload.count) }
        XCTAssertEqual(written, payload.count)

        let received = try await iterator.next()
        await adapter.close()
        XCTAssertEqual(received, payload)
    }

    func testOpenDiscardsBytesQueuedBeforeThePortWasOpened() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter()
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        // 模拟端口关闭期间驱动已缓存的接收字节（现实中按过期线路参数采样，多为乱码）。
        let stale = Data([0xC8, 0xFD, 0x0A])
        let staleWritten = stale.withUnsafeBytes { Darwin.write(terminal.master, $0.baseAddress, stale.count) }
        XCTAssertEqual(staleWritten, stale.count)

        try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath))
        var iterator = (await adapter.incomingBytes()).makeAsyncIterator()
        try await Task.sleep(for: .milliseconds(25))
        let fresh = Data([0x52, 0x58, 0x0A])
        let freshWritten = fresh.withUnsafeBytes { Darwin.write(terminal.master, $0.baseAddress, fresh.count) }
        XCTAssertEqual(freshWritten, fresh.count)

        let received = try await iterator.next()
        await adapter.close()
        XCTAssertEqual(received, fresh)
    }

    func testCloseIsIdempotentAndSubsequentWriteFails() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter()
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath))
        await adapter.close()
        await adapter.close()
        do {
            try await adapter.write(Data([0x00]), deadline: ContinuousClock().now.advanced(by: .seconds(1)))
            XCTFail("Expected write to fail after close")
        } catch let error as SerialError {
            XCTAssertEqual(error.category, .writeFailed)
        }
    }

    func testCloseCompletesPromptlyDuringContinuousPTYFlood() async throws {
        let terminal = try PseudoTerminal()
        let adapter = POSIXSerialPortAdapter()
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        // 将 master 设为非阻塞，避免停止灌流前 write 卡住测试线程。
        let masterFlags = fcntl(terminal.master, F_GETFL)
        _ = fcntl(terminal.master, F_SETFL, masterFlags | O_NONBLOCK)

        try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath, baudRate: 115_200))
        var iterator = (await adapter.incomingBytes()).makeAsyncIterator()

        let stopFlood = OSAllocatedUnfairLock(initialState: false)
        let masterFD = terminal.master
        let floodTask = Task.detached(priority: .userInitiated) {
            let payload = [UInt8](repeating: 0x41, count: 4_096)
            while !stopFlood.withLock({ $0 }) {
                let written = payload.withUnsafeBytes { Darwin.write(masterFD, $0.baseAddress, payload.count) }
                if written <= 0 {
                    usleep(100)
                }
            }
        }

        defer {
            stopFlood.withLock { $0 = true }
        }

        let firstChunk = try await iterator.next()
        XCTAssertNotNil(firstChunk)

        let clock = ContinuousClock()
        let startedAt = clock.now
        await adapter.close()
        let elapsed = startedAt.duration(to: clock.now)

        stopFlood.withLock { $0 = true }
        await floodTask.value

        XCTAssertLessThan(elapsed, .milliseconds(500), "Expected close() during continuous PTY flood to complete promptly, took \(elapsed)")
    }

    func testReadErrorBlocksWritesAndDefersDescriptorCloseUntilAdapterClose() async throws {
        try await assertReadFailure(code: EIO, category: .deviceRemoved)
    }

    func testMissingDeviceReadErrorsPublishRemovalInsteadOfDriverError() async throws {
        for code in [ENXIO, ENOENT] {
            try await assertReadFailure(code: code, category: .portNotFound)
        }
    }

    private func assertReadFailure(code: Int32, category: SerialError.Category) async throws {
        let terminal = try PseudoTerminal()
        defer {
            terminal.closeMaster()
            terminal.closeSlave()
        }

        let adapter = POSIXSerialPortAdapter(readOperation: { _, _, _ in
            errno = code
            return -1
        })

        try await adapter.open(configuration: SerialConfiguration(path: terminal.slavePath, baudRate: 115_200))
        let openedFD = await adapter.activeFileDescriptorForTesting()
        XCTAssertGreaterThanOrEqual(openedFD, 0)

        let incoming = await adapter.incomingBytes()
        let events = await adapter.connectionEvents()

        // 触发内核可读事件，让注入的驱动读错误发生。
        let trigger = Data([0x55])
        _ = trigger.withUnsafeBytes { Darwin.write(terminal.master, $0.baseAddress, trigger.count) }

        var incomingIterator = incoming.makeAsyncIterator()
        do {
            _ = try await incomingIterator.next()
            XCTFail("Expected incoming stream to throw read error")
        } catch let error as SerialError {
            XCTAssertEqual(error.category, category)
        }

        var eventIterator = events.makeAsyncIterator()
        let event = await eventIterator.next()
        XCTAssertEqual(event, .deviceRemoved)

        // 读失败后、close() 之前：描述符尚未被读线程擅自关闭（避免被系统复用），且写入立即失败。
        XCTAssertNotEqual(fcntl(openedFD, F_GETFD), -1, "Descriptor must remain owned until close() runs")
        do {
            try await adapter.write(Data([0x41]), deadline: ContinuousClock().now.advanced(by: .seconds(1)))
            XCTFail("Expected write() to fail immediately after read failure")
        } catch let error as SerialError {
            XCTAssertEqual(error.category, .writeFailed)
        }

        // 统一走 close() 关闭描述符，之后 fd 变为无效。
        await adapter.close()
        XCTAssertEqual(fcntl(openedFD, F_GETFD), -1)
        XCTAssertEqual(errno, EBADF)
    }
}
