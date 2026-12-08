import Foundation
import os
import SerialCore

enum LogStatus: Sendable, Equatable {
    case inactive
    case recording
    case failed(String)
}

enum SessionEvent: Sendable, Equatable {
    case portsChanged([SerialPortDescriptor])
    case stateChanged(SessionState)
    case recordsAppended([CommunicationRecord])
    case statisticsChanged(RecordStatistics)
    case logStatusChanged(LogStatus)
    case autoSendStatusChanged(AutoSendStatus)
    case latestErrorChanged(SessionError?)
}

actor SessionEventHub {
    private struct WeakMailbox {
        weak var value: SessionEventMailbox?
    }

    private var mailboxes: [UUID: WeakMailbox] = [:]

    func subscribe(initialEvents: [SessionEvent]) -> AsyncStream<SessionEvent> {
        let token = UUID()
        let mailbox = SessionEventMailbox(initialEvents: initialEvents) { [weak self] in
            Task { await self?.remove(token) }
        }
        mailboxes[token] = WeakMailbox(value: mailbox)
        return AsyncStream(
            unfolding: {
                await mailbox.next()
            },
            onCancel: { [weak self, weak mailbox] in
                mailbox?.finish()
                Task { await self?.remove(token) }
            }
        )
    }

    func publish(_ event: SessionEvent) {
        var staleTokens: [UUID] = []
        for (token, entry) in mailboxes {
            if let mailbox = entry.value {
                mailbox.enqueue(event)
            } else {
                staleTokens.append(token)
            }
        }
        for token in staleTokens {
            mailboxes[token] = nil
        }
    }

    func activeSubscriberCount() -> Int {
        var staleTokens: [UUID] = []
        var activeCount = 0
        for (token, entry) in mailboxes {
            if entry.value != nil {
                activeCount += 1
            } else {
                staleTokens.append(token)
            }
        }
        for token in staleTokens {
            mailboxes[token] = nil
        }
        return activeCount
    }

    private func remove(_ token: UUID) {
        mailboxes[token] = nil
    }
}

/// 每个订阅者独立的拉取驱动邮箱：
/// - 控制事件（连接状态、日志状态、错误、自动发送状态）严格按 FIFO 优先于高频数据批次出队，
///   既避免“断开”被堵在队尾，也保持旧会话日志停止与新会话连接之间的因果顺序；
/// - 消费端忙碌期间到达的多个 `.recordsAppended` 自动合并成一批，统计与端口列表保留最新值；
/// - 邮箱仅由返回给调用方的 `AsyncStream` 强持有，订阅正常返回或释放时自动注销，不泄漏。
private final class SessionEventMailbox: @unchecked Sendable {
    private static let maximumPendingRecords = RecordStore.defaultMaximumRecords

    private enum ImmediateNext {
        case event(SessionEvent)
        case finished
        case waiting
    }

    private struct State {
        var initialEvents: [SessionEvent]
        var initialHead = 0
        var controlEvents: [SessionEvent] = []
        var controlHead = 0
        var pendingRecords: [CommunicationRecord] = []
        var latestPorts: [SerialPortDescriptor]?
        var latestStatistics: RecordStatistics?
        var isFinished = false
        var waiter: CheckedContinuation<SessionEvent?, Never>?

        mutating func enqueue(_ event: SessionEvent) {
            guard !isFinished else { return }
            switch event {
            case .stateChanged, .logStatusChanged, .latestErrorChanged, .autoSendStatusChanged:
                controlEvents.append(event)
            case .recordsAppended(let records):
                guard !records.isEmpty else { return }
                pendingRecords.append(contentsOf: records)
                if pendingRecords.count > SessionEventMailbox.maximumPendingRecords {
                    pendingRecords.removeFirst(pendingRecords.count - SessionEventMailbox.maximumPendingRecords)
                }
            case .portsChanged(let ports):
                latestPorts = ports
            case .statisticsChanged(let statistics):
                latestStatistics = statistics
            }
        }

        mutating func popNext() -> SessionEvent? {
            if initialHead < initialEvents.count {
                let event = initialEvents[initialHead]
                initialHead += 1
                if initialHead == initialEvents.count {
                    initialEvents.removeAll(keepingCapacity: false)
                    initialHead = 0
                }
                return event
            }
            if controlHead < controlEvents.count {
                let event = controlEvents[controlHead]
                controlHead += 1
                if controlHead == controlEvents.count {
                    controlEvents.removeAll(keepingCapacity: true)
                    controlHead = 0
                }
                return event
            }
            if !pendingRecords.isEmpty {
                let batch = pendingRecords
                pendingRecords.removeAll(keepingCapacity: true)
                return .recordsAppended(batch)
            }
            if let ports = latestPorts {
                latestPorts = nil
                return .portsChanged(ports)
            }
            if let statistics = latestStatistics {
                latestStatistics = nil
                return .statisticsChanged(statistics)
            }
            return nil
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let onDeinit: @Sendable () -> Void

    init(initialEvents: [SessionEvent], onDeinit: @escaping @Sendable () -> Void) {
        self.state = OSAllocatedUnfairLock(initialState: State(initialEvents: initialEvents))
        self.onDeinit = onDeinit
    }

    deinit {
        finish()
        onDeinit()
    }

    func enqueue(_ event: SessionEvent) {
        let delivery: (CheckedContinuation<SessionEvent?, Never>, SessionEvent)? = state.withLock { state in
            state.enqueue(event)
            guard !state.isFinished, let waiter = state.waiter, let nextEvent = state.popNext() else {
                return nil
            }
            state.waiter = nil
            return (waiter, nextEvent)
        }
        if let (waiter, nextEvent) = delivery {
            waiter.resume(returning: nextEvent)
        }
    }

    func finish() {
        let waiter: CheckedContinuation<SessionEvent?, Never>? = state.withLock { state in
            state.isFinished = true
            let pendingWaiter = state.waiter
            state.waiter = nil
            return pendingWaiter
        }
        waiter?.resume(returning: nil)
    }

    func next() async -> SessionEvent? {
        if Task.isCancelled {
            finish()
            return nil
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: ImmediateNext = state.withLock { state in
                    if let event = state.popNext() {
                        return .event(event)
                    }
                    if state.isFinished {
                        return .finished
                    }
                    state.waiter = continuation
                    return .waiting
                }
                switch immediate {
                case .event(let event):
                    continuation.resume(returning: event)
                case .finished:
                    continuation.resume(returning: nil)
                case .waiting:
                    break
                }
            }
        } onCancel: {
            self.finish()
        }
    }
}
