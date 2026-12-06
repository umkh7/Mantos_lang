import XCTest
@testable import MantosKit

final class ClientRequestTests: XCTestCase {
    func testHealthRequestShapeAndAuth() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(200, healthJSON) }
        let h = try await makeClient(t).health()
        XCTAssertEqual(h.status, "ok")
        let r = try XCTUnwrap(t.requests.last)
        XCTAssertEqual(r.method, "GET")
        XCTAssertEqual(r.url.absoluteString, "https://mantos.example.com/api/v1/health")
        XCTAssertEqual(r.headers["Authorization"], "Bearer test-key-123")
        XCTAssertNotNil(r.headers["X-Request-ID"])
        // ключ никогда не попадает в URL
        XCTAssertFalse(r.url.absoluteString.contains("test-key-123"))
    }

    func testNoKeyMeansNotConfiguredAndNoNetworkCall() async {
        let t = MockTransport()
        for key in [nil, ""] as [String?] {
            do { _ = try await makeClient(t, key: key).health(); XCTFail("нужна ошибка") }
            catch { XCTAssertEqual(error as? MantosError, .notConfigured) }
        }
        XCTAssertEqual(t.requests.count, 0)
    }

    func testHTTPErrorsMapped() async {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(401, #"{"error":{"code":"unauthorized","message":"x"}}"#) }
        do { _ = try await makeClient(t).stats(); XCTFail() }
        catch { XCTAssertEqual(error as? MantosError, .unauthorized) }
    }

    func testGarbageResponseIsInvalidResponse() async {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(200, "<html>proxy error</html>") }
        do { _ = try await makeClient(t).health(); XCTFail() }
        catch { if case .invalidResponse = error as? MantosError ?? .cancelled {} else { XCTFail("\(error)") } }
    }

    func testPathAndQueryEncoding() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(200, "x") }
        let c = makeClient(t)
        _ = try? await c.fileDiff(id: "job/../1 2", path: "src/a b&c+d.swift")
        let u = try XCTUnwrap(t.requests.last).url.absoluteString
        XCTAssertEqual(u, "https://mantos.example.com/api/v1/work/jobs/job%2F..%2F1%202/diff?path=src%2Fa%20b%26c%2Bd.swift")
    }

    func testBaseURLPathPrefixPreserved() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(200, #"{"running":1,"queued":2}"#) }
        let q = try await makeClient(t, base: "https://x.example.com/mantos/api/").queue()
        XCTAssertEqual(q.queued, 2)
        XCTAssertEqual(t.requests.last?.url.absoluteString, "https://x.example.com/mantos/api/v1/work/queue")
    }

    func testListJobsQuery() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(200, #"{"data":[\#(jobJSON)],"next_cursor":null}"#) }
        let list = try await makeClient(t).listJobs(status: [.queued, .running], limit: 10,
                                                    updatedAfter: Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertEqual(list.data.count, 1)
        let u = try XCTUnwrap(t.requests.last).url.absoluteString
        XCTAssertTrue(u.contains("limit=10"))
        XCTAssertTrue(u.contains("status=queued%2Crunning"))
        XCTAssertTrue(u.contains("updated_after=2026-"))
    }

    func testCreateJobSendsIdempotencyKeyAndBody() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(202, jobJSON) }
        let job = try await makeClient(t).createJob(JobCreate(title: "T", prompt: "do it", fileIds: ["f1"],
                                                              workspace: "default", testProfile: "unit"),
                                                    idempotencyKey: "idem-1")
        XCTAssertEqual(job.id, "job_1")
        let r = try XCTUnwrap(t.requests.last)
        XCTAssertEqual(r.method, "POST")
        XCTAssertEqual(r.headers["Idempotency-Key"], "idem-1")
        XCTAssertEqual(r.headers["Content-Type"], "application/json")
        let body = String(decoding: r.body ?? Data(), as: UTF8.self)
        XCTAssertTrue(body.contains("\"test_profile\":\"unit\""))
        XCTAssertTrue(body.contains("\"file_ids\":[\"f1\"]"))
        XCTAssertFalse(body.contains("prompt_file_id"))
    }

    func testCancelJob() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(202, jobJSON.replacingOccurrences(of: "\"running\"", with: "\"stopping\"")) }
        let job = try await makeClient(t).cancelJob(id: "job_1")
        XCTAssertEqual(job.status, .stopping)
        XCTAssertEqual(t.requests.last?.method, "POST")
        XCTAssertTrue(t.requests.last?.url.path.hasSuffix("/v1/work/jobs/job_1/cancel") ?? false)
    }

    func testChatNonStreaming() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(200, #"{"id":"c1","choices":[{"index":0,"message":{"role":"assistant","content":"привет"},"finish_reason":"stop"}]}"#) }
        let r = try await makeClient(t).chat(ChatRequest(model: "m", messages: [ChatMessage(role: .user, content: "hi")], stream: true))
        XCTAssertEqual(r.choices.first?.message?.content, "привет")
        XCTAssertTrue(String(decoding: t.requests.last?.body ?? Data(), as: UTF8.self).contains("\"stream\":false"))
    }
}

