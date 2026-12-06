import XCTest
@testable import MantosKit

final class ConversationStoreTests: XCTestCase {
    func testSaveLoadListDelete() async throws {
        let store = ConversationStore(directory: tempDir())
        var c = Conversation(title: "Один", messages: [StoredMessage(role: .user, content: "Привет")])
        try await store.save(c)
        c.messages.append(StoredMessage(role: .assistant, content: "Здравствуйте"))
        try await store.save(c)

        let loaded = try await store.load(c.id)
        XCTAssertEqual(loaded?.messages.count, 2)
        XCTAssertEqual(loaded?.messages.last?.content, "Здравствуйте")
        let list = await store.list()
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.preview, "Здравствуйте")
        XCTAssertEqual(list.first?.messageCount, 2)

        try await store.delete(c.id)
        let after = await store.list()
        XCTAssertTrue(after.isEmpty)
        let gone = try await store.load(c.id)
        XCTAssertNil(gone)
    }

    func testPersistsAcrossInstances() async throws {
        let dir = tempDir()
        let id: UUID
        do {
            let s = ConversationStore(directory: dir)
            let c = Conversation(title: "Persist", messages: [StoredMessage(role: .user, content: "keep me")])
            id = c.id
            try await s.save(c)
        }
        let s2 = ConversationStore(directory: dir)
        let list = await s2.list()
        XCTAssertEqual(list.map(\.id), [id])
        let c = try await s2.load(id)
        XCTAssertEqual(c?.messages.first?.content, "keep me")
    }

    func testStreamingMessageBecomesInterruptedAfterRelaunch() async throws {
        let dir = tempDir()
        let s = ConversationStore(directory: dir)
        let c = Conversation(messages: [StoredMessage(role: .user, content: "q"),
                                        StoredMessage(role: .assistant, content: "частичный отв", state: .streaming)])
        try await s.save(c)
        let loaded = try await ConversationStore(directory: dir).load(c.id)
        XCTAssertEqual(loaded?.messages.last?.state, .interrupted)
        XCTAssertEqual(loaded?.messages.last?.content, "частичный отв", "частичный текст не теряется")
    }

    func testCorruptIndexIsRebuilt() async throws {
        let dir = tempDir()
        let s = ConversationStore(directory: dir)
        let c = Conversation(title: "X", messages: [StoredMessage(role: .user, content: "a")])
        try await s.save(c)
        try Data("{ not json".utf8).write(to: dir.appendingPathComponent("index.json"))
        let list = await ConversationStore(directory: dir).list()
        XCTAssertEqual(list.map(\.id), [c.id])
    }

    func testCorruptConversationFileDoesNotCrashList() async throws {
        let dir = tempDir()
        let s = ConversationStore(directory: dir)
        let good = Conversation(title: "good", messages: [StoredMessage(role: .user, content: "a")])
        try await s.save(good)
        try Data("garbage".utf8).write(to: dir.appendingPathComponent("\(UUID().uuidString).json"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("index.json"))
        let list = await ConversationStore(directory: dir).list()
        XCTAssertEqual(list.map(\.id), [good.id])
    }

    func testSearchAndRenameAndOrdering() async throws {
        let s = ConversationStore(directory: tempDir())
        var a = Conversation(title: "Рецепты", updatedAt: Date(timeIntervalSince1970: 1000),
                             messages: [StoredMessage(role: .user, content: "как сварить борщ", createdAt: Date(timeIntervalSince1970: 1000))])
        var b = Conversation(title: "Код", updatedAt: Date(timeIntervalSince1970: 2000),
                             messages: [StoredMessage(role: .user, content: "swift actor", createdAt: Date(timeIntervalSince1970: 2000))])
        try await s.save(a); try await s.save(b)
        let ordered = await s.list()
        XCTAssertEqual(ordered.map(\.title), ["Код", "Рецепты"], "свежие сверху")
        let found = await s.search("БОРЩ")
        XCTAssertEqual(found.map(\.id), [a.id])
        try await s.rename(b.id, to: "Новое имя")
        b = try await s.load(b.id)!
        XCTAssertEqual(b.title, "Новое имя")
        a.title = "z"
        let none = await s.search("нетТакого")
        XCTAssertTrue(none.isEmpty)
    }

    func testTitleMaking() {
        XCTAssertEqual(Conversation.makeTitle(from: "  \n"), "Новый чат")
        XCTAssertEqual(Conversation.makeTitle(from: "строка 1\nстрока 2"), "строка 1")
        XCTAssertEqual(Conversation.makeTitle(from: String(repeating: "а", count: 100)).count, 49)
    }
}

