import XCTest
@testable import MantosKit

final class EventLogTests: XCTestCase {
    func testDedupeAndOrder() {
        var log = EventLog()
        XCTAssertEqual(log.merge([event(2), event(1), event(3)]).applied.map(\.seq), [1, 2, 3])
        XCTAssertEqual(log.merge([event(2), event(3)]).applied.count, 0)
        XCTAssertEqual(log.lastSeq, 3)
    }

    func testGapDetectedAndNotApplied() {
        var log = EventLog(lastSeq: 10)
        let r = log.merge([event(13)])
        XCTAssertTrue(r.gap)
        XCTAssertTrue(r.applied.isEmpty)
        XCTAssertEqual(log.lastSeq, 10)
        XCTAssertEqual(log.merge([event(11), event(12), event(13)]).applied.count, 3)
    }

    func testProjection() {
        var p = JobProjection()
        p.apply([
            event(1, "status", .object(["status": .string("running")])),
            event(2, "phase", .object(["phase": .string("editing")])),
            event(3, "log", .object(["stream": .string("agent"), "text": .string("Editing a.py\n")])),
            event(4, "file_change", .object(["path": .string("a.py"), "change": .string("modified"),
                                             "additions": .int(3), "deletions": .int(1)])),
            event(5, "file_change", .object(["path": .string("a.py"), "change": .string("modified"),
                                             "additions": .int(5), "deletions": .int(2)])),
            event(6, "test_result", .object(["name": .string("t1"), "outcome": .string("failed"), "message": .string("boom")])),
            event(7, "test_summary", .object(["passed": .int(9), "failed": .int(1), "skipped": .int(0), "exit_code": .int(1)])),
            event(8, "future_event", .object([:])),
            event(9, "done", .object(["status": .string("failed"), "summary": .string("итог")]))
        ])
        XCTAssertEqual(p.status, .failed)
        XCTAssertTrue(p.isFinished)
        XCTAssertEqual(p.phase, "editing")
        XCTAssertEqual(p.files.count, 1)
        XCTAssertEqual(p.files[0].additions, 5)            // обновилось, а не задвоилось
        XCTAssertEqual(p.tests.first?.outcome, "failed")
        XCTAssertEqual(p.testSummaries.first?.failed, 1)
        XCTAssertEqual(p.logText, "Editing a.py\n")
        XCTAssertEqual(p.summary, "итог")
    }
}

/// Сценарный источник событий для JobFollower.
final class ScriptedSource: WorkEventSource, @unchecked Sendable {
    enum StreamStep { case events([JobEvent], thenEnd: Bool), fail(MantosError), cut([JobEvent]) }
    var streamSteps: [StreamStep] = []
    var pages: [@Sendable (Int) throws -> EventPage] = []
    let streamAfter = Recorder<Int>()
    let eventsAfter = Recorder<Int>()
    private var pageIndex = 0
    private var streamIndex = 0
    private let lock = NSLock()

    func jobEvents(id: String, after: Int, limit: Int) async throws -> EventPage {
        eventsAfter.add(after)
        lock.lock()
        let i = min(pageIndex, pages.count - 1); pageIndex += 1
        lock.unlock()
        return try pages[i](after)
    }

    func jobStream(id: String, after: Int) -> AsyncThrowingStream<JobStreamItem, Error> {
        streamAfter.add(after)
        lock.lock()
        let step = streamIndex < streamSteps.count ? streamSteps[streamIndex] : .fail(.unreachable("нет шагов"))
        streamIndex += 1
        lock.unlock()
        return AsyncThrowingStream { c in
            switch step {
            case .events(let evs, let end):
                evs.forEach { c.yield(.event($0)) }
                if end { c.yield(.end) }
                c.finish()
            case .cut(let evs):
                evs.forEach { c.yield(.event($0)) }
                c.finish()
            case .fail(let e):
                c.finish(throwing: e)
            }
        }
    }
}

func page(_ events: [JobEvent], status: JobStatus = .running, hasMore: Bool = false) -> EventPage {
    EventPage(data: events, lastSeq: events.last?.seq ?? 0, jobStatus: status, hasMore: hasMore)
}

