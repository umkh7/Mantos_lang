import SwiftUI
import MantosKit

// MARK: - Список заданий и очередь

@MainActor
final class WorkViewModel: ObservableObject {
    @Published private(set) var jobs: [Job] = []
    @Published private(set) var queue: QueueInfo?
    @Published private(set) var isLoading = false
    @Published private(set) var loadedFromServer = false
    @Published private(set) var errorText: String?

    private let env: MantosEnvironment
    private var pollTask: Task<Void, Never>?

    init(env: MantosEnvironment) { self.env = env }

    var active: [Job] { jobs.filter { !$0.status.isTerminal } }
    var finished: [Job] { jobs.filter { $0.status.isTerminal } }

    /// Сначала показываем сохранённое на устройстве (оно честно помечено как «не обновлено»),
    /// затем обновляем с сервера.
    func loadCached() async {
        if jobs.isEmpty { jobs = await env.jobCache.loadJobs() }
    }

    func refresh() async {
        guard let client = env.client else { errorText = MantosError.notConfigured.userMessage; return }
        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await client.listJobs(limit: 60)
            jobs = list.data.sorted { $0.createdAt > $1.createdAt }
            loadedFromServer = true
            errorText = nil
            try? await env.jobCache.saveJobs(jobs)
            await env.jobCache.prune(keeping: Set(jobs.map(\.id)))
            queue = try? await client.queue()
        } catch {
            loadedFromServer = false
            errorText = (error as? MantosError)?.userMessage ?? "Не удалось обновить список."
        }
    }

    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            await self?.loadCached()
            while !Task.isCancelled {
                await self?.refresh()
                let busy = !(self?.active.isEmpty ?? true)
                try? await Task.sleep(nanoseconds: busy ? 4_000_000_000 : 15_000_000_000)
            }
        }
    }

    func stopPolling() { pollTask?.cancel(); pollTask = nil }

    func cancel(_ job: Job) async {
        guard let client = env.client else { return }
        do {
            let updated = try await client.cancelJob(id: job.id)
            if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = updated }
        } catch {
            errorText = (error as? MantosError)?.userMessage ?? "Не удалось остановить задание."
        }
    }

    func upsert(_ job: Job) {
        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = job } else { jobs.insert(job, at: 0) }
    }
}

// MARK: - Создание задания

@MainActor
final class NewJobViewModel: ObservableObject {
    @Published var title = ""
    @Published var prompt = ""
    @Published var attachments: [PendingAttachment] = []
    @Published var workspaceID = ""
    @Published var testProfile = ""
    @Published private(set) var isSubmitting = false
    @Published var errorText: String?

    private let env: MantosEnvironment
    /// Один ключ идемпотентности на одну попытку создания: повтор после обрыва связи не создаст дубликат.
    private var idempotencyKey = UUID().uuidString
    private var uploadTasks: [UUID: Task<Void, Never>] = [:]

    init(env: MantosEnvironment) {
        self.env = env
        if let w = env.workspaces.first {
            workspaceID = w.id
            testProfile = w.defaultTestProfile ?? ""
        }
    }

    var workspace: Workspace? { env.workspaces.first { $0.id == workspaceID } }

    var canSubmit: Bool {
        let uploading = attachments.contains { if case .uploading = $0.state { return true } else { return false } }
        return !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmitting && !uploading
    }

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
                do {
                    let file = try await ChunkedUploader(client: client).upload(source, purpose: "work", limits: limits) { p in
                        Task { @MainActor [weak self] in self?.setState(id, .uploading(p.fraction)) }
                    }
                    self?.setState(id, .ready(fileId: file.id))
                } catch {
                    if Task.isCancelled { return }
                    self?.setState(id, .failed((error as? MantosError)?.userMessage ?? "Не удалось загрузить файл."))
                }
            }
        }
    }

    private func setState(_ id: UUID, _ s: PendingAttachment.State) {
        if let i = attachments.firstIndex(where: { $0.id == id }) { attachments[i].state = s }
    }

    func removeAttachment(_ id: UUID) {
        uploadTasks[id]?.cancel(); uploadTasks[id] = nil
        attachments.removeAll { $0.id == id }
    }

    /// Возвращает созданное задание или nil при ошибке (текст ошибки в `errorText`).
    func submit() async -> Job? {
        guard let client = env.client, env.status.isOnline else {
            errorText = "Нет подключения к серверу Mantos."
            return nil
        }
        guard env.canWork else { errorText = "Режим Work недоступен для этого ключа или выключен на сервере."; return nil }
        if attachments.contains(where: { if case .failed = $0.state { return true } else { return false } }) {
            errorText = "Уберите файлы, которые не удалось загрузить, или загрузите их заново."
            return nil
        }
        isSubmitting = true
        errorText = nil
        defer { isSubmitting = false }
        do {
            var create = JobCreate(title: title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : title,
                                   workspace: workspaceID.isEmpty ? nil : workspaceID,
                                   testProfile: testProfile.isEmpty ? nil : testProfile)
            create.fileIds = attachments.compactMap { if case .ready(let id) = $0.state { return id } else { return nil } }
            switch PromptPacker.pack(prompt, maxChars: env.maxPromptChars) {
            case .inline(let text):
                create.prompt = text
            case .file(let name, let data):
                let file = try await ChunkedUploader(client: client)
                    .upload(DataUploadSource(filename: name, data: data), purpose: "work")
                create.promptFileId = file.id
            }
            let job = try await client.createJob(create, idempotencyKey: idempotencyKey)
            idempotencyKey = UUID().uuidString          // следующая отправка — новое задание
            return job
        } catch {
            errorText = (error as? MantosError)?.userMessage ?? "Не удалось создать задание."
            return nil
        }
    }
}

