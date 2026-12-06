import Foundation

/// Накопитель событий job: убирает дубликаты, проверяет непрерывность номеров `seq`.
public struct EventLog: Equatable, Sendable {
    /// Наибольший `seq`, до которого все события получены без пропусков.
    public private(set) var lastSeq: Int
    public private(set) var events: [JobEvent] = []

    public struct MergeResult: Equatable, Sendable {
        /// Реально новые события (в порядке seq).
        public var applied: [JobEvent]
        /// Пришло событие «из будущего»: между lastSeq и ним есть пропуск — нужно дочитать по REST.
        public var gap: Bool
    }

    public init(lastSeq: Int = 0, events: [JobEvent] = []) {
        self.lastSeq = lastSeq
        self.events = events
        if let m = events.map(\.seq).max(), m > lastSeq { self.lastSeq = m }
    }

    @discardableResult
    public mutating func merge(_ incoming: [JobEvent]) -> MergeResult {
        var applied: [JobEvent] = []
        var gap = false
        for e in incoming.sorted(by: { $0.seq < $1.seq }) {
            if e.seq <= lastSeq { continue }                 // дубликат / уже было
            if e.seq == lastSeq + 1 {
                events.append(e); applied.append(e); lastSeq = e.seq
            } else {
                gap = true                                   // пропуск; не применяем, дочитаем REST-ом
                break
            }
        }
        return MergeResult(applied: applied, gap: gap)
    }
}

/// Состояние job, выведенное из событий: то, что показывает экран задания.
public struct JobProjection: Equatable, Sendable {
    public struct LogEntry: Equatable, Sendable, Identifiable {
        public var id: Int          // seq
        public var ts: Date?
        public var stream: String   // agent | stdout | stderr | system
        public var text: String
    }
    public struct FileEntry: Equatable, Sendable, Identifiable {
        public var path: String
        public var oldPath: String?
        public var change: String
        public var additions: Int
        public var deletions: Int
        public var id: String { path }
    }
    public struct TestEntry: Equatable, Sendable, Identifiable {
        public var id: Int          // seq
        public var profile: String?
        public var name: String
        public var outcome: String
        public var durationMs: Int?
        public var message: String?
    }
    public struct TestSummary: Equatable, Sendable, Identifiable {
        public var id: Int
        public var profile: String?
        public var passed: Int
        public var failed: Int
        public var skipped: Int
        public var durationMs: Int?
        public var exitCode: Int?
    }
    public struct AgentMessage: Equatable, Sendable, Identifiable {
        public var id: Int
        public var text: String
    }

    public var status: JobStatus?
    public var queuePosition: Int?
    public var phase: String?
    public var logs: [LogEntry] = []
    public var messages: [AgentMessage] = []
    public var files: [FileEntry] = []
    public var tests: [TestEntry] = []
    public var testSummaries: [TestSummary] = []
    public var errorMessage: String?
    public var summary: String?
    public var isFinished: Bool { status?.isTerminal ?? false }

    public init() {}

    public mutating func apply(_ events: [JobEvent]) { for e in events { apply(e) } }

    public mutating func apply(_ e: JobEvent) {
        let d = e.data
        switch e.kind {
        case .status:
            if let s = d["status"]?.stringValue, let st = JobStatus(rawValue: s) { status = st }
            queuePosition = d["queue_position"]?.intValue
        case .phase:
            phase = d["phase"]?.stringValue
        case .log:
            logs.append(LogEntry(id: e.seq, ts: e.ts, stream: d["stream"]?.stringValue ?? "stdout",
                                 text: d["text"]?.stringValue ?? ""))
        case .message:
            if let t = d["text"]?.stringValue { messages.append(AgentMessage(id: e.seq, text: t)) }
        case .fileChange:
            guard let path = d["path"]?.stringValue else { return }
            let entry = FileEntry(path: path, oldPath: d["old_path"]?.stringValue,
                                  change: d["change"]?.stringValue ?? "modified",
                                  additions: d["additions"]?.intValue ?? 0, deletions: d["deletions"]?.intValue ?? 0)
            if let i = files.firstIndex(where: { $0.path == path }) { files[i] = entry } else { files.append(entry) }
        case .testResult:
            tests.append(TestEntry(id: e.seq, profile: d["profile"]?.stringValue, name: d["name"]?.stringValue ?? "?",
                                   outcome: d["outcome"]?.stringValue ?? "?", durationMs: d["duration_ms"]?.intValue,
                                   message: d["message"]?.stringValue))
        case .testSummary:
            testSummaries.append(TestSummary(id: e.seq, profile: d["profile"]?.stringValue,
                                             passed: d["passed"]?.intValue ?? 0, failed: d["failed"]?.intValue ?? 0,
                                             skipped: d["skipped"]?.intValue ?? 0, durationMs: d["duration_ms"]?.intValue,
                                             exitCode: d["exit_code"]?.intValue))
        case .error:
            errorMessage = d["message"]?.stringValue ?? d["code"]?.stringValue
        case .done:
            if let s = d["status"]?.stringValue, let st = JobStatus(rawValue: s) { status = st }
            summary = d["summary"]?.stringValue
        case .none:
            break      // неизвестный тип события — пропускаем, но номер уже учтён в EventLog
        }
    }

    /// Весь лог одним текстом (для просмотра и «Скопировать»).
    public var logText: String { logs.map(\.text).joined() }
}
