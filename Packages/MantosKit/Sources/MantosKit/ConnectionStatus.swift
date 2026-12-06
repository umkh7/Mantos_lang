import Foundation

/// Состояние подключения к серверу — всегда отражает реальный ответ сервера, без «заглушек».
public enum ConnectionStatus: Equatable, Sendable {
    case notConfigured
    case checking
    case unreachable(String)
    case unauthorized
    case serverError(String)
    case online(Health)

    public static func evaluate(_ result: Result<Health, Error>) -> ConnectionStatus {
        switch result {
        case .success(let h):
            if h.status == "down" { return .serverError("Сервер сообщает о сбое.") }
            return .online(h)
        case .failure(let e):
            guard let m = e as? MantosError else { return .unreachable(e.localizedDescription) }
            switch m {
            case .notConfigured, .invalidBaseURL: return .notConfigured
            case .unauthorized: return .unauthorized
            case .unreachable(let why): return .unreachable(why)
            case .cancelled: return .checking
            default: return .serverError(m.userMessage)
            }
        }
    }

    public var health: Health? { if case .online(let h) = self { return h }; return nil }
    public var isOnline: Bool { health != nil }

    public func allows(_ scope: Scope) -> Bool { health?.has(scope) ?? false }

    /// Модель можно использовать прямо сейчас.
    public var modelAvailable: Bool { health?.model.available ?? false }

    public var title: String {
        switch self {
        case .notConfigured: return "Сервер не настроен"
        case .checking: return "Проверяю подключение…"
        case .unreachable: return "Нет подключения к серверу Mantos"
        case .unauthorized: return "Ключ не принят"
        case .serverError: return "Сервер Mantos недоступен"
        case .online(let h):
            if h.status == "degraded" { return "Сервер работает с ограничениями" }
            return h.model.available ? "Подключено" : "Модель недоступна"
        }
    }

    public var detail: String? {
        switch self {
        case .notConfigured: return "Откройте «Настройки» и укажите адрес сервера и API-ключ."
        case .unreachable(let why): return why
        case .unauthorized: return "Проверьте API-ключ в настройках."
        case .serverError(let m): return m
        default: return nil
        }
    }
}
