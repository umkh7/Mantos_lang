import XCTest
@testable import MantosKit

final class SSEParserTests: XCTestCase {
    func feedAll(_ parts: [String]) -> [SSEEvent] {
        var p = SSEParser(); var out: [SSEEvent] = []
        for s in parts { out += p.feed(Data(s.utf8)) }
        return out
    }

    func testSimpleEvent() {
        let ev = feedAll(["id: 5\nevent: log\ndata: hello\n\n"])
        XCTAssertEqual(ev, [SSEEvent(id: "5", event: "log", data: "hello")])
    }

    func testMultiLineData() {
        XCTAssertEqual(feedAll(["data: a\ndata: b\n\n"]).first?.data, "a\nb")
    }

    func testCRLFAndCR() {
        XCTAssertEqual(feedAll(["data: x\r\n\r\n"]).first?.data, "x")
        XCTAssertEqual(feedAll(["data: y\r\r"]).first?.data, "y")
    }

    func testCRLFSplitAcrossChunks() {
        let ev = feedAll(["data: x\r", "\n\r", "\n", "data: z\n\n"])
        XCTAssertEqual(ev.map(\.data), ["x", "z"])
    }

    func testChunkBoundariesAnywhere() {
        let text = "id: 1\nevent: log\ndata: {\"a\":1}\n\nid: 2\ndata: second\n\n"
        let bytes = Array(text.utf8)
        for size in 1...bytes.count {
            var p = SSEParser(); var out: [SSEEvent] = []
            var i = 0
            while i < bytes.count {
                out += p.feed(Data(bytes[i..<min(i + size, bytes.count)])); i += size
            }
            XCTAssertEqual(out.map(\.data), ["{\"a\":1}", "second"], "chunk size \(size)")
            XCTAssertEqual(out.map(\.id), ["1", "2"])
        }
    }

    func testUTF8SplitInsideCharacter() {
        let text = "data: Привет, мир 🌍\n\n"
        let bytes = Array(text.utf8)
        var p = SSEParser(); var out: [SSEEvent] = []
        for b in bytes { out += p.feed(Data([b])) }                  // по одному байту
        XCTAssertEqual(out.first?.data, "Привет, мир 🌍")
    }

    func testCommentsAndPingIgnored() {
        let ev = feedAll([": ping\n\ndata: ok\n\n: ping\n\n"])
        XCTAssertEqual(ev.map(\.data), ["ok"])
    }

    func testEventWithoutData() {
        let ev = feedAll(["event: end\n\n"])
        XCTAssertEqual(ev, [SSEEvent(id: nil, event: "end", data: "")])
    }

    func testBOMAndNoSpaceAfterColon() {
        var p = SSEParser()
        let out = p.feed(Data([0xEF, 0xBB, 0xBF]) + Data("data:no-space\n\n".utf8))
        XCTAssertEqual(out.first?.data, "no-space")
    }

    func testLastIDTracked() {
        var p = SSEParser()
        _ = p.feed(Data("id: 41\ndata: a\n\nid: 42\ndata: b\n\n".utf8))
        XCTAssertEqual(p.lastID, "42")
    }

    func testIncompleteEventIsNotDispatchedOnReset() {
        var p = SSEParser()
        XCTAssertTrue(p.feed(Data("data: partial\n".utf8)).isEmpty)
        p.reset()
        XCTAssertTrue(p.feed(Data("\n".utf8)).isEmpty)
    }
}

