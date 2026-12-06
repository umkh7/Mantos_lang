import Foundation

// Модели строго по docs/openapi.yaml. Ключи JSON задаются явно (без автоконвертации),
// чтобы произвольные объекты (payload событий) не искажались.

// MARK: - System

public struct Limits: Codable, Equatable, Sendable {
    public var maxPromptChars: Int?
    public var maxFileBytes: Int64?
    public var maxFilesPerRequest: Int?
    public var maxTotalUploadBytes: Int64?
    public var maxContextChars: Int?
    public var maxConcurrentJobs: Int?
    public var maxQueueLength: Int?

    enum CodingKeys: String, CodingKey {
        case maxPromptChars = "max_prompt_chars", maxFileBytes = "max_file_bytes",
             maxFilesPerRequest = "max_files_per_request", maxTotalUploadBytes = "max_total_upload_bytes",
             maxContextChars = "max_context_chars", maxConcurrentJobs = "max_concurrent_jobs",
             maxQueueLength = "max_queue_length"
    }

    public init(maxPromptChars: Int? = nil, maxFileBytes: Int64? = nil, maxFilesPerRequest: Int? = nil,
                maxTotalUploadBytes: Int64? = nil, maxContextChars: Int? = nil,
                maxConcurrentJobs: Int? = nil, maxQueueLength: Int? = nil) {
        self.maxPromptChars = maxPromptChars; self.maxFileBytes = maxFileBytes
        self.maxFilesPerRequest = maxFilesPerRequest; self.maxTotalUploadBytes = maxTotalUploadBytes
        self.maxContextChars = maxContextChars; self.maxConcurrentJobs = maxConcurrentJobs
        self.maxQueueLength = maxQueueLength
    }
}

public struct ModelState: Codable, Equatable, Sendable {
    public var name: String
    public var available: Bool
    public var loaded: Bool?
    public var latencyMs: Int?
    public var checkedAt: Date?

    enum CodingKeys: String, CodingKey {
        case name, available, loaded, latencyMs = "latency_ms", checkedAt = "checked_at"
    }

    public init(name: String, available: Bool, loaded: Bool? = nil, latencyMs: Int? = nil, checkedAt: Date? = nil) {
        self.name = name; self.available = available; self.loaded = loaded
        self.latencyMs = latencyMs; self.checkedAt = checkedAt
    }
}

public enum Scope: String, Codable, Sendable {
    case chat, work, stats
}

public struct WorkInfo: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var agent: String?
}

public struct Health: Codable, Equatable, Sendable {
    public var status: String          // ok | degraded | down
    public var apiVersion: String
    public var serverTime: Date?
    public var model: ModelState
    public var work: WorkInfo?
    public var scopes: [String]
    public var limits: Limits?

    enum CodingKeys: String, CodingKey {
        case status, apiVersion = "api_version", serverTime = "server_time", model, work, scopes, limits
    }

    public func has(_ scope: Scope) -> Bool { scopes.contains(scope.rawValue) }
}

public struct ModelInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String?
    public var contextLength: Int?
    public var capabilities: [String]?

    enum CodingKeys: String, CodingKey { case id, name, contextLength = "context_length", capabilities }
}

public struct ModelList: Codable, Equatable, Sendable {
    public var data: [ModelInfo]
}

public struct Stats: Codable, Equatable, Sendable {
    public struct GPU: Codable, Equatable, Sendable {
        public var name: String?
        public var utilizationPct: Double?
        public var memoryUsedMb: Double?
        public var memoryTotalMb: Double?
        public var temperatureC: Double?
        public var powerW: Double?
        enum CodingKeys: String, CodingKey {
            case name, utilizationPct = "utilization_pct", memoryUsedMb = "memory_used_mb",
                 memoryTotalMb = "memory_total_mb", temperatureC = "temperature_c", powerW = "power_w"
        }
    }
    public struct CPU: Codable, Equatable, Sendable {
        public var utilizationPct: Double?
        public var load1: Double?
        enum CodingKeys: String, CodingKey { case utilizationPct = "utilization_pct", load1 }
    }
    public struct RAM: Codable, Equatable, Sendable {
        public var usedMb: Double?
        public var totalMb: Double?
        enum CodingKeys: String, CodingKey { case usedMb = "used_mb", totalMb = "total_mb" }
    }
    public struct Disk: Codable, Equatable, Sendable {
        public var label: String?
        public var usedGb: Double?
        public var totalGb: Double?
        enum CodingKeys: String, CodingKey { case label, usedGb = "used_gb", totalGb = "total_gb" }
    }
    public struct Tunnel: Codable, Equatable, Sendable {
        public var reachable: Bool
    }
    public struct QueueCounts: Codable, Equatable, Sendable {
        public var running: Int?
        public var queued: Int?
    }

    public var ts: Date?
    public var gpu: GPU?
    public var cpu: CPU?
    public var ram: RAM?
    public var disk: Disk?
    public var model: ModelState?
    public var ollamaTunnel: Tunnel?
    public var queue: QueueCounts?

