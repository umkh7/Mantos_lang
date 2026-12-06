import Foundation

public enum MantosJSON {
    private static func parseDate(_ s: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFraction.date(from: s) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: s)
    }

    public static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .custom { decoder in
            let s = try decoder.singleValueContainer().decode(String.self)
            if let date = parseDate(s) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Неверная дата: \(s)"))
        }
        return d
    }

    public static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

public enum JobStreamItem: Equatable, Sendable {
    case event(JobEvent)
    case end
}

/// То, что нужно «следилке» за job (подменяется в тестах).
public protocol WorkEventSource: Sendable {
    func jobEvents(id: String, after: Int, limit: Int) async throws -> EventPage
    func jobStream(id: String, after: Int) -> AsyncThrowingStream<JobStreamItem, Error>
}

/// Клиент API Mantos. Ключ запрашивается у провайдера при каждом запросе и нигде не сохраняется.
public final class MantosClient: WorkEventSource, @unchecked Sendable {
    public let config: ConnectionConfig
    private let transport: HTTPTransport
    private let apiKey: @Sendable () -> String?
    private let decoder = MantosJSON.makeDecoder()
    private let encoder = MantosJSON.makeEncoder()

    public init(config: ConnectionConfig, transport: HTTPTransport, apiKey: @escaping @Sendable () -> String?) {
        self.config = config; self.transport = transport; self.apiKey = apiKey
    }

    // MARK: - URL / запросы

    static func encodeSegment(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    func makeURL(_ path: String, query: [(String, String)] = []) throws -> URL {
        var s = config.baseURL.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        s += path
        if !query.isEmpty {
            s += "?" + query.map { "\(Self.encodeSegment($0.0))=\(Self.encodeSegment($0.1))" }.joined(separator: "&")
        }
        guard let url = URL(string: s) else { throw MantosError.invalidBaseURL("не удалось собрать адрес запроса") }
        return url
    }

    private func headers(accept: String, json: Bool = false, extra: [String: String] = [:]) throws -> [String: String] {
        guard let key = apiKey(), !key.isEmpty else { throw MantosError.notConfigured }
        var h = ["Authorization": "Bearer \(key)", "Accept": accept, "X-Request-ID": UUID().uuidString]
        if json { h["Content-Type"] = "application/json" }
        for (k, v) in extra { h[k] = v }
        return h
    }

    private func perform(_ method: String, _ path: String, query: [(String, String)] = [],
                         body: Data? = nil, contentType: String? = nil,
                         accept: String = "application/json", extra: [String: String] = [:]) async throws -> HTTPResponse {
        var h = try headers(accept: accept, json: false, extra: extra)
        if let ct = contentType { h["Content-Type"] = ct }
        let req = HTTPRequest(method: method, url: try makeURL(path, query: query), headers: h,
                              body: body, timeout: config.requestTimeout)
        let resp = try await transport.send(req)
        if resp.status >= 400 {
            throw MantosError.from(status: resp.status, data: resp.body, retryAfterHeader: resp.headers["retry-after"])
        }
        return resp
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try decoder.decode(T.self, from: data) }
        catch { throw MantosError.invalidResponse(String(describing: type)) }
    }

    private func getJSON<T: Decodable>(_ path: String, query: [(String, String)] = []) async throws -> T {
        try decode(T.self, try await perform("GET", path, query: query).body)
    }

    private func sendJSON<B: Encodable, T: Decodable>(_ method: String, _ path: String, body: B,
                                                       idempotencyKey: String? = nil) async throws -> T {
        var extra: [String: String] = [:]
        if let k = idempotencyKey { extra["Idempotency-Key"] = k }
        let data = try encoder.encode(body)
        return try decode(T.self, try await perform(method, path, body: data, contentType: "application/json", extra: extra).body)
    }

    // MARK: - System

    public func health() async throws -> Health { try await getJSON("/v1/health") }
    public func models() async throws -> [ModelInfo] { (try await getJSON("/v1/models") as ModelList).data }
    public func stats() async throws -> Stats { try await getJSON("/v1/system/stats") }

    // MARK: - Chat

    public func chat(_ request: ChatRequest) async throws -> ChatCompletion {
        var r = request; r.stream = false
        return try await sendJSON("POST", "/v1/chat/completions", body: r)
    }