final class SHA256Tests: XCTestCase {
    func testVectors() {
        XCTAssertEqual(SHA256Hasher.hash(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256Hasher.hash(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(SHA256Hasher.hash(Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8)),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
    }

    func testMillionA() {
        XCTAssertEqual(SHA256Hasher.hash(Data(repeating: 0x61, count: 1_000_000)),
                       "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testStreamingEqualsOneShot() {
        let data = Data((0..<10_007).map { UInt8($0 % 251) })
        var h = SHA256Hasher()
        var i = 0
        for size in [1, 63, 64, 65, 1000, 4096] where i < data.count {
            h.update(data.subdata(in: i..<min(i + size, data.count))); i += size
        }
        h.update(data.subdata(in: i..<data.count))
        XCTAssertEqual(h.finalize(), SHA256Hasher.hash(data))
    }
}

final class ConfigTests: XCTestCase {
    func ok(_ s: String, loopback: Bool = false) -> URL? { try? BaseURL.normalize(s, allowInsecureLoopback: loopback).get() }
    func err(_ s: String, loopback: Bool = false) -> MantosError? {
        if case .failure(let e) = BaseURL.normalize(s, allowInsecureLoopback: loopback) { return e }
        return nil
    }

    func testHTTPSAccepted() {
        XCTAssertEqual(ok("https://mantos.example.com")?.absoluteString, "https://mantos.example.com")
        XCTAssertEqual(ok("  https://mantos.example.com/api/  ")?.absoluteString, "https://mantos.example.com/api")
        XCTAssertEqual(ok("HTTPS://Mantos.Example.com:8443/x")?.scheme, "https")
    }

    func testHTTPRejected() {
        XCTAssertNotNil(err("http://mantos.example.com"))
        XCTAssertNotNil(err("http://localhost:8480"))          // по умолчанию даже loopback — нельзя
        XCTAssertNotNil(err("http://192.168.1.5"))
        XCTAssertNotNil(err("ftp://x.com"))
    }

    func testLoopbackOnlyWhenExplicitlyAllowed() {
        XCTAssertNotNil(ok("http://localhost:8480", loopback: true))
        XCTAssertNotNil(ok("http://127.0.0.1:8480", loopback: true))
        XCTAssertNotNil(err("http://example.com", loopback: true))
    }

    func testJunkRejected() {
        XCTAssertNotNil(err(""))
        XCTAssertNotNil(err("   "))
        XCTAssertNotNil(err("mantos.example.com"))
        XCTAssertNotNil(err("https://"))
        XCTAssertNotNil(err("https://user:pass@mantos.example.com"))
        XCTAssertNotNil(err("https://mantos.example.com/api?x=1"))
        XCTAssertNotNil(err("https://mantos.example.com/#frag"))
    }

    func testInMemorySecretStore() throws {
        let s = InMemorySecretStore()
        XCTAssertNil(try s.read("k"))
        try s.write("v1", account: "k"); try s.write("v2", account: "k")
        XCTAssertEqual(try s.read("k"), "v2")
        try s.remove("k")
        XCTAssertNil(try s.read("k"))
    }

    #if canImport(Security) && !os(Linux)
    func testKeychainRoundTrip() throws {
        let store = KeychainSecretStore(service: "com.umkh7.codex.mantos.tests.\(UUID().uuidString)")
        let account = "api-key"
        defer { try? store.remove(account) }
        do {
            XCTAssertNil(try store.read(account))
            try store.write("secret-1", account: account)
            XCTAssertEqual(try store.read(account), "secret-1")
            try store.write("secret-2", account: account)
            XCTAssertEqual(try store.read(account), "secret-2")
            try store.remove(account)
            XCTAssertNil(try store.read(account))
        } catch let e as KeychainSecretStore.KeychainError {
            // В CI-раннере без подписи/разблокированной связки ключей Keychain может быть недоступен.
            throw XCTSkip("Keychain недоступен в этом окружении тестов (статус \(e.status))")
        }
    }
    #endif
}

final class ErrorAndBackoffTests: XCTestCase {
    func testStatusMapping() {
        XCTAssertEqual(MantosError.from(status: 401, data: Data()), .unauthorized)
        XCTAssertEqual(MantosError.from(status: 403, data: Data()), .forbidden)
        XCTAssertEqual(MantosError.from(status: 404, data: Data()), .notFound)
        XCTAssertEqual(MantosError.from(status: 410, data: Data()), .eventsExpired)
        XCTAssertEqual(MantosError.from(status: 429, data: Data(), retryAfterHeader: "12"), .rateLimited(retryAfter: 12))
        if case .payloadTooLarge = MantosError.from(status: 413, data: Data()) {} else { XCTFail() }
    }

    func testServerBodyParsed() {
        let body = Data(#"{"error":{"code":"queue_full","message":"Очередь заполнена","request_id":"r1","retry_after":30}}"#.utf8)
        let e = MantosError.from(status: 503, data: body)
        XCTAssertEqual(e, .server(status: 503, code: "queue_full", message: "Очередь заполнена", requestId: "r1"))
        XCTAssertEqual(e.userMessage, "Очередь заполнена")
        XCTAssertFalse(e.isRetryable)
    }

    func testGenericServerErrorDoesNotLeakBody() {
        let e = MantosError.from(status: 500, data: Data("Traceback (most recent call last): /home/mantosagent/secret.py".utf8))
        XCTAssertFalse(e.userMessage.contains("Traceback"))
        XCTAssertFalse(e.userMessage.contains("/home"))
        XCTAssertTrue(e.isRetryable)
    }

    func testUnreachableMessageHasNoTechDetails() {
        XCTAssertEqual(MantosError.unreachable("NSURLErrorDomain -1009 at 10.0.0.1").userMessage,
                       "Нет подключения к серверу Mantos.")
    }

    func testBackoffGrowsAndCaps() {
        let p = ReconnectPolicy()
        XCTAssertEqual(p.delay(attempt: 0, random: 0), 1)
        XCTAssertEqual(p.delay(attempt: 1, random: 0), 2)
        XCTAssertEqual(p.delay(attempt: 2, random: 0), 4)
        XCTAssertEqual(p.delay(attempt: 5, random: 0), 30)
        XCTAssertEqual(p.delay(attempt: 99, random: 0), 30)
        XCTAssertEqual(p.delay(attempt: 3, random: 0.999), 8 * 1.25, accuracy: 0.01)
        XCTAssertEqual(p.delay(attempt: -5, random: 0), 1)
    }

    func testConnectionStatus() {
        let health = try! MantosJSON.makeDecoder().decode(Health.self, from: Data(healthJSON.utf8))
        XCTAssertTrue(ConnectionStatus.evaluate(.success(health)).isOnline)
        XCTAssertTrue(ConnectionStatus.evaluate(.success(health)).allows(.work))
        XCTAssertEqual(ConnectionStatus.evaluate(.failure(MantosError.unauthorized)), .unauthorized)
        XCTAssertEqual(ConnectionStatus.evaluate(.failure(MantosError.notConfigured)), .notConfigured)
        XCTAssertFalse(ConnectionStatus.evaluate(.failure(MantosError.unreachable("x"))).isOnline)
        XCTAssertEqual(ConnectionStatus.evaluate(.failure(MantosError.unreachable("x"))).title, "Нет подключения к серверу Mantos")
        var down = health; down.status = "down"
        XCTAssertFalse(ConnectionStatus.evaluate(.success(down)).isOnline)
        var noModel = health; noModel.model.available = false
        XCTAssertEqual(ConnectionStatus.evaluate(.success(noModel)).title, "Модель недоступна")
        XCTAssertFalse(ConnectionStatus.evaluate(.success(noModel)).modelAvailable)
    }
}

final class ModelDecodingTests: XCTestCase {
    func testHealthAndDates() throws {
        let h = try MantosJSON.makeDecoder().decode(Health.self, from: Data(healthJSON.utf8))
        XCTAssertEqual(h.model.name, "qwen3.6:35b-coding")
        XCTAssertEqual(h.limits?.maxFileBytes, 26_214_400)
        XCTAssertNotNil(h.serverTime)
        XCTAssertTrue(h.has(.stats))
    }

    func testJobDecodingWithFractionalAndPlainDates() throws {
        let j = try MantosJSON.makeDecoder().decode(Job.self, from: Data(jobJSON.utf8))
        XCTAssertEqual(j.status, .running)
        XCTAssertNotNil(j.startedAt)
        XCTAssertEqual(j.stats?.tests?.passed, 3)
        XCTAssertEqual(j.lastSeq, 7)
        XCTAssertNil(j.finishedAt)
    }

    func testUnknownEventTypeDoesNotBreakDecoding() throws {
        let e = try MantosJSON.makeDecoder().decode(JobEvent.self,
            from: Data(#"{"seq":3,"ts":"2026-12-06T10:00:00Z","type":"future_type","data":{"x":1,"snake_key":"v"}}"#.utf8))
        XCTAssertNil(e.kind)
        XCTAssertEqual(e.data["snake_key"]?.stringValue, "v")      // ключи payload не конвертируются
    }

    func testJobStatusHelpers() {
        XCTAssertTrue(JobStatus.succeeded.isTerminal)
        XCTAssertTrue(JobStatus.cancelled.isTerminal)
        XCTAssertFalse(JobStatus.stopping.isTerminal)
        XCTAssertTrue(JobStatus.queued.isStoppable)
        XCTAssertFalse(JobStatus.stopping.isStoppable)
    }

    func testChatRequestEncoding() throws {
        let r = ChatRequest(model: "m", messages: [ChatMessage(role: .user, content: "hi", fileIds: ["f1"]),
                                                   ChatMessage(role: .assistant, content: "yo", fileIds: [])],
                            stream: true, maxTokens: 100)
        let json = String(decoding: try MantosJSON.makeEncoder().encode(r), as: UTF8.self)
        XCTAssertTrue(json.contains("\"file_ids\":[\"f1\"]"))
        XCTAssertTrue(json.contains("\"max_tokens\":100"))
        XCTAssertFalse(json.contains("temperature"))
        XCTAssertEqual(json.components(separatedBy: "file_ids").count, 2)     // пустой список не отправляется
    }
}