    enum CodingKeys: String, CodingKey {
        case ts, gpu, cpu, ram, disk, model, ollamaTunnel = "ollama_tunnel", queue
    }
}

// MARK: - Chat

public enum ChatRole: String, Codable, Sendable {
    case system, user, assistant
}

public struct ChatMessage: Codable, Equatable, Sendable {
    public var role: ChatRole
    public var content: String
    public var fileIds: [String]?

    enum CodingKeys: String, CodingKey { case role, content, fileIds = "file_ids" }

    public init(role: ChatRole, content: String, fileIds: [String]? = nil) {
        self.role = role; self.content = content
        self.fileIds = (fileIds?.isEmpty ?? true) ? nil : fileIds
    }
}

public struct ChatRequest: Codable, Equatable, Sendable {
    public var model: String
    public var messages: [ChatMessage]
    public var stream: Bool
    public var temperature: Double?
    public var topP: Double?
    public var maxTokens: Int?
    public var stop: [String]?

    enum CodingKeys: String, CodingKey {
        case model, messages, stream, temperature, topP = "top_p", maxTokens = "max_tokens", stop
    }

    public init(model: String, messages: [ChatMessage], stream: Bool = true, temperature: Double? = nil,
                topP: Double? = nil, maxTokens: Int? = nil, stop: [String]? = nil) {
        self.model = model; self.messages = messages; self.stream = stream
        self.temperature = temperature; self.topP = topP; self.maxTokens = maxTokens; self.stop = stop
    }
}

public struct Usage: Codable, Equatable, Sendable {
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var totalTokens: Int?
    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens", completionTokens = "completion_tokens", totalTokens = "total_tokens"
    }
}

public struct ChatCompletion: Codable, Equatable, Sendable {
    public struct Choice: Codable, Equatable, Sendable {
        public var index: Int?
        public var message: ChatMessage?
        public var finishReason: String?
        enum CodingKeys: String, CodingKey { case index, message, finishReason = "finish_reason" }
    }
    public var id: String?
    public var model: String?
    public var choices: [Choice]
    public var usage: Usage?
}

public struct ChatChunk: Codable, Equatable, Sendable {
    public struct Delta: Codable, Equatable, Sendable {
        public var role: String?
        public var content: String?
    }
    public struct Choice: Codable, Equatable, Sendable {
        public var index: Int?
        public var delta: Delta?
        public var finishReason: String?
        enum CodingKeys: String, CodingKey { case index, delta, finishReason = "finish_reason" }
    }
    public var id: String?
    public var model: String?
    public var choices: [Choice]
    public var usage: Usage?
}

/// Событие потока чата для интерфейса.
public enum ChatStreamEvent: Equatable, Sendable {
    case delta(String)
    case finished(reason: String?, usage: Usage?)
}

// MARK: - Uploads / files

public struct UploadCreate: Codable, Equatable, Sendable {
    public var filename: String
    public var bytes: Int64
    public var purpose: String
    public var sha256: String?
}

public struct Upload: Codable, Equatable, Sendable {
    public var uploadId: String
    public var chunkSize: Int?
    public var offset: Int64
    public var bytes: Int64?
    enum CodingKeys: String, CodingKey { case uploadId = "upload_id", chunkSize = "chunk_size", offset, bytes }
}

public struct UploadOffset: Codable, Equatable, Sendable {
    public var offset: Int64
}

public struct FileObject: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var filename: String
    public var bytes: Int64
    public var sha256: String?
    public var purpose: String?
    public var createdAt: Date?
    public var expiresAt: Date?
    enum CodingKeys: String, CodingKey {
        case id, filename, bytes, sha256, purpose, createdAt = "created_at", expiresAt = "expires_at"
    }
}

// MARK: - Work

public struct TestProfile: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
}

public struct Workspace: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var testProfiles: [TestProfile]?
    public var defaultTestProfile: String?
    enum CodingKeys: String, CodingKey {
        case id, name, testProfiles = "test_profiles", defaultTestProfile = "default_test_profile"
    }
}

public struct WorkspaceList: Codable, Equatable, Sendable {
    public var data: [Workspace]
}

public struct QueueInfo: Codable, Equatable, Sendable {
    public var running: Int
    public var queued: Int
    public var maxConcurrent: Int?
    public var maxQueueLength: Int?
    enum CodingKeys: String, CodingKey {
        case running, queued, maxConcurrent = "max_concurrent", maxQueueLength = "max_queue_length"
    }
}

public enum JobStatus: String, Codable, Equatable, Sendable {
    case queued, running, stopping, succeeded, failed, cancelled

    /// Job больше не изменится.
    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled: return true
        default: return false
        }
    }
    /// Job можно остановить.
    public var isStoppable: Bool { self == .queued || self == .running }
}

public struct JobError: Codable, Equatable, Sendable {
    public var code: String?
    public var message: String?
}

