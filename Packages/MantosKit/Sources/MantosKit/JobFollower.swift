import Foundation

public enum FollowState: Equatable, Sendable {
    case connecting
    case streaming
    case reconnecting(attempt: Int, delay: TimeInterval)
    case polling
    case finished(JobStatus?)
    case failed(MantosError)
}

/// Следит за заданием: SSE с переподключением и `Last-Event-ID`, резервный опрос `/events?after=`,
/// дедупликация по `seq`, дочитывание пропусков. Сервер выполняет job независимо от приложения —
/// после любого перерыва follower просто продолжает с последнего сохранённого `seq`.
public final class JobFollower: @unchecked Sendable {
    private let api: WorkEventSource
    private let jobID: String
    private let policy: ReconnectPolicy
    private let pollInterval: TimeInterval
    private let streamAttemptsBeforePolling: Int
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let random: @Sendable () -> Double

    private var log: EventLog
    private var finalStatus: JobStatus?
    private let onEvents: @Sendable ([JobEvent]) -> Void
    private let onState: @Sendable (FollowState) -> Void

    public init(api: WorkEventSource, jobID: String, startAfter: Int = 0,
                policy: ReconnectPolicy = ReconnectPolicy(), pollInterval: TimeInterval = 3,
                streamAttemptsBeforePolling: Int = 2,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
                onEvents: @escaping @Sendable ([JobEvent]) -> Void,
                onState: @escaping @Sendable (FollowState) -> Void) {
        self.api = api; self.jobID = jobID; self.policy = policy; self.pollInterval = pollInterval
        self.streamAttemptsBeforePolling = streamAttemptsBeforePolling
        self.sleep = sleep; self.random = random
        self.log = EventLog(lastSeq: startAfter)
        self.onEvents = onEvents; self.onState = onState
    }

    public var lastSeq: Int { log.lastSeq }

    /// Работает, пока job не завершится, задачу не отменят или не случится неисправимая ошибка.
    public func run() async {
        var attempt = 0          // подряд неудачных подключений SSE
        var iteration = 0
        onState(.connecting)

        while !Task.isCancelled {
            iteration += 1
            do {
                // 1. Дочитываем всё пропущенное через REST (работает даже когда SSE недоступен).
                if try await catchUp() { onState(.finished(finalStatus)); return }

                // 2. Пробуем живой поток. После нескольких неудач переходим на опрос, но периодически пробуем SSE снова.
                let tryStream = attempt < streamAttemptsBeforePolling || iteration % 4 == 0
                if tryStream {
                    var endedByServer = false
                    do {
                        streamLoop: for try await item in api.jobStream(id: jobID, after: log.lastSeq) {
                            attempt = 0
                            onState(.streaming)
                            switch item {
                            case .event(let e):
                                let r = log.merge([e])
                                if !r.applied.isEmpty { onEvents(r.applied); noteStatus(r.applied) }
                                if r.gap { break streamLoop }   // пропуск: выходим из потока, дочитаем REST-ом
                                if Self.isTerminal(e) { endedByServer = true }
                            case .end:
                                endedByServer = true
                            }
                            if endedByServer { break streamLoop }
                        }
                    } catch let e as MantosError {
                        if e == .cancelled { return }
                        if Self.isFatal(e) { onState(.failed(e)); return }
                        attempt += 1
                    }
                    if endedByServer {
                        _ = try await catchUp()          // досылаем всё, что могло остаться после `end`
                        onState(.finished(finalStatus)); return
                    }
                    if Task.isCancelled { return }
                    // Поток закончился/сломался: пауза с нарастанием, затем новая итерация.
                    let delay = policy.delay(attempt: attempt, random: random())
                    onState(.reconnecting(attempt: attempt + 1, delay: delay))
                    try await sleep(delay)
                } else {
                    onState(.polling)
                    attempt += 1
                    try await sleep(attempt > 6 ? max(pollInterval, 10) : pollInterval)
                }
            } catch let e as MantosError {
                if e == .cancelled { return }
                if Self.isFatal(e) { onState(.failed(e)); return }
                attempt += 1
                let delay = policy.delay(attempt: attempt - 1, random: random())
                onState(.reconnecting(attempt: attempt, delay: delay))
                do { try await sleep(delay) } catch { return }
            } catch is CancellationError {
                return
            } catch {
                onState(.failed(.invalidResponse("\(error)")))
                return
            }
        }
    }

    /// true — job завершён и все события получены.
    private func catchUp() async throws -> Bool {
        while true {
            let page = try await api.jobEvents(id: jobID, after: log.lastSeq, limit: 500)
            let r = log.merge(page.data)
            if !r.applied.isEmpty { onEvents(r.applied); noteStatus(r.applied) }
            if page.hasMore == true && !r.applied.isEmpty { continue }
            if let st = page.jobStatus, st.isTerminal, log.lastSeq >= page.lastSeq { finalStatus = st; return true }
            return false
        }
    }

    private func noteStatus(_ events: [JobEvent]) {
        for e in events {
            if (e.kind == .done || e.kind == .status), let s = e.data["status"]?.stringValue,
               let st = JobStatus(rawValue: s) { finalStatus = st }
        }
    }

    private static func isTerminal(_ e: JobEvent) -> Bool {
        if e.kind == .done { return true }
        if e.kind == .status, let s = e.data["status"]?.stringValue, let st = JobStatus(rawValue: s), st.isTerminal { return true }
        return false
    }

    private static func isFatal(_ e: MantosError) -> Bool {
        switch e {
        case .unauthorized, .forbidden, .notFound, .eventsExpired, .notConfigured, .invalidBaseURL: return true
        default: return false
        }
    }
}
