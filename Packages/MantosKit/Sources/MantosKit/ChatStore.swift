import Foundation

// MARK: - Модели локальной истории

public struct StoredAttachment: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var bytes: Int64
    /// id файла на сервере (после успешной загрузки).
    public var fileId: String?
    public init(id: UUID = UUID(), name: String, bytes: Int64, fileId: String? = nil) {
        self.id = id; self.name = name; self.bytes = bytes; self.fileId = fileId
    }
}

public enum MessageState: String, Codable, Sendable {
    case complete
    case streaming        // идёт генерация (если приложение убито — при загрузке станет `interrupted`)
    case interrupted      // поток оборван / остановлен пользователем, текст сохранён частично
    case failed           // ошибка, текст может быть пустым
}

public struct StoredMessage: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var role: ChatRole
    public var content: String
    public var createdAt: Date
    public var state: MessageState
    public var errorText: String?
    public var attachments: [StoredAttachment]

    public init(id: UUID = UUID(), role: ChatRole, content: String, createdAt: Date = Date(),
                state: MessageState = .complete, errorText: String? = nil, attachments: [StoredAttachment] = []) {
        self.id = id; self.role = role; self.content = content; self.createdAt = createdAt
        self.state = state; self.errorText = errorText; self.attachments = attachments
    }
}

public struct Conversation: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var model: String?
    public var systemPrompt: String?
    public var messages: [StoredMessage]

    public init(id: UUID = UUID(), title: String = "Новый чат", createdAt: Date = Date(), updatedAt: Date = Date(),
                model: String? = nil, systemPrompt: String? = nil, messages: [StoredMessage] = []) {
        self.id = id; self.title = title; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.model = model; self.systemPrompt = systemPrompt; self.messages = messages
    }

    /// Название по первому сообщению пользователя.
    public static func makeTitle(from text: String) -> String {
        let oneLine = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let trimmed = oneLine.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "Новый чат" }
        return trimmed.count > 48 ? String(trimmed.prefix(48)) + "…" : trimmed
    }
}

public struct ConversationSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var title: String
    public var updatedAt: Date
    public var preview: String
    public var messageCount: Int
}

// MARK: - Хранилище (файл на диалог + индекс)

public actor ConversationStore {
    private let dir: URL
    private let fm = FileManager.default
    private var index: [ConversationSummary]?

    private let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .millisecondsSince1970; e.outputFormatting = [.sortedKeys]; return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .millisecondsSince1970; return d
    }()

    public init(directory: URL) {
        self.dir = directory
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func fileURL(_ id: UUID) -> URL { dir.appendingPathComponent("\(id.uuidString).json") }
    private var indexURL: URL { dir.appendingPathComponent("index.json") }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: [.atomic])
        #endif
    }

    private static func summary(of c: Conversation) -> ConversationSummary {
        let last = c.messages.last(where: { !$0.content.isEmpty })?.content ?? ""
        let preview = String(last.prefix(120)).replacingOccurrences(of: "\n", with: " ")
        return ConversationSummary(id: c.id, title: c.title, updatedAt: c.updatedAt,
                                   preview: preview, messageCount: c.messages.count)
    }

    public func list() -> [ConversationSummary] {
        if let idx = index { return idx.sorted { $0.updatedAt > $1.updatedAt } }
        if let data = try? Data(contentsOf: indexURL), let idx = try? decoder.decode([ConversationSummary].self, from: data) {
            index = idx
            return idx.sorted { $0.updatedAt > $1.updatedAt }
        }
        return rebuildIndex()
    }

    /// Индекс повреждён/отсутствует — восстанавливаем по файлам диалогов.
    @discardableResult
    public func rebuildIndex() -> [ConversationSummary] {
        var result: [ConversationSummary] = []
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "json" && f.lastPathComponent != "index.json" {
            if let data = try? Data(contentsOf: f), let c = try? decoder.decode(Conversation.self, from: data) {
                result.append(Self.summary(of: c))
            }
        }
        index = result
        persistIndex()
        return result.sorted { $0.updatedAt > $1.updatedAt }
    }

    private func persistIndex() {
        guard let idx = index, let data = try? encoder.encode(idx) else { return }
        try? write(data, to: indexURL)
    }

    /// Сообщения со статусом `streaming` (приложение убили посреди ответа) становятся `interrupted`.
    public func load(_ id: UUID) throws -> Conversation? {
        guard let data = try? Data(contentsOf: fileURL(id)) else { return nil }
        var c = try decoder.decode(Conversation.self, from: data)
        for i in c.messages.indices where c.messages[i].state == .streaming { c.messages[i].state = .interrupted }
        return c
    }

    public func save(_ conversation: Conversation) throws {
        var c = conversation
        c.updatedAt = max(c.updatedAt, c.messages.last?.createdAt ?? c.updatedAt)
        try write(try encoder.encode(c), to: fileURL(c.id))
        var idx = index ?? list()
        idx.removeAll { $0.id == c.id }
        idx.append(Self.summary(of: c))
        index = idx
        persistIndex()
    }

    public func delete(_ id: UUID) throws {
        if fm.fileExists(atPath: fileURL(id).path) { try fm.removeItem(at: fileURL(id)) }
        var idx = index ?? list()
        idx.removeAll { $0.id == id }
        index = idx
        persistIndex()
    }

    public func deleteAll() throws {
        for s in list() { try delete(s.id) }
    }

    public func rename(_ id: UUID, to title: String) throws {
        guard var c = try load(id) else { return }
        c.title = title
        try save(c)
    }

    /// Поиск по названиям и тексту сообщений.
    public func search(_ query: String) -> [ConversationSummary] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return list() }
        return list().filter { s in
            if s.title.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil { return true }
            guard let c = try? load(s.id) else { return false }
            return c.messages.contains { $0.content.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}

// MARK: - Сборка контекста и большие промпты

public enum ContextBuilder {
    /// Формирует `messages` для запроса: system всегда остаётся, затем самые свежие сообщения,
    /// пока помещаются в бюджет символов. Новое сообщение пользователя включается всегда.
    public static func build(system: String?, history: [StoredMessage], newUser: ChatMessage,
                             maxChars: Int) -> [ChatMessage] {
        var result: [ChatMessage] = []
        var used = newUser.content.count
        if let s = system?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            result.append(ChatMessage(role: .system, content: s))
            used += s.count
        }
        var picked: [ChatMessage] = []
        for m in history.reversed() {
            if m.state == .failed && m.content.isEmpty { continue }
            if m.content.isEmpty && m.attachments.isEmpty { continue }
            if m.role == .system { continue }
            let cost = m.content.count
            if used + cost > maxChars { break }
            used += cost
            picked.append(ChatMessage(role: m.role, content: m.content,
                                      fileIds: m.attachments.compactMap(\.fileId)))
        }
        result.append(contentsOf: picked.reversed())
        result.append(newUser)
        return result
    }
}

public enum PromptPacker {
    public enum Packed: Equatable, Sendable {
        case inline(String)
        /// Слишком длинный текст: его нужно загрузить файлом.
        case file(name: String, data: Data)
    }

    public static func pack(_ text: String, maxChars: Int, fileName: String = "prompt.txt") -> Packed {
        text.count > maxChars ? .file(name: fileName, data: Data(text.utf8)) : .inline(text)
    }
}
