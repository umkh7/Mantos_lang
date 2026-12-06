import Foundation

/// Проверка и нормализация пользовательского Base URL.
public enum BaseURL {
    /// Только HTTPS. Для разработки можно явно разрешить http на loopback (в релизе — выключено).
    public static func normalize(_ raw: String, allowInsecureLoopback: Bool = false) -> Result<URL, MantosError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.invalidBaseURL("адрес пустой")) }
        guard let comps = URLComponents(string: trimmed), let host = comps.host, !host.isEmpty else {
            return .failure(.invalidBaseURL("не похоже на адрес (пример: https://mantos.example.com/api)"))
        }
        let scheme = (comps.scheme ?? "").lowercased()
        if scheme != "https" {
            let loopback = ["localhost", "127.0.0.1", "::1"].contains(host.lowercased())
            if !(scheme == "http" && loopback && allowInsecureLoopback) {
                return .failure(.invalidBaseURL("нужен безопасный адрес https://"))
            }
        }
        if comps.user != nil || comps.password != nil {
            return .failure(.invalidBaseURL("логин и пароль в адресе не поддерживаются"))
        }
        if comps.query != nil || comps.fragment != nil {
            return .failure(.invalidBaseURL("уберите ? и # из адреса"))
        }
        var out = comps
        out.scheme = scheme
        var path = out.path
        while path.hasSuffix("/") { path.removeLast() }
        out.path = path
        guard let url = out.url else { return .failure(.invalidBaseURL("не удалось разобрать адрес")) }
        return .success(url)
    }
}

/// Настройки подключения. Ключ сюда не попадает — он хранится в Keychain и отдаётся провайдером.
public struct ConnectionConfig: Sendable {
    public var baseURL: URL
    public var requestTimeout: TimeInterval
    public init(baseURL: URL, requestTimeout: TimeInterval = 30) {
        self.baseURL = baseURL
        self.requestTimeout = requestTimeout
    }
}

/// Хранилище секретов. В приложении — Keychain; в тестах — память.
public protocol SecretStore: Sendable {
    func read(_ account: String) throws -> String?
    func write(_ value: String, account: String) throws
    func remove(_ account: String) throws
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private var items: [String: String] = [:]
    private let lock = NSLock()
    public init() {}
    public func read(_ account: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return items[account] }
    public func write(_ value: String, account: String) throws { lock.lock(); items[account] = value; lock.unlock() }
    public func remove(_ account: String) throws { lock.lock(); items[account] = nil; lock.unlock() }
}

#if canImport(Security)
import Security

/// Keychain: только на этом устройстве, недоступен до первой разблокировки после перезагрузки,
/// не синхронизируется с iCloud.
public struct KeychainSecretStore: SecretStore {
    public struct KeychainError: Error, Equatable { public let status: Int32 }

    private let service: String
    public init(service: String = "com.umkh7.codex.mantos") { self.service = service }

    private func baseQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
    }

    public func read(_ account: String) throws -> String? {
        var q = baseQuery(account)
        q[kSecReturnData as String] = kCFBooleanTrue
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw KeychainError(status: status) }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        let status = SecItemUpdate(baseQuery(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        var add = baseQuery(account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainError(status: addStatus) }
    }

    public func remove(_ account: String) throws {
        let status = SecItemDelete(baseQuery(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}
#endif