public struct TestCounts: Codable, Equatable, Sendable {
    public var passed: Int?
    public var failed: Int?
    public var skipped: Int?
}

public struct JobStats: Codable, Equatable, Sendable {
    public var filesChanged: Int?
    public var additions: Int?
    public var deletions: Int?
    public var tests: TestCounts?
    enum CodingKeys: String, CodingKey {
        case filesChanged = "files_changed", additions, deletions, tests
    }
}

public struct Job: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String?
    public var status: JobStatus
    public var phase: String?
    public var workspace: String?
    public var testProfile: String?
    public var branch: String?
    public var queuePosition: Int?
    public var createdAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var lastSeq: Int
    public var summary: String?
    public var error: JobError?
    public var stats: JobStats?

    enum CodingKeys: String, CodingKey {
        case id, title, status, phase, workspace, testProfile = "test_profile", branch,
             queuePosition = "queue_position", createdAt = "created_at", startedAt = "started_at",
             finishedAt = "finished_at", lastSeq = "last_seq", summary, error, stats
    }
}

public struct JobList: Codable, Equatable, Sendable {
    public var data: [Job]
    public var nextCursor: String?
    public var serverTime: Date?
    enum CodingKeys: String, CodingKey { case data, nextCursor = "next_cursor", serverTime = "server_time" }
}

public struct JobCreate: Codable, Equatable, Sendable {
    public var title: String?
    public var prompt: String?
    public var promptFileId: String?
    public var fileIds: [String]
    public var workspace: String?
    public var testProfile: String?

    enum CodingKeys: String, CodingKey {
        case title, prompt, promptFileId = "prompt_file_id", fileIds = "file_ids",
             workspace, testProfile = "test_profile"
    }

    public init(title: String? = nil, prompt: String? = nil, promptFileId: String? = nil,
                fileIds: [String] = [], workspace: String? = nil, testProfile: String? = nil) {
        self.title = title; self.prompt = prompt; self.promptFileId = promptFileId
        self.fileIds = fileIds; self.workspace = workspace; self.testProfile = testProfile
    }
}

// MARK: Events

public enum EventType: String, Codable, Equatable, Sendable {
    case status, phase, log, message
    case fileChange = "file_change"
    case testResult = "test_result"
    case testSummary = "test_summary"
    case error, done
}

public struct JobEvent: Codable, Equatable, Sendable, Identifiable {
    public var seq: Int
    public var ts: Date?
    public var type: String          // строкой: новые типы сервера не ломают декодирование
    public var data: JSONValue

    public var id: Int { seq }
    public var kind: EventType? { EventType(rawValue: type) }

    public init(seq: Int, ts: Date? = nil, type: String, data: JSONValue) {
        self.seq = seq; self.ts = ts; self.type = type; self.data = data
    }
}

public struct EventPage: Codable, Equatable, Sendable {
    public var data: [JobEvent]
    public var lastSeq: Int
    public var jobStatus: JobStatus?
    public var hasMore: Bool?
    enum CodingKeys: String, CodingKey {
        case data, lastSeq = "last_seq", jobStatus = "job_status", hasMore = "has_more"
    }
}

// MARK: Results

public struct FileChange: Codable, Equatable, Sendable, Identifiable {
    public var path: String
    public var oldPath: String?
    public var change: String          // added | modified | deleted | renamed
    public var additions: Int?
    public var deletions: Int?
    public var binary: Bool?
    public var diff: String?
    public var diffTruncated: Bool?

    public var id: String { path }

    enum CodingKeys: String, CodingKey {
        case path, oldPath = "old_path", change, additions, deletions, binary, diff, diffTruncated = "diff_truncated"
    }
}

public struct Changes: Codable, Equatable, Sendable {
    public var files: [FileChange]
    public var totalAdditions: Int?
    public var totalDeletions: Int?
    enum CodingKeys: String, CodingKey {
        case files, totalAdditions = "total_additions", totalDeletions = "total_deletions"
    }
}

public struct TestCase: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var outcome: String         // passed | failed | skipped | error
    public var durationMs: Int?
    public var message: String?
    public var id: String { name }
    enum CodingKeys: String, CodingKey { case name, outcome, durationMs = "duration_ms", message }
}

public struct TestRun: Codable, Equatable, Sendable, Identifiable {
    public var profile: String
    public var status: String          // passed | failed | error
    public var passed: Int?
    public var failed: Int?
    public var skipped: Int?
    public var durationMs: Int?
    public var exitCode: Int?
    public var startedAt: Date?
    public var cases: [TestCase]?
    public var outputTail: String?
    public var id: String { profile + (startedAt.map { String($0.timeIntervalSince1970) } ?? "") }
    enum CodingKeys: String, CodingKey {
        case profile, status, passed, failed, skipped, durationMs = "duration_ms",
             exitCode = "exit_code", startedAt = "started_at", cases, outputTail = "output_tail"
    }
}

public struct TestRuns: Codable, Equatable, Sendable {
    public var runs: [TestRun]
}
