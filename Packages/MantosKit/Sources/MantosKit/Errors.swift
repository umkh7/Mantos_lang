import Foundation

/// Ошибка из тела ответа сервера: {"error": {...}}.
public struct ServerErrorBody: Codable, Equatable, Sendable {
    public struct Inner: Codable, Equatable, Sendable {
        public var code: String
        public var message: String
        public var requestId: String?
        public var retryAfter: Int?
        enum CodingKeys: String, CodingKey { case code, message, requestId = "request_id", retryAfter = "retry_after" }
    }
    public var error: Inner
}

public enum MantosError: Error, Equatable, Sendable {
    /// Не задан адрес сервера или ключ.
    case notConfigured
    /// Адрес не прошёл проверку (только HTTPS и т. д.).
    case invalidBaseURL(String)
    /// Нет сети / сервер не отвечает / TLS-сбой.
    case unreachable(String)
    /// 401.
    case unauthorized
    /// 403.
    case forbidden
    /// 404.
    case notFound
    /// 410: события job старше срока хранения.
    case eventsExpired
    /// 413.
    case payloadTooLarge(String)
    /// 429 / 503 и т. п., можно повторить позже.
    case rateLimited(retryAfter: Int?)
    /// Остальные ответы сервера с кодом/сообщением из контракта.
    case server(status: Int, code: String, message: String, requestId: String?)
    /// Ответ не соответствует контракту.
    case invalidResponse(String)
    /// Операция отменена пользователем.
    case cancelled

    /// Текст, который можно показать пользователю. Никаких внутренних деталей и ключей.
    public var userMessage: String {
        switch self {
        case .notConfigured: return "Не указан адрес сервера или API-ключ."
        case .invalidBaseURL(let why): return "Неверный адрес сервера: \(why)"
        case .unreachable: return "Нет подключения к серверу Mantos."
        case .unauthorized: return "Сервер не принял API-ключ."
        case .forbidden: return "У этого ключа нет доступа к выбранному разделу."
        case .notFound: return "Не найдено на сервере."
        case .eventsExpired: return "История событий уже удалена на сервере."
        case .payloadTooLarge(let m): return m.isEmpty ? "Слишком большой запрос или файл." : m
        case .rateLimited(let s):
            if let s = s { return "Сервер просит подождать \(s) с." }
            return "Сервер временно перегружен, попробуйте позже."
        case .server(_, _, let message, _): return message
        case .invalidResponse: return "Сервер вернул непонятный ответ."
        case .cancelled: return "Отменено."
        }
    }

    /// Имеет смысл повторить запрос автоматически.
    public var isRetryable: Bool {
        switch self {
        case .unreachable, .rateLimited: return true
        case .server(let status, let code, _, _):
            // «очередь полна» / «модель недоступна» — пользователь решает сам, автоповтор только мешает
            return status >= 500 && code != "queue_full" && code != "model_unavailable"
        default: return false
        }
    }

    /// Разбор ответа сервера с HTTP-статусом ≥ 400.
    public static func from(status: Int, data: Data, retryAfterHeader: String? = nil) -> MantosError {
        let body = try? JSONDecoder().decode(ServerErrorBody.self, from: data)
        let message = body?.error.message ?? ""
        let code = body?.error.code ?? "http_\(status)"
        let retry = body?.error.retryAfter ?? retryAfterHeader.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        switch status {
        case 401: return .unauthorized
        case 403: return .forbidden
        case 404: return .notFound
        case 410: return .eventsExpired
        case 413: return .payloadTooLarge(message)
        case 429: return .rateLimited(retryAfter: retry)
        case 503 where code == "queue_full" || code == "model_unavailable":
            return .server(status: status, code: code, message: message.isEmpty ? defaultMessage(code) : message,
                           requestId: body?.error.requestId)
        case 503: return .rateLimited(retryAfter: retry)
        default:
            return .server(status: status, code: code,
                           message: message.isEmpty ? "Ошибка сервера (\(status))." : message,
                           requestId: body?.error.requestId)
        }
    }

    private static func defaultMessage(_ code: String) -> String {
        switch code {
        case "queue_full": return "Очередь заданий переполнена."
        case "model_unavailable": return "Модель сейчас недоступна."
        default: return "Сервис временно недоступен."
        }
    }
}
