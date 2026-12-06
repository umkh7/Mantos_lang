import Foundation

public struct SSEEvent: Equatable, Sendable {
    public var id: String?
    public var event: String?
    public var data: String
    public var retry: Int?
    public init(id: String? = nil, event: String? = nil, data: String, retry: Int? = nil) {
        self.id = id; self.event = event; self.data = data; self.retry = retry
    }
}

/// Инкрементальный разборщик Server-Sent Events. Принимает куски байтов любого размера
/// (в том числе разрезающие строку или UTF-8-символ посередине), понимает LF, CRLF и CR.
public struct SSEParser: Sendable {
    private var buffer = Data()
    private var skipLeadingLF = false      // предыдущий кусок закончился на CR
    private var sawFirstBytes = false

    private var dataLines: [String] = []
    private var eventName: String?
    private var lastEventId: String?
    private var retryMs: Int?
    private var hasFields = false

    /// Последний полученный `id:` (для Last-Event-ID).
    public private(set) var lastID: String?

    public init() {}

    public mutating func feed(_ chunk: Data) -> [SSEEvent] {
        var out: [SSEEvent] = []
        var bytes = chunk
        if skipLeadingLF {
            if bytes.first == 0x0A { bytes = bytes.dropFirst() }
            skipLeadingLF = false
        }
        buffer.append(bytes)

        if !sawFirstBytes, buffer.count >= 3 {
            sawFirstBytes = true
            if buffer.starts(with: [0xEF, 0xBB, 0xBF]) { buffer.removeFirst(3) }   // BOM
        }

        while let (lineEnd, nextStart, endedWithCR) = nextLineBreak() {
            let lineData = buffer.subdata(in: buffer.startIndex..<lineEnd)
            buffer.removeSubrange(buffer.startIndex..<nextStart)
            if endedWithCR && buffer.isEmpty { skipLeadingLF = true }
            let line = String(decoding: lineData, as: UTF8.self)
            if let ev = process(line: line) { out.append(ev) }
        }
        return out
    }

    /// Вызывается, когда соединение закрылось: незавершённое событие не диспатчится (по спецификации).
    public mutating func reset() {
        buffer.removeAll(); dataLines.removeAll(); eventName = nil; retryMs = nil
        hasFields = false; skipLeadingLF = false
    }

    // Возвращает (конец строки, начало следующей, был ли CR).
    private func nextLineBreak() -> (Data.Index, Data.Index, Bool)? {
        var i = buffer.startIndex
        while i < buffer.endIndex {
            let b = buffer[i]
            if b == 0x0A { return (i, buffer.index(after: i), false) }
            if b == 0x0D {
                let n = buffer.index(after: i)
                if n < buffer.endIndex {
                    if buffer[n] == 0x0A { return (i, buffer.index(after: n), false) }
                    return (i, n, false)
                }
                return (i, n, true)       // CR в конце куска: LF может прийти в следующем
            }
            i = buffer.index(after: i)
        }
        return nil
    }

    private mutating func process(line: String) -> SSEEvent? {
        if line.isEmpty {
            defer { dataLines.removeAll(); eventName = nil; retryMs = nil; hasFields = false }
            guard hasFields, !dataLines.isEmpty || eventName != nil else { return nil }
            return SSEEvent(id: lastEventId, event: eventName, data: dataLines.joined(separator: "\n"), retry: retryMs)
        }
        if line.hasPrefix(":") { return nil }          // комментарий / ping

        let field: String
        var value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[line.startIndex..<colon])
            value = String(line[line.index(after: colon)...])
            if value.hasPrefix(" ") { value.removeFirst() }
        } else {
            field = line; value = ""
        }
        switch field {
        case "data": dataLines.append(value); hasFields = true
        case "event": eventName = value; hasFields = true
        case "id":
            if !value.contains("\0") { lastEventId = value; lastID = value }
            hasFields = true
        case "retry": if let v = Int(value) { retryMs = v }
        default: break
        }
        return nil
    }
}
