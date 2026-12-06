import Foundation
import XCTest
@testable import MantosKit

final class Recorder<T: Sendable>: @unchecked Sendable {
    private var items: [T] = []
    private let lock = NSLock()
    func add(_ t: T) { lock.lock(); items.append(t); lock.unlock() }
    var all: [T] { lock.lock(); defer { lock.unlock() }; return items }
    var last: T? { all.last }
    var count: Int { all.count }
}

/// Подставной транспорт: никаких реальных сетевых вызовов.
final class MockTransport: HTTPTransport, @unchecked Sendable {
    let requests = Recorder<HTTPRequest>()
    var sendHandler: @Sendable (HTTPRequest) async throws -> HTTPResponse = { _ in HTTPResponse(status: 200) }
    var streamHandler: @Sendable (HTTPRequest) async throws -> HTTPStreamResponse = { _ in
        HTTPStreamResponse(status: 200, body: AsyncThrowingStream { $0.finish() })
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requests.add(request)
        return try await sendHandler(request)
    }

    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        requests.add(request)
        return try await streamHandler(request)
    }

    static func json(_ status: Int = 200, _ text: String, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(status: status, headers: headers, body: Data(text.utf8))
    }

    static func sse(_ chunks: [String], status: Int = 200, failWith: Error? = nil) -> HTTPStreamResponse {
        HTTPStreamResponse(status: status, headers: ["content-type": "text/event-stream"],
                           body: AsyncThrowingStream { c in
            for ch in chunks { c.yield(Data(ch.utf8)) }
            c.finish(throwing: failWith)
        })
    }
}

func makeClient(_ transport: MockTransport, key: String? = "test-key-123",
                base: String = "https://mantos.example.com/api") -> MantosClient {
    let url = try! BaseURL.normalize(base).get()
    return MantosClient(config: ConnectionConfig(baseURL: url), transport: transport, apiKey: { key })
}

func event(_ seq: Int, _ type: String = "log", _ data: JSONValue = .object([:])) -> JobEvent {
    JobEvent(seq: seq, ts: nil, type: type, data: data)
}

func tempDir(_ name: String = #function) -> URL {
    let u = FileManager.default.temporaryDirectory
        .appendingPathComponent("mantoskit-tests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

let healthJSON = """
{"status":"ok","api_version":"1.0","server_time":"2026-12-06T10:15:30.123Z",
 "model":{"name":"qwen3.6:35b-coding","available":true,"loaded":true},
 "work":{"enabled":true,"agent":"aider 0.86.2"},"scopes":["chat","work","stats"],
 "limits":{"max_prompt_chars":200000,"max_file_bytes":26214400,"max_files_per_request":20,
 "max_total_upload_bytes":104857600,"max_context_chars":120000,"max_concurrent_jobs":1,"max_queue_length":20}}
"""

let jobJSON = """
{"id":"job_1","title":"T","status":"running","phase":"editing","workspace":"default","test_profile":"unit",
 "branch":"mantos/job_1","queue_position":null,"created_at":"2026-12-06T10:00:00Z","started_at":"2026-12-06T10:00:05.5Z",
 "finished_at":null,"last_seq":7,"summary":null,"error":null,
 "stats":{"files_changed":1,"additions":2,"deletions":1,"tests":{"passed":3,"failed":0,"skipped":1}}}
"""