    /// Потоковый чат. Закрытие/отмена итерации закрывает соединение (сервер прерывает генерацию).
    /// Если поток оборвался до `[DONE]`/finish_reason — выбрасывается `.unreachable`, чтобы интерфейс
    /// пометил ответ как прерванный, а не как завершённый.
    public func chatStream(_ request: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, Error> {
        var r = request; r.stream = true
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let body = try encoder.encode(r)
                    var h = try headers(accept: "text/event-stream", json: true)
                    h["Cache-Control"] = "no-cache"
                    let req = HTTPRequest(method: "POST", url: try makeURL("/v1/chat/completions"),
                                          headers: h, body: body, timeout: 120)
                    let resp = try await transport.stream(req)
                    if resp.status >= 400 {
                        let data = try await Self.collect(resp.body)
                        throw MantosError.from(status: resp.status, data: data, retryAfterHeader: resp.headers["retry-after"])
                    }
                    var parser = SSEParser()
                    var finished = false
                    for try await chunk in resp.body {
                        for ev in parser.feed(chunk) {
                            if ev.event == "error" {
                                if let b = try? decoder.decode(ServerErrorBody.self, from: Data(ev.data.utf8)) {
                                    throw MantosError.server(status: 200, code: b.error.code, message: b.error.message,
                                                             requestId: b.error.requestId)
                                }
                                throw MantosError.invalidResponse("error-событие")
                            }
                            let payload = ev.data.trimmingCharacters(in: .whitespacesAndNewlines)
                            if payload == "[DONE]" { finished = true; continue }
                            guard !payload.isEmpty else { continue }
                            guard let chunk = try? decoder.decode(ChatChunk.self, from: Data(payload.utf8)) else {
                                throw MantosError.invalidResponse("ChatChunk")
                            }
                            for choice in chunk.choices {
                                if let text = choice.delta?.content, !text.isEmpty {
                                    continuation.yield(.delta(text))
                                }
                                if let reason = choice.finishReason {
                                    finished = true
                                    continuation.yield(.finished(reason: reason, usage: chunk.usage))
                                }
                            }
                        }
                    }
                    if !finished { throw MantosError.unreachable("поток ответа оборвался") }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: MantosError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static func collect(_ stream: AsyncThrowingStream<Data, Error>, limit: Int = 1_000_000) async throws -> Data {
        var data = Data()
        for try await part in stream {
            data.append(part)
            if data.count > limit { break }
        }
        return data
    }

    // MARK: - Work

    public func workspaces() async throws -> [Workspace] { (try await getJSON("/v1/work/workspaces") as WorkspaceList).data }
    public func queue() async throws -> QueueInfo { try await getJSON("/v1/work/queue") }

    public func createJob(_ job: JobCreate, idempotencyKey: String = UUID().uuidString) async throws -> Job {
        try await sendJSON("POST", "/v1/work/jobs", body: job, idempotencyKey: idempotencyKey)
    }

    public func listJobs(status: [JobStatus]? = nil, limit: Int = 30, cursor: String? = nil,
                         updatedAfter: Date? = nil) async throws -> JobList {
        var q: [(String, String)] = [("limit", String(limit))]
        if let s = status, !s.isEmpty { q.append(("status", s.map(\.rawValue).joined(separator: ","))) }
        if let c = cursor { q.append(("cursor", c)) }
        if let d = updatedAfter {
            let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            q.append(("updated_after", f.string(from: d)))
        }
        return try await getJSON("/v1/work/jobs", query: q)
    }

    public func job(id: String) async throws -> Job { try await getJSON("/v1/work/jobs/\(Self.encodeSegment(id))") }

    public func cancelJob(id: String) async throws -> Job {
        let resp = try await perform("POST", "/v1/work/jobs/\(Self.encodeSegment(id))/cancel")
        return try decode(Job.self, resp.body)
    }

    public func jobEvents(id: String, after: Int, limit: Int = 500) async throws -> EventPage {
        try await getJSON("/v1/work/jobs/\(Self.encodeSegment(id))/events",
                          query: [("after", String(after)), ("limit", String(limit))])
    }

    public func jobStream(id: String, after: Int) -> AsyncThrowingStream<JobStreamItem, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var h = try headers(accept: "text/event-stream", extra: ["Last-Event-ID": String(after)])
                    h["Cache-Control"] = "no-cache"
                    let req = HTTPRequest(method: "GET",
                                          url: try makeURL("/v1/work/jobs/\(Self.encodeSegment(id))/stream",
                                                           query: [("after", String(after))]),
                                          headers: h, timeout: 60)
                    let resp = try await transport.stream(req)
                    if resp.status >= 400 {
                        let data = try await Self.collect(resp.body)
                        throw MantosError.from(status: resp.status, data: data, retryAfterHeader: resp.headers["retry-after"])
                    }
                    var parser = SSEParser()
                    for try await chunk in resp.body {
                        for ev in parser.feed(chunk) {
                            if ev.event == "end" { continuation.yield(.end); continuation.finish(); return }
                            if ev.event == "error",
                               let b = try? decoder.decode(ServerErrorBody.self, from: Data(ev.data.utf8)) {
                                throw MantosError.server(status: 200, code: b.error.code, message: b.error.message,
                                                         requestId: b.error.requestId)
                            }
                            guard !ev.data.isEmpty else { continue }
                            guard let e = try? decoder.decode(JobEvent.self, from: Data(ev.data.utf8)) else { continue }
                            continuation.yield(.event(e))
                        }
                    }
                    continuation.finish()       // соединение закрыто без `end` — вызывающий переподключится
                } catch is CancellationError {
                    continuation.finish(throwing: MantosError.cancelled)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func changes(id: String) async throws -> Changes {
        try await getJSON("/v1/work/jobs/\(Self.encodeSegment(id))/changes")
    }

    public func fileDiff(id: String, path: String) async throws -> String {
        let r = try await perform("GET", "/v1/work/jobs/\(Self.encodeSegment(id))/diff",
                                  query: [("path", path)], accept: "text/x-diff")
        return String(decoding: r.body, as: UTF8.self)
    }

    public func patch(id: String) async throws -> Data {
        try await perform("GET", "/v1/work/jobs/\(Self.encodeSegment(id))/patch", accept: "text/x-diff").body
    }

    public func tests(id: String) async throws -> [TestRun] {
        (try await getJSON("/v1/work/jobs/\(Self.encodeSegment(id))/tests") as TestRuns).runs
    }

    // MARK: - Uploads

    public func createUpload(_ create: UploadCreate, idempotencyKey: String = UUID().uuidString) async throws -> Upload {
        try await sendJSON("POST", "/v1/uploads", body: create, idempotencyKey: idempotencyKey)
    }

    public func upload(id: String) async throws -> Upload {
        try await getJSON("/v1/uploads/\(Self.encodeSegment(id))")
    }

    /// Загружает кусок. При `409` возвращает текущее смещение сервера в `.conflict`.
    public enum ChunkResult: Equatable, Sendable {
        case accepted(offset: Int64)
        case conflict(serverOffset: Int64)
    }

    public func putChunk(uploadId: String, offset: Int64, data: Data) async throws -> ChunkResult {
        let h = try headers(accept: "application/json",
                            extra: ["Upload-Offset": String(offset), "Content-Type": "application/octet-stream"])
        let req = HTTPRequest(method: "PUT", url: try makeURL("/v1/uploads/\(Self.encodeSegment(uploadId))"),
                              headers: h, body: data, timeout: 120)
        let resp = try await transport.send(req)
        if resp.status == 409, let o = try? decoder.decode(UploadOffset.self, from: resp.body) {
            return .conflict(serverOffset: o.offset)
        }
        if resp.status >= 400 {
            throw MantosError.from(status: resp.status, data: resp.body, retryAfterHeader: resp.headers["retry-after"])
        }
        return .accepted(offset: try decode(UploadOffset.self, resp.body).offset)
    }

    public func completeUpload(id: String) async throws -> FileObject {
        let resp = try await perform("POST", "/v1/uploads/\(Self.encodeSegment(id))/complete")
        return try decode(FileObject.self, resp.body)
    }

    public func deleteFile(id: String) async throws {
        _ = try await perform("DELETE", "/v1/files/\(Self.encodeSegment(id))")
    }
}
