import SwiftUI
import MantosKit

struct PendingAttachment: Identifiable, Equatable {
    enum State: Equatable { case uploading(Double), ready(fileId: String), failed(String) }
    let id = UUID()
    var name: String
    var bytes: Int64
    var state: State
}

@MainActor
final class ChatViewModel: ObservableObject {
    @Published var conversation: Conversation
    @Published var input = ""
    @Published var attachments: [PendingAttachment] = []
    @Published private(set) var isStreaming = false
    @Published private(set) var statusLine: String?
    @Published var errorText: String?
    /// Увеличивается при каждом изменении текста — по нему экран прокручивается вниз.
    @Published private(set) var scrollTick = 0

    private let env: MantosEnvironment
    private var streamTask: Task<Void, Never>?
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]

    init(env: MantosEnvironment, conversation: Conversation = Conversation()) {
        self.env = env
        self.conversation = conversation
    }

    var canSend: Bool {
        let hasText = !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let uploading = attachments.contains { if case .uploading = $0.state { return true } else { return false } }
        return hasText && !isStreaming && !uploading
    }

    // MARK: Диалоги

    func open(_ id: UUID) async {
        if let c = try? await env.conversations.load(id) {
            stop()
            conversation = c
            attachments = []
            errorText = nil
            env.lastConversationID = id
            scrollTick += 1
        }
    }

    func startNew() {
        stop()
        conversation = Conversation(model: env.selectedModel.isEmpty ? nil : env.selectedModel)
        input = ""
        attachments = []
        errorText = nil
    }

    private func persist() {
        let snapshot = conversation
        Task { try? await env.conversations.save(snapshot) }
    }

    private func persistNow() async {
        try? await env.conversations.save(conversation)
        env.lastConversationID = conversation.id
    }

    // MARK: Вложения

    func addFiles(_ urls: [URL]) {
        guard let client = env.client else { errorText = MantosError.notConfigured.userMessage; return }
        let limits = env.limits
        if let maxFiles = limits.maxFilesPerRequest, attachments.count + urls.count > maxFiles {
            errorText = "Можно прикрепить не больше \(maxFiles) файлов."
            return
        }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            guard let source = try? FileUploadSource(url: url) else {
                if scoped { url.stopAccessingSecurityScopedResource() }
                errorText = "Не удалось прочитать файл «\(url.lastPathComponent)»."
                continue
            }
            let item = PendingAttachment(name: source.filename, bytes: source.size, state: .uploading(0))
            let id = item.id
            attachments.append(item)
            uploadTasks[id] = Task { [weak self] in
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let uploader = ChunkedUploader(client: client)
                do {
                    let file = try await uploader.upload(source, purpose: "chat", limits: limits) { p in
                        Task { @MainActor [weak self] in self?.setState(id, .uploading(p.fraction)) }
                    }
                    self?.setState(id, .ready(fileId: file.id))
                } catch {
                    if Task.isCancelled { return }
                    let msg = (error as? MantosError)?.userMessage ?? "Не удалось загрузить файл."
                    self?.setState(id, .failed(msg))
                }
            }
        }
    }

    private func setState(_ id: UUID, _ s: PendingAttachment.State) {
        if let i = attachments.firstIndex(where: { $0.id == id }) { attachments[i].state = s }
    }

    func removeAttachment(_ id: UUID) {
        uploadTasks[id]?.cancel()
        uploadTasks[id] = nil
        attachments.removeAll { $0.id == id }
    }

    // MARK: Отправка

    func send() {
        guard canSend else { return }
        guard env.client != nil, env.status.isOnline else {
            errorText = "Нет подключения к серверу Mantos."
            return
        }
        guard env.canChat else { errorText = "У этого ключа нет доступа к чату."; return }
        guard env.status.modelAvailable else { errorText = "Модель сейчас недоступна на сервере."; return }

        let text = input
        let readyFiles: [StoredAttachment] = attachments.compactMap {
            if case .ready(let id) = $0.state { return StoredAttachment(name: $0.name, bytes: $0.bytes, fileId: id) }
            return nil
        }
        let user = StoredMessage(role: .user, content: text, attachments: readyFiles)
        input = ""
        attachments = []
        errorText = nil
        if conversation.messages.isEmpty { conversation.title = Conversation.makeTitle(from: text) }
        if conversation.model == nil { conversation.model = env.selectedModel }
        conversation.messages.append(user)
        runAssistant(for: user)
    }

    /// Повторить ответ на последнее сообщение пользователя (после ошибки/обрыва/по желанию).
    func regenerate() {
        guard !isStreaming else { return }
        guard let lastUserIdx = conversation.messages.lastIndex(where: { $0.role == .user }) else { return }
        conversation.messages.removeSubrange((lastUserIdx + 1)...)
        let user = conversation.messages[lastUserIdx]
        runAssistant(for: user, alreadyInHistory: true)
    }

    private func runAssistant(for user: StoredMessage, alreadyInHistory: Bool = false) {
        guard let client = env.client else { return }
        let assistant = StoredMessage(role: .assistant, content: "", state: .streaming)
        conversation.messages.append(assistant)
        let assistantID = assistant.id
        isStreaming = true
        statusLine = nil
        persist()
        scrollTick += 1

        let model = conversation.model ?? env.selectedModel
        let system = env.systemPrompt
        let temperature = env.temperature
        let maxPrompt = env.maxPromptChars
        let maxContext = env.maxContextChars
        let history = Array(conversation.messages.dropLast(2))

        streamTask = Task { [weak self] in
            var buffer = ""
            var lastFlush = Date.distantPast
            var lastSave = Date()
            var finishedNormally = false
            do {
                // Очень длинный текст отправляем файлом, чтобы не упереться в лимит запроса.
                var content = user.content
                var fileIds = user.attachments.compactMap(\.fileId)
                if case .file(let name, let data) = PromptPacker.pack(user.content, maxChars: maxPrompt) {
                    self?.statusLine = "Загружаю длинный текст…"
                    let file = try await ChunkedUploader(client: client)
                        .upload(DataUploadSource(filename: name, data: data), purpose: "chat")
                    fileIds.append(file.id)
                    content = "Полный текст запроса — во вложенном файле \(name)."
                    self?.statusLine = nil
                }
                let newUser = ChatMessage(role: .user, content: content, fileIds: fileIds)
                let messages = ContextBuilder.build(system: system, history: history, newUser: newUser,
                                                    maxChars: maxContext)
                let request = ChatRequest(model: model, messages: messages, stream: true, temperature: temperature)

                for try await event in client.chatStream(request) {
                    switch event {
                    case .delta(let text):
                        buffer += text
                        if Date().timeIntervalSince(lastFlush) > 0.05 {
                            self?.append(buffer, to: assistantID); buffer = ""; lastFlush = Date()
                        }
                        if Date().timeIntervalSince(lastSave) > 2 { self?.persist(); lastSave = Date() }
                    case .finished:
                        finishedNormally = true
                    }
                }
                if !buffer.isEmpty { self?.append(buffer, to: assistantID); buffer = "" }
                self?.finish(assistantID, state: finishedNormally ? .complete : .interrupted, error: nil)
            } catch {
                if !buffer.isEmpty { self?.append(buffer, to: assistantID); buffer = "" }
                if Task.isCancelled || (error as? MantosError) == .cancelled {
                    self?.finish(assistantID, state: .interrupted, error: nil)          // «Стоп»
                } else {
                    let message = (error as? MantosError)?.userMessage ?? "Не удалось получить ответ."
                    self?.finish(assistantID, state: .failed, error: message)
                }
            }
        }
    }

    private func append(_ text: String, to id: UUID) {
        guard let i = conversation.messages.firstIndex(where: { $0.id == id }) else { return }
        conversation.messages[i].content += text
        scrollTick += 1
    }

    private func finish(_ id: UUID, state: MessageState, error: String?) {
        guard let i = conversation.messages.firstIndex(where: { $0.id == id }) else { return }
        var st = state
        // Ошибка после частично полученного текста — это «прервано», а не «ошибка»: текст не теряем.
        if st == .failed, !conversation.messages[i].content.isEmpty { st = .interrupted }
        conversation.messages[i].state = st
        conversation.messages[i].errorText = error
        isStreaming = false
        statusLine = nil
        streamTask = nil
        if let error = error { errorText = error }
        Task { await persistNow() }
    }

    /// «Стоп»: отменяет задачу — соединение с сервером закрывается, генерация прерывается.
    func stop() {
        streamTask?.cancel()
    }

    func deleteCurrent() async {
        stop()
        try? await env.conversations.delete(conversation.id)
        startNew()
    }
}
