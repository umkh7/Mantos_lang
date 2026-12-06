import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct HTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?
    public var timeout: TimeInterval

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil, timeout: TimeInterval = 30) {
        self.method = method; self.url = url; self.headers = headers; self.body = body; self.timeout = timeout
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    /// Имена заголовков в нижнем регистре.
    public var headers: [String: String]
    public var body: Data
    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status; self.headers = headers; self.body = body
    }
}

public struct HTTPStreamResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: AsyncThrowingStream<Data, Error>
    public init(status: Int, headers: [String: String] = [:], body: AsyncThrowingStream<Data, Error>) {
        self.status = status; self.headers = headers; self.body = body
    }
}

/// Сетевой слой. В приложении — URLSession; в тестах — подставной.
public protocol HTTPTransport: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
    /// Возвращает заголовки сразу, тело — потоком кусков. Отмена итерации закрывает соединение.
    func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse
}

#if !canImport(FoundationNetworking)
/// Реализация на URLSession (iOS/macOS).
public final class URLSessionTransport: HTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init() {
        let cfg = URLSessionConfiguration.ephemeral          // без кук и дискового кэша
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForResource = 24 * 3600
        cfg.tlsMinimumSupportedProtocolVersion = .TLSv12
        session = URLSession(configuration: cfg)
    }

    private func urlRequest(_ r: HTTPRequest) -> URLRequest {
        var req = URLRequest(url: r.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: r.timeout)
        req.httpMethod = r.method
        req.httpBody = r.body
        for (k, v) in r.headers { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    private static func headers(_ resp: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in resp.allHeaderFields { out[String(describing: k).lowercased()] = String(describing: v) }
        return out
    }

    private static func map(_ error: Error) -> Error {
        if error is CancellationError { return MantosError.cancelled }
        if let e = error as? URLError {
            if e.code == .cancelled { return MantosError.cancelled }
            return MantosError.unreachable(e.localizedDescription)
        }
        return error
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        do {
            let (data, resp) = try await session.data(for: urlRequest(request))
            guard let http = resp as? HTTPURLResponse else { throw MantosError.invalidResponse("не HTTP-ответ") }
            return HTTPResponse(status: http.statusCode, headers: Self.headers(http), body: data)
        } catch {
            throw Self.map(error)
        }
    }

    public func stream(_ request: HTTPRequest) async throws -> HTTPStreamResponse {
        do {
            let (bytes, resp) = try await session.bytes(for: urlRequest(request))
            guard let http = resp as? HTTPURLResponse else { throw MantosError.invalidResponse("не HTTP-ответ") }
            let body = AsyncThrowingStream<Data, Error> { continuation in
                let task = Task {
                    do {
                        var buf = Data()
                        buf.reserveCapacity(4096)
                        for try await byte in bytes {
                            buf.append(byte)
                            if byte == 0x0A || buf.count >= 4096 {
                                continuation.yield(buf)
                                buf.removeAll(keepingCapacity: true)
                            }
                        }
                        if !buf.isEmpty { continuation.yield(buf) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: Self.map(error))
                    }
                }
                continuation.onTermination = { _ in task.cancel() }
            }
            return HTTPStreamResponse(status: http.statusCode, headers: Self.headers(http), body: body)
        } catch {
            throw Self.map(error)
        }
    }
}
#endif