final class ContextTests: XCTestCase {
    func msg(_ r: ChatRole, _ s: String, state: MessageState = .complete) -> StoredMessage {
        StoredMessage(role: r, content: s, state: state)
    }

    func testKeepsSystemAndNewestWithinBudget() {
        let history = [msg(.user, String(repeating: "a", count: 50)), msg(.assistant, String(repeating: "b", count: 50)),
                       msg(.user, String(repeating: "c", count: 50)), msg(.assistant, String(repeating: "d", count: 50))]
        let out = ContextBuilder.build(system: "SYS", history: history,
                                       newUser: ChatMessage(role: .user, content: "NEW"), maxChars: 130)
        XCTAssertEqual(out.first?.role, .system)
        XCTAssertEqual(out.last?.content, "NEW")
        let mids = out.dropFirst().dropLast().map(\.content.first)
        XCTAssertEqual(mids, ["c", "d"], "остались самые свежие, порядок сохранён")
    }

    func testNewMessageAlwaysIncludedEvenIfHuge() {
        let out = ContextBuilder.build(system: nil, history: [msg(.user, "old")],
                                       newUser: ChatMessage(role: .user, content: String(repeating: "x", count: 500)), maxChars: 10)
        XCTAssertEqual(out.count, 1)
    }

    func testSkipsEmptyFailedAndKeepsAttachmentsFileIds() {
        var withFile = msg(.user, "see file")
        withFile.attachments = [StoredAttachment(name: "a.txt", bytes: 1, fileId: "file_1"), StoredAttachment(name: "b", bytes: 1)]
        let out = ContextBuilder.build(system: nil, history: [msg(.assistant, "", state: .failed), withFile],
                                       newUser: ChatMessage(role: .user, content: "q"), maxChars: 1000)
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0].fileIds, ["file_1"])
    }

    func testPromptPacker() {
        XCTAssertEqual(PromptPacker.pack("short", maxChars: 10), .inline("short"))
        if case .file(let name, let data) = PromptPacker.pack(String(repeating: "я", count: 11), maxChars: 10) {
            XCTAssertEqual(name, "prompt.txt")
            XCTAssertEqual(String(decoding: data, as: UTF8.self).count, 11)
        } else { XCTFail() }
    }
}

final class JobCacheTests: XCTestCase {
    func testAppendDedupeAndReload() async throws {
        let dir = tempDir()
        let c = JobCache(directory: dir)
        try await c.append(jobID: "job/1", events: [event(1), event(2)])
        let snap = try await c.append(jobID: "job/1", events: [event(2), event(3)])
        XCTAssertEqual(snap.events.map(\.seq), [1, 2, 3])
        let reloaded = await JobCache(directory: dir).loadEvents(jobID: "job/1")
        XCTAssertEqual(reloaded?.lastSeq, 3)
    }

    func testTruncationKeepsNewestAndLastSeq() async throws {
        let c = JobCache(directory: tempDir(), maxEventsPerJob: 5)
        let snap = try await c.append(jobID: "j", events: (1...12).map { event($0) })
        XCTAssertEqual(snap.events.map(\.seq), [8, 9, 10, 11, 12])
        XCTAssertEqual(snap.lastSeq, 12)
        XCTAssertTrue(snap.truncated)
    }

    func testJobsSnapshotAndPrune() async throws {
        let dir = tempDir()
        let c = JobCache(directory: dir)
        let job = try MantosJSON.makeDecoder().decode(Job.self, from: Data(jobJSON.utf8))
        try await c.saveJobs([job])
        let loaded = await c.loadJobs()
        XCTAssertEqual(loaded.map(\.id), ["job_1"])
        try await c.append(jobID: "keep", events: [event(1)])
        try await c.append(jobID: "drop", events: [event(1)])
        await c.prune(keeping: ["keep"])
        let keep = await c.loadEvents(jobID: "keep")
        let drop = await c.loadEvents(jobID: "drop")
        XCTAssertNotNil(keep)
        XCTAssertNil(drop)
    }

    func testMissingOrCorruptFilesAreHandled() async throws {
        let dir = tempDir()
        let c = JobCache(directory: dir)
        let none = await c.loadEvents(jobID: "nope")
        XCTAssertNil(none)
        try Data("###".utf8).write(to: dir.appendingPathComponent("jobs.json"))
        let jobs = await c.loadJobs()
        XCTAssertTrue(jobs.isEmpty)
    }
}
