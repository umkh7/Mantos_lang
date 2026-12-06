import SwiftUI
import Network
import MantosKit

/// Общее состояние раздела Mantos: настройки, клиент, состояние подключения, локальные хранилища.
/// API-ключ живёт только в Keychain; в UserDefaults лежат лишь несекретные настройки.
@MainActor
final class MantosEnvironment: ObservableObject {
    static let keyAccount = "api-key"

    private enum Keys {
        static let baseURL = "mantos.baseURL"
        static let model = "mantos.model"
        static let system = "mantos.systemPrompt"
        static let temperature = "mantos.temperature"
        static let lastConversation = "mantos.lastConversation"
    }

    // Настройки (несекретные)
    @Published var baseURLText: String {
        didSet { defaults.set(baseURLText, forKey: Keys.baseURL) }
    }
    @Published var selectedModel: String {
        didSet { defaults.set(selectedModel, forKey: Keys.model) }
    }
    @Published var systemPrompt: String {
        didSet { defaults.set(systemPrompt, forKey: Keys.system) }
    }
    @Published var temperature: Double {
        didSet { defaults.set(temperature, forKey: Keys.temperature) }
    }

    // Состояние
    @Published private(set) var hasKey = false
    @Published private(set) var status: ConnectionStatus = .notConfigured
    @Published private(set) var client: MantosClient?
    @Published private(set) var models: [ModelInfo] = []
    @Published private(set) var workspaces: [Workspace] = []
    @Published var settingsMessage: String?

    let conversations: ConversationStore
    let jobCache: JobCache

    private let defaults = UserDefaults.standard
    private let secrets: SecretStore
    private let transport: HTTPTransport
    private var watcher: PathWatcher?
    private var lastPathSatisfied = true
    private var healthTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?

    init(secrets: SecretStore = KeychainSecretStore(), transport: HTTPTransport = URLSessionTransport()) {
        self.secrets = secrets
        self.transport = transport
        let base = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory).appendingPathComponent("Mantos", isDirectory: true)
        conversations = ConversationStore(directory: base.appendingPathComponent("chats", isDirectory: true))
        jobCache = JobCache(directory: base.appendingPathComponent("jobs", isDirectory: true))

        baseURLText = defaults.string(forKey: Keys.baseURL) ?? ""
        selectedModel = defaults.string(forKey: Keys.model) ?? ""
        systemPrompt = defaults.string(forKey: Keys.system) ?? ""
        temperature = defaults.object(forKey: Keys.temperature) as? Double ?? 0.2

        hasKey = ((try? secrets.read(Self.keyAccount)) ?? nil)?.isEmpty == false
        rebuildClient()

        watcher = PathWatcher { [weak self] ok in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if ok && !self.lastPathSatisfied { self.refreshHealth() }     // сеть вернулась
                self.lastPathSatisfied = ok
            }
        }
    }

    // MARK: Подключение

    var limits: Limits { status.health?.limits ?? Limits() }
    var maxPromptChars: Int { limits.maxPromptChars ?? 200_000 }
    var maxContextChars: Int { limits.maxContextChars ?? 120_000 }
    var canChat: Bool { status.allows(.chat) }
    var canWork: Bool { status.allows(.work) && (status.health?.work?.enabled ?? false) }
    var canStats: Bool { status.allows(.stats) }

    /// Пересобирает клиент после смены адреса/ключа.
    func rebuildClient() {
        healthTask?.cancel()
        guard hasKey, case .success(let url) = BaseURL.normalize(baseURLText) else {
            client = nil
            models = []
            workspaces = []
            status = .notConfigured
            return
        }
        let account = Self.keyAccount
        let store = secrets
        client = MantosClient(config: ConnectionConfig(baseURL: url), transport: transport,
                              apiKey: { ((try? store.read(account)) ?? nil) })
        refreshHealth()
    }

    func refreshHealth() {
        guard let client = client else { status = .notConfigured; return }
        healthTask?.cancel()
        if !status.isOnline { status = .checking }
        healthTask = Task { [weak self] in
            let result: Result<Health, Error>
            do { result = .success(try await client.health()) } catch { result = .failure(error) }
            if Task.isCancelled { return }
            guard let self = self else { return }
            self.status = ConnectionStatus.evaluate(result)
            if case .success(let h) = result { await self.loadAux(client: client, health: h) }
            else { self.models = []; self.workspaces = [] }
        }
    }

    private func loadAux(client: MantosClient, health: Health) async {
        if health.has(.chat), let list = try? await client.models() {
            models = list
            if selectedModel.isEmpty || !list.contains(where: { $0.id == selectedModel }) {
                selectedModel = list.first?.id ?? health.model.name
            }
        } else if selectedModel.isEmpty {
            selectedModel = health.model.name
        }
        if health.has(.work), health.work?.enabled == true, let ws = try? await client.workspaces() {
            workspaces = ws
        }
    }

    /// Пока открыт экран Mantos — раз в 30 с обновляем состояние.
    func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if Task.isCancelled { return }
                self?.refreshHealth()
            }
        }
    }

    func stopPolling() { pollTask?.cancel(); pollTask = nil }

    // MARK: Ключ и адрес (Keychain)

    enum KeyError: Error { case empty, invalid, keychain }

    /// Сохраняет ключ только в Keychain. При ошибке Keychain в другое место ключ НЕ пишется.
    func saveKey(_ raw: String) -> KeyError? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .empty }
        guard key.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 }) else { return .invalid }
        do {
            try secrets.write(key, account: Self.keyAccount)
        } catch {
            return .keychain
        }
        hasKey = true
        rebuildClient()
        return nil
    }

    func deleteKey() {
        try? secrets.remove(Self.keyAccount)
        hasKey = false
        rebuildClient()
    }

    func applyBaseURL() -> MantosError? {
        switch BaseURL.normalize(baseURLText) {
        case .failure(let e):
            return e
        case .success(let url):
            baseURLText = url.absoluteString
            rebuildClient()
            return nil
        }
    }

    var lastConversationID: UUID? {
        get { defaults.string(forKey: Keys.lastConversation).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Keys.lastConversation) }
    }
}


/// Следит за появлением/пропажей сети. Отдельный класс, чтобы корректно останавливать монитор.
final class PathWatcher {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping (Bool) -> Void) {
        monitor.pathUpdateHandler = { path in onChange(path.status == .satisfied) }
        monitor.start(queue: DispatchQueue(label: "mantos.path"))
    }

    deinit { monitor.cancel() }
}