final class JobFollowerTests: XCTestCase {
    func runFollower(_ src: ScriptedSource, startAfter: Int = 0, timeoutSteps: Int = 200)
        async -> (events: [JobEvent], states: [FollowState], delays: [TimeInterval]) {
        let events = Recorder<JobEvent>(), states = Recorder<FollowState>(), delays = Recorder<TimeInterval>()
        let f = JobFollower(api: src, jobID: "job_1", startAfter: startAfter,
                            sleep: { d in delays.add(d); await Task.yield() },
                            random: { 0 },
                            onEvents: { $0.forEach(events.add) }, onState: { states.add($0) })
        let task = Task { await f.run() }
        for _ in 0..<timeoutSteps {
            if let last = states.last, case .finished = last { break }
            if let last = states.last, case .failed = last { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        task.cancel()
        await task.value
        return (events.all, states.all, delays.all)
    }

    func testStreamsToDoneAndFinishes() async {
        let src = ScriptedSource()
        src.pages = [{ _ in page([]) }, { _ in page([event(1), event(2), event(3, "done", .object(["status": .string("succeeded")]))], status: .succeeded) }]
        src.streamSteps = [.events([event(1), event(2), event(3, "done", .object(["status": .string("succeeded")]))], thenEnd: true)]
        let r = await runFollower(src)
        XCTAssertEqual(r.events.map(\.seq), [1, 2, 3])
        XCTAssertEqual(r.states.last, .finished(.succeeded))
    }

    func testResumesFromLastSeqAfterDisconnectWithoutDuplicates() async {
        let src = ScriptedSource()
        // 1-й поток: события 1..3 и обрыв. 2-й: сервер заново шлёт 3 (дубликат) и 4, 5, затем end.
        src.pages = [
            { _ in page([]) },
            { after in XCTAssertEqual(after, 3); return page([event(4)], status: .running) },   // REST-досыл при переподключении
            { _ in page([event(4), event(5)], status: .succeeded) }
        ]
        src.streamSteps = [
            .cut([event(1), event(2), event(3)]),
            .events([event(3), event(4), event(5, "done", .object(["status": .string("succeeded")]))], thenEnd: true)
        ]
        let r = await runFollower(src)
        XCTAssertEqual(r.events.map(\.seq), [1, 2, 3, 4, 5], "ни пропусков, ни дублей")
        XCTAssertEqual(src.streamAfter.all.first, 0)
        XCTAssertEqual(src.streamAfter.all.dropFirst().first, 4, "поток возобновляется с последнего принятого seq")
        XCTAssertTrue(r.states.contains { if case .reconnecting = $0 { return true } else { return false } })
        XCTAssertEqual(r.states.last, .finished(.succeeded))
    }

    func testStartsFromSavedSeqAfterAppRestart() async {
        let src = ScriptedSource()
        src.pages = [{ after in XCTAssertEqual(after, 40); return page([event(41), event(42, "done", .object(["status": .string("failed")]))], status: .failed) }]
        let r = await runFollower(src, startAfter: 40)
        XCTAssertEqual(r.events.map(\.seq), [41, 42])
        XCTAssertEqual(r.states.last, .finished(.failed))
        XCTAssertTrue(src.streamAfter.all.isEmpty, "job уже завершён — поток не нужен")
    }

    func testBackoffDelaysGrow() async {
        let src = ScriptedSource()
        src.pages = [{ _ in page([]) }]
        src.streamSteps = [.fail(.unreachable("a")), .fail(.unreachable("b")), .fail(.unreachable("c"))]
        let r = await runFollower(src, timeoutSteps: 30)
        XCTAssertGreaterThanOrEqual(r.delays.count, 2)
        XCTAssertEqual(Array(r.delays.prefix(2)), [2, 4])          // attempt 1 → 2 с, attempt 2 → 4 с (джиттер = 0)
    }

    func testFallsBackToPollingWhenStreamKeepsFailing() async {
        let src = ScriptedSource()
        var n = 0
        let lock = NSLock()
        src.pages = [{ _ in
            lock.lock(); n += 1; let k = n; lock.unlock()
            if k < 8 { return page([], status: .running) }
            return page([event(1), event(2, "done", .object(["status": .string("succeeded")]))], status: .succeeded)
        }]
        src.streamSteps = [.fail(.unreachable("x")), .fail(.unreachable("x"))]
        let r = await runFollower(src, timeoutSteps: 300)
        XCTAssertTrue(r.states.contains(.polling), "должен перейти на опрос")
        XCTAssertEqual(r.events.map(\.seq), [1, 2])
        XCTAssertEqual(r.states.last, .finished(.succeeded))
    }

    func testGapTriggersCatchUpFromREST() async {
        let src = ScriptedSource()
        src.pages = [
            { _ in page([]) },
            { after in XCTAssertEqual(after, 1); return page([event(2), event(3)], status: .running) },
            { _ in page([event(4)], status: .succeeded) }
        ]
        src.streamSteps = [.events([event(1), event(4)], thenEnd: false),   // 2 и 3 потерялись
                           .events([event(4, "done", .object(["status": .string("succeeded")]))], thenEnd: true)]
        let r = await runFollower(src)
        XCTAssertEqual(r.events.map(\.seq), [1, 2, 3, 4])
    }

    func testUnauthorizedStopsWithoutRetry() async {
        let src = ScriptedSource()
        src.pages = [{ _ in throw MantosError.unauthorized }]
        let r = await runFollower(src, timeoutSteps: 30)
        XCTAssertEqual(r.states.last, .failed(.unauthorized))
        XCTAssertTrue(r.delays.isEmpty)
    }

    func testEventsExpiredIsFatal() async {
        let src = ScriptedSource()
        src.pages = [{ _ in throw MantosError.eventsExpired }]
        let r = await runFollower(src, startAfter: 5, timeoutSteps: 30)
        XCTAssertEqual(r.states.last, .failed(.eventsExpired))
    }

    func testCancellationStopsTheLoop() async {
        let src = ScriptedSource()
        src.pages = [{ _ in page([]) }]
        src.streamSteps = [.fail(.unreachable("x"))]
        let f = JobFollower(api: src, jobID: "j", sleep: { _ in try await Task.sleep(nanoseconds: 5_000_000_000) },
                            onEvents: { _ in }, onState: { _ in })
        let t = Task { await f.run() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        t.cancel()
        let finished = Recorder<Bool>()
        Task { await t.value; finished.add(true) }
        for _ in 0..<100 where finished.count == 0 { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(finished.count, 1, "run() должен завершиться после отмены")
    }
}

final class UploaderTests: XCTestCase {
    func makeServer(chunkSize: Int = 4, failOnceAtOffset: Int64? = nil, conflictOnce: Bool = false) -> (MockTransport, Recorder<String>) {
        let t = MockTransport()
        let received = Recorder<String>()
        var stored = Data()
        var failed = false, conflicted = false
        let lock = NSLock()
        t.sendHandler = { req in
            lock.lock(); defer { lock.unlock() }
            let path = req.url.path
            if req.method == "POST" && path.hasSuffix("/v1/uploads") {
                received.add("create:" + String(decoding: req.body ?? Data(), as: UTF8.self))
                return MockTransport.json(201, #"{"upload_id":"upl_1","chunk_size":\#(chunkSize),"offset":0}"#)
            }
            if req.method == "PUT" {
                let off = Int64(req.headers["Upload-Offset"] ?? "-1") ?? -1
                if let f = failOnceAtOffset, f == off, !failed { failed = true; throw MantosError.unreachable("обрыв") }
                if conflictOnce && !conflicted && off > 0 {
                    conflicted = true
                    return MockTransport.json(409, #"{"offset":\#(stored.count)}"#)
                }
                guard off == Int64(stored.count) else { return MockTransport.json(409, #"{"offset":\#(stored.count)}"#) }
                stored.append(req.body ?? Data())
                received.add("put:\(off)")
                return MockTransport.json(200, #"{"offset":\#(stored.count)}"#)
            }
            if req.method == "GET" && path.hasSuffix("/v1/uploads/upl_1") {
                return MockTransport.json(200, #"{"upload_id":"upl_1","offset":\#(stored.count)}"#)
            }
            if req.method == "POST" && path.hasSuffix("/complete") {
                received.add("complete:" + String(decoding: stored, as: UTF8.self))
                return MockTransport.json(201, #"{"id":"file_1","filename":"f.txt","bytes":\#(stored.count),"purpose":"work"}"#)
            }
            return MockTransport.json(404, #"{"error":{"code":"not_found","message":"x"}}"#)
        }
        return (t, received)
    }

    func testUploadsInChunksWithHashAndProgress() async throws {
        let (t, rec) = makeServer()
        let up = ChunkedUploader(client: makeClient(t), minChunkSize: 1, sleep: { _ in })
        let prog = Recorder<Double>()
        let file = try await up.upload(DataUploadSource(filename: "f.txt", data: Data("0123456789".utf8)), purpose: "work",
                                       progress: { prog.add($0.fraction) })
        XCTAssertEqual(file.id, "file_1")
        XCTAssertTrue(rec.all.contains("complete:0123456789"))
        XCTAssertEqual(rec.all.filter { $0.hasPrefix("put:") }, ["put:0", "put:4", "put:8"])
        XCTAssertEqual(prog.last, 1.0)
        let create = try XCTUnwrap(rec.all.first)
        XCTAssertTrue(create.contains(SHA256Hasher.hash(Data("0123456789".utf8))))
    }

    func testResumesAfterNetworkDrop() async throws {
        let (t, rec) = makeServer(failOnceAtOffset: 4)
        let up = ChunkedUploader(client: makeClient(t), minChunkSize: 1, sleep: { _ in })
        _ = try await up.upload(DataUploadSource(filename: "f.txt", data: Data("0123456789".utf8)), purpose: "work")
        XCTAssertTrue(rec.all.contains("complete:0123456789"), "данные собраны полностью без дыр и дублей")
    }

    func testServerOffsetConflictIsHonoured() async throws {
        let (t, rec) = makeServer(conflictOnce: true)
        let up = ChunkedUploader(client: makeClient(t), minChunkSize: 1, sleep: { _ in })
        _ = try await up.upload(DataUploadSource(filename: "f.txt", data: Data("0123456789".utf8)), purpose: "work")
        XCTAssertTrue(rec.all.contains("complete:0123456789"))
    }

    func testRejectsOversizedFileBeforeAnyRequest() async {
        let (t, _) = makeServer()
        let up = ChunkedUploader(client: makeClient(t), minChunkSize: 1, sleep: { _ in })
        do {
            _ = try await up.upload(DataUploadSource(filename: "big.bin", data: Data(count: 100)), purpose: "chat",
                                    limits: Limits(maxFileBytes: 10))
            XCTFail()
        } catch { if case .payloadTooLarge = error as? MantosError ?? .cancelled {} else { XCTFail("\(error)") } }
        XCTAssertEqual(t.requests.count, 0)
    }

    func testGivesUpAfterRepeatedFailures() async {
        let t = MockTransport()
        t.sendHandler = { req in
            if req.method == "POST" { return MockTransport.json(201, #"{"upload_id":"u","chunk_size":4,"offset":0}"#) }
            throw MantosError.unreachable("offline")
        }
        let up = ChunkedUploader(client: makeClient(t), maxAttempts: 3, minChunkSize: 1, sleep: { _ in })
        do { _ = try await up.upload(DataUploadSource(filename: "f", data: Data("abcdefgh".utf8)), purpose: "work"); XCTFail() }
        catch { XCTAssertEqual(error as? MantosError, .unreachable("offline")) }
    }

    func testFileSourceReadsInPartsAndHashesStreaming() throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("a.bin")
        let data = Data((0..<300_000).map { UInt8($0 % 253) })
        try data.write(to: url)
        let src = try FileUploadSource(url: url)
        XCTAssertEqual(src.size, 300_000)
        XCTAssertEqual(try src.read(offset: 299_990, length: 100).count, 10)
        XCTAssertEqual(try ChunkedUploader.sha256(of: src, block: 70_001), SHA256Hasher.hash(data))
    }
}