final class ChatStreamTests: XCTestCase {
    func collect(_ s: AsyncThrowingStream<ChatStreamEvent, Error>) async throws -> [ChatStreamEvent] {
        var out: [ChatStreamEvent] = []
        for try await e in s { out.append(e) }
        return out
    }

    let req = ChatRequest(model: "m", messages: [ChatMessage(role: .user, content: "hi")])

    func chunk(_ content: String?, finish: String? = nil) -> String {
        let c = content.map { "\"content\":\"\($0)\"" } ?? ""
        let f = finish.map { "\"\($0)\"" } ?? "null"
        return "data: {\"id\":\"1\",\"choices\":[{\"index\":0,\"delta\":{\(c)},\"finish_reason\":\(f)}]}\n\n"
    }

    func testDeltasArriveInOrderEvenWhenChunksSplitMidEvent() async throws {
        let t = MockTransport()
        let full = chunk("Прив") + chunk("ет") + chunk(nil, finish: "stop") + "data: [DONE]\n\n"
        let bytes = Array(full.utf8)
        t.streamHandler = { _ in
            HTTPStreamResponse(status: 200, body: AsyncThrowingStream { c in
                var i = 0
                while i < bytes.count { c.yield(Data(bytes[i..<min(i + 7, bytes.count)])); i += 7 }
                c.finish()
            })
        }
        let ev = try await collect(makeClient(t).chatStream(req))
        XCTAssertEqual(ev.prefix(2).map { if case .delta(let s) = $0 { return s } else { return "?" } }, ["Прив", "ет"])
        if case .finished(let reason, _) = ev.last! { XCTAssertEqual(reason, "stop") } else { XCTFail() }
        let r = try XCTUnwrap(t.requests.last)
        XCTAssertEqual(r.headers["Accept"], "text/event-stream")
        XCTAssertTrue(String(decoding: r.body ?? Data(), as: UTF8.self).contains("\"stream\":true"))
    }

    func testStreamCutBeforeDoneIsAnErrorNotACompleteAnswer() async {
        let t = MockTransport()
        t.streamHandler = { _ in MockTransport.sse([self.chunk("частично")]) }
        do { _ = try await collect(makeClient(t).chatStream(req)); XCTFail("ожидали ошибку обрыва") }
        catch { if case .unreachable = error as? MantosError ?? .cancelled {} else { XCTFail("\(error)") } }
    }

    func testNetworkErrorMidStreamPropagates() async {
        let t = MockTransport()
        t.streamHandler = { _ in MockTransport.sse([self.chunk("a")], failWith: MantosError.unreachable("reset")) }
        do { _ = try await collect(makeClient(t).chatStream(req)); XCTFail() }
        catch { XCTAssertEqual(error as? MantosError, .unreachable("reset")) }
    }

    func testErrorEventFromServer() async {
        let t = MockTransport()
        t.streamHandler = { _ in MockTransport.sse([self.chunk("a"),
            "event: error\ndata: {\"error\":{\"code\":\"model_unavailable\",\"message\":\"Модель выгружена\"}}\n\n"]) }
        do { _ = try await collect(makeClient(t).chatStream(req)); XCTFail() }
        catch { XCTAssertEqual((error as? MantosError)?.userMessage, "Модель выгружена") }
    }

