import Foundation

/// Источник данных для загрузки: файл на диске (читается кусками, без загрузки целиком в память) или память.
public protocol UploadSource: Sendable {
    var filename: String { get }
    var size: Int64 { get }
    func read(offset: Int64, length: Int) throws -> Data
}

public struct DataUploadSource: UploadSource {
    public let filename: String
    private let data: Data
    public var size: Int64 { Int64(data.count) }
    public init(filename: String, data: Data) { self.filename = filename; self.data = data }
    public func read(offset: Int64, length: Int) throws -> Data {
        let start = Int(min(offset, Int64(data.count)))
        let end = min(start + length, data.count)
        return data.subdata(in: start..<end)
    }
}

public struct FileUploadSource: UploadSource {
    public let url: URL
    public let filename: String
    public let size: Int64
    public init(url: URL, filename: String? = nil) throws {
        self.url = url
        self.filename = filename ?? url.lastPathComponent
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        self.size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }
    public func read(offset: Int64, length: Int) throws -> Data {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        return try h.read(upToCount: length) ?? Data()
    }
}

/// Возобновляемая загрузка порциями: переживает обрывы связи (продолжает с смещения сервера).
public final class ChunkedUploader: @unchecked Sendable {
    public struct Progress: Equatable, Sendable {
        public var sent: Int64
        public var total: Int64
        public var fraction: Double { total == 0 ? 1 : Double(sent) / Double(total) }
    }

    private let client: MantosClient
    private let maxAttempts: Int
    private let minChunk: Int
    private let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(client: MantosClient, maxAttempts: Int = 6, minChunkSize: Int = 64 * 1024,
                sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }) {
        self.client = client; self.maxAttempts = maxAttempts; self.minChunk = max(1, minChunkSize); self.sleep = sleep
    }

    /// Хэш считается потоково — файл целиком в память не читается.
    public static func sha256(of source: UploadSource, block: Int = 1 << 20) throws -> String {
        var hasher = SHA256Hasher()
        var off: Int64 = 0
        while off < source.size {
            let d = try source.read(offset: off, length: block)
            if d.isEmpty { break }
            hasher.update(d); off += Int64(d.count)
        }
        return hasher.finalize()
    }

    public func upload(_ source: UploadSource, purpose: String, limits: Limits? = nil,
                       progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws -> FileObject {
        if let max = limits?.maxFileBytes, source.size > max {
            throw MantosError.payloadTooLarge("Файл «\(source.filename)» больше допустимого размера на сервере.")
        }
        let hash = try Self.sha256(of: source)
        let up = try await client.createUpload(UploadCreate(filename: source.filename, bytes: source.size,
                                                            purpose: purpose, sha256: hash))
        let chunk = max(minChunk, min(up.chunkSize ?? (1 << 20), 8 << 20))
        var offset = up.offset
        var failures = 0
        progress(Progress(sent: offset, total: source.size))

        while offset < source.size {
            try Task.checkCancellation()
            let data = try source.read(offset: offset, length: chunk)
            if data.isEmpty { break }
            do {
                switch try await client.putChunk(uploadId: up.uploadId, offset: offset, data: data) {
                case .accepted(let newOffset):
                    offset = newOffset; failures = 0
                case .conflict(let serverOffset):
                    offset = serverOffset          // сервер уже принял больше/меньше — продолжаем с его смещения
                }
                progress(Progress(sent: offset, total: source.size))
            } catch let e as MantosError {
                guard e.isRetryable, failures + 1 < maxAttempts else { throw e }
                failures += 1
                try await sleep(min(30, pow(2, Double(failures - 1))))
                // после обрыва спрашиваем у сервера, сколько он реально получил
                if let st = try? await client.upload(id: up.uploadId) { offset = st.offset }
            }
        }
        return try await client.completeUpload(id: up.uploadId)
    }
}