// MARK: - Экран задания

@MainActor
final class JobDetailViewModel: ObservableObject {
    @Published private(set) var job: Job
    @Published private(set) var projection = JobProjection()
    @Published private(set) var followState: FollowState = .connecting
    @Published private(set) var changes: Changes?
    @Published private(set) var testRuns: [TestRun] = []
    @Published private(set) var notice: String?
    @Published var actionError: String?
    @Published private(set) var isStopping = false

    private enum Msg { case events([JobEvent]), state(FollowState) }

    private let env: MantosEnvironment
    private var followTask: Task<Void, Never>?
    private var consumeTask: Task<Void, Never>?
    private var pendingCache: [JobEvent] = []
    private var lastCacheFlush = Date.distantPast
    private var resultsLoadedFor: JobStatus?

    init(env: MantosEnvironment, job: Job) {
        self.env = env
        self.job = job
    }

    var status: JobStatus { projection.status ?? job.status }

    /// Запускает чтение: сначала кэш, затем дочитывание пропущенного, затем живой поток.
    func start() async {
        guard followTask == nil else { return }
        projection = JobProjection()
        let snap = await env.jobCache.loadEvents(jobID: job.id)
        if let snap = snap {
            projection.apply(snap.events)
            if snap.truncated { notice = "Самые старые строки журнала удалены на устройстве, чтобы не занимать место." }
        }
        let startAfter = snap?.lastSeq ?? 0
        await refreshJob()

        guard let client = env.client else {
            followState = .failed(.notConfigured)
            return
        }
        var continuation: AsyncStream<Msg>.Continuation!
        let stream = AsyncStream<Msg> { continuation = $0 }
        let cont = continuation!
        let follower = JobFollower(api: client, jobID: job.id, startAfter: startAfter,
                                   onEvents: { cont.yield(.events($0)) },
                                   onState: { cont.yield(.state($0)) })
        followTask = Task {
            await follower.run()
            cont.finish()
        }
        consumeTask = Task { [weak self] in
            for await msg in stream {
                guard let self = self else { return }
                switch msg {
                case .events(let evs): self.apply(evs)
                case .state(let s): await self.handle(s)
                }
            }
        }
    }

    /// Экран закрыт: перестаём читать. Само задание на сервере продолжает работать.
    func stop() {
        followTask?.cancel(); followTask = nil
        consumeTask?.cancel(); consumeTask = nil
        let pending = pendingCache
        pendingCache = []
        if !pending.isEmpty {
            let id = job.id, cache = env.jobCache
            Task { try? await cache.append(jobID: id, events: pending) }
        }
    }

    private func apply(_ events: [JobEvent]) {
        projection.apply(events)
        pendingCache.append(contentsOf: events)
        if Date().timeIntervalSince(lastCacheFlush) > 1 { flushCache() }
        if let st = projection.status { job.status = st }
        job.phase = projection.phase ?? job.phase
        job.queuePosition = projection.queuePosition
    }

    private func flushCache() {
        lastCacheFlush = Date()
        let pending = pendingCache
        pendingCache = []
        guard !pending.isEmpty else { return }
        let id = job.id, cache = env.jobCache
        Task { try? await cache.append(jobID: id, events: pending) }
    }

    private func handle(_ s: FollowState) async {
        followState = s
        switch s {
        case .finished:
            flushCache()
            await refreshJob()
            await loadResults(force: true)
        case .failed(.eventsExpired):
            notice = "Журнал этого задания уже удалён на сервере. Показываю итоги."
            await refreshJob()
            await loadResults(force: true)
        default:
            break
        }
    }

    func refreshJob() async {
        guard let client = env.client else { return }
        if let j = try? await client.job(id: job.id) { job = j; isStopping = j.status == .stopping }
    }

    /// Изменения файлов и результаты тестов (можно вызывать повторно).
    func loadResults(force: Bool = false) async {
        guard let client = env.client else { return }
        if !force, resultsLoadedFor == status, status.isTerminal { return }
        if let c = try? await client.changes(id: job.id) { changes = c }
        if let t = try? await client.tests(id: job.id) { testRuns = t }
        resultsLoadedFor = status
    }

    func diff(for path: String) async -> String? {
        if let f = changes?.files.first(where: { $0.path == path }), let d = f.diff, f.diffTruncated != true { return d }
        guard let client = env.client else { return nil }
        return try? await client.fileDiff(id: job.id, path: path)
    }

    func patchFileURL() async -> URL? {
        guard let client = env.client, let data = try? await client.patch(id: job.id) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mantos-\(job.id).patch")
        do { try data.write(to: url, options: .atomic); return url } catch { return nil }
    }

    /// Остановка задания на сервере (по явному нажатию пользователя).
    func cancelJob() async {
        guard let client = env.client else { return }
        isStopping = true
        do {
            job = try await client.cancelJob(id: job.id)
        } catch {
            isStopping = false
            actionError = (error as? MantosError)?.userMessage ?? "Не удалось остановить задание."
        }
    }

    var followDescription: String {
        switch followState {
        case .connecting: return "Подключаюсь…"
        case .streaming: return "Живое подключение"
        case .reconnecting(let attempt, let delay):
            return "Связь потеряна. Повтор через \(Int(delay.rounded(.up))) с (попытка \(attempt))"
        case .polling: return "Обновляю опросом (поток недоступен)"
        case .finished: return "Задание завершено"
        case .failed(let e): return e.userMessage
        }
    }
}