    func testHTTPErrorBeforeStream() async {
        let t = MockTransport()
        t.streamHandler = { _ in
            HTTPStreamResponse(status: 401, body: AsyncThrowingStream { c in
                c.yield(Data(#"{"error":{"code":"unauthorized","message":"no"}}"#.utf8)); c.finish() })
        }
        do { _ = try await collect(makeClient(t).chatStream(req)); XCTFail() }
        catch { XCTAssertEqual(error as? MantosError, .unauthorized) }
    }

    /// «Стоп» в приложении = отмена задачи, читающей поток. Соединение с сервером должно закрыться.
    func testCancellingTheReaderClosesTheConnection() async throws {
        let t = MockTransport()
        let closed = Recorder<Bool>()
        let gotFirst = Recorder<String>()
        t.streamHandler = { _ in
            HTTPStreamResponse(status: 200, body: AsyncThrowingStream { c in
                c.yield(Data(self.chunk("первый").utf8))
                c.onTermination = { _ in closed.add(true) }
            })
        }
        let stream = makeClient(t).chatStream(req)
        let reader = Task {
            do { for try await e in stream { if case .delta(let s) = e { gotFirst.add(s) } } } catch {}
        }
        for _ in 0..<100 where gotFirst.count == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(gotFirst.all, ["первый"])
        reader.cancel()                                   // пользователь нажал «Стоп»
        for _ in 0..<100 where closed.count == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(closed.count, 1, "соединение с сервером должно быть закрыто")
    }

    func testNoKeyFailsBeforeAnyRequest() async {
        let t = MockTransport()
        do { _ = try await collect(makeClient(t, key: nil).chatStream(req)); XCTFail() }
        catch { XCTAssertEqual(error as? MantosError, .notConfigured) }
        XCTAssertEqual(t.requests.count, 0)
    }
}

final class JobStreamClientTests: XCTestCase {
    func testStreamParsesEventsAndEnd() async throws {
        let t = MockTransport()
        t.streamHandler = { _ in MockTransport.sse([
            #"id: 5"# + "\n" + #"event: log"# + "\n" + #"data: {"seq":5,"ts":"2026-12-06T10:00:00Z","type":"log","data":{"stream":"stdout","text":"a\n"}}"# + "\n\n",
            ": ping\n\n",
            "id: 6\nevent: done\ndata: {\"seq\":6,\"type\":\"done\",\"data\":{\"status\":\"succeeded\"}}\n\n",
            "event: end\ndata: {}\n\n"]) }
        var items: [JobStreamItem] = []
        for try await i in makeClient(t).jobStream(id: "job_1", after: 4) { items.append(i) }
        XCTAssertEqual(items.count, 3)
        if case .event(let e) = items[0] { XCTAssertEqual(e.seq, 5); XCTAssertEqual(e.data["text"]?.stringValue, "a\n") } else { XCTFail() }
        XCTAssertEqual(items.last, .end)
        let r = try XCTUnwrap(t.requests.last)
        XCTAssertEqual(r.headers["Last-Event-ID"], "4")
        XCTAssertTrue(r.url.absoluteString.hasSuffix("/stream?after=4"))
    }

    func testEventsPage() async throws {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(200, #"{"data":[{"seq":1,"ts":"2026-12-06T10:00:00Z","type":"status","data":{"status":"running"}}],"last_seq":1,"job_status":"running","has_more":false}"#) }
        let p = try await makeClient(t).jobEvents(id: "job_1", after: 0, limit: 50)
        XCTAssertEqual(p.lastSeq, 1)
        XCTAssertEqual(p.jobStatus, .running)
        XCTAssertTrue(t.requests.last!.url.absoluteString.contains("after=0&limit=50"))
    }

    func test410MapsToEventsExpired() async {
        let t = MockTransport()
        t.sendHandler = { _ in MockTransport.json(410, #"{"error":{"code":"events_expired","message":"old"}}"#) }
        do { _ = try await makeClient(t).jobEvents(id: "j", after: 1); XCTFail() }
        catch { XCTAssertEqual(error as? MantosError, .eventsExpired) }
    }
}
