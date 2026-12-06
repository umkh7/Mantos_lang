import Foundation

/// Локальный кэш заданий и их событий: журнал можно читать без связи, а после перерыва
/// приложение продолжает дочитывать с сохранённого `seq` (пропущенные обновления).
public actor JobCache {
    public struct Snapshot: Codable, Equatable, Sendable {
        public var lastSeq: Int
        public var events: [JobEvent]
        /// Старые события были отброшены из-за лимита размера.
        public var truncated: Bool
    }

    private let dir: URL
    private let maxEventsPerJob: Int
    private let fm = FileManager.default
    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .millisecondsSince1970; return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .millisecondsSince1970; return d
    }()

    public init(directory: URL, maxEventsPerJob: Int = 20_000) {
        self.dir = directory
        self.maxEventsPerJob = maxEventsPerJob
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func eventsURL(_ id: String) -> URL {
        dir.appendingPathComponent("events-" + MantosClient.encodeSegment(id) + ".json")
    }
    private var jobsURL: URL { dir.appendingPathComponent("jobs.json") }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    public func loadEvents(jobID: String) -> Snapshot? {
        guard let d = try? Data(contentsOf: eventsURL(jobID)) else { return nil }
        return try? decoder.decode(Snapshot.self, from: d)
    }

    /// Добавляет новые события (дубликаты по seq отбрасываются) и возвращает итоговый снимок.
    @discardableResult
    public func append(jobID: String, events: [JobEvent]) throws -> Snapshot {
        var snap = loadEvents(jobID: jobID) ?? Snapshot(lastSeq: 0, events: [], truncated: false)
        let known = Set(snap.events.map(\.seq))
        for e in events.sorted(by: { $0.seq < $1.seq }) where !known.contains(e.seq) && e.seq > 0 {
            snap.events.append(e)
            snap.lastSeq = max(snap.lastSeq, e.seq)
        }
        if snap.events.count > maxEventsPerJob {
            snap.events.removeFirst(snap.events.count - maxEventsPerJob)
            snap.truncated = true
        }
        try write(try encoder.encode(snap), to: eventsURL(jobID))
        return snap
    }

    public func saveJobs(_ jobs: [Job]) throws {
        try write(try encoder.encode(jobs), to: jobsURL)
    }

    public func loadJobs() -> [Job] {
        guard let d = try? Data(contentsOf: jobsURL) else { return [] }
        return (try? decoder.decode([Job].self, from: d)) ?? []
    }

    public func delete(jobID: String) throws {
        if fm.fileExists(atPath: eventsURL(jobID).path) { try fm.removeItem(at: eventsURL(jobID)) }
    }

    /// Удаляет кэш событий job, которых больше нет в списке.
    public func prune(keeping ids: Set<String>) {
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.lastPathComponent.hasPrefix("events-") {
            let name = String(f.deletingPathExtension().lastPathComponent.dropFirst("events-".count))
            let decoded = name.removingPercentEncoding ?? name
            if !ids.contains(decoded) { try? fm.removeItem(at: f) }
        }
    }
}
