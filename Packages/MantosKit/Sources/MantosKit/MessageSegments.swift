import Foundation

/// Разбор ответа модели на части для отображения: обычный текст, блоки кода ```…``` и «рассуждения»
/// <think>…</think>. Работает и на недописанном (стримящемся) тексте: незакрытый блок помечается `isOpen`.
public enum MessageSegment: Equatable, Sendable {
    case text(String)
    case code(language: String?, body: String, isOpen: Bool)
    case think(String, isOpen: Bool)
}

public enum MessageSegments {
    public static func parse(_ input: String) -> [MessageSegment] {
        var out: [MessageSegment] = []
        var rest = Substring(input)

        func appendText(_ s: Substring) {
            let t = String(s).trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            if !t.trimmingCharacters(in: .whitespaces).isEmpty { out.append(.text(t)) }
        }

        while !rest.isEmpty {
            let fence = rest.range(of: "```")
            let think = rest.range(of: "<think>")
            let next: (range: Range<Substring.Index>, isFence: Bool)?
            switch (fence, think) {
            case (nil, nil): next = nil
            case (let f?, nil): next = (f, true)
            case (nil, let t?): next = (t, false)
            case (let f?, let t?): next = f.lowerBound < t.lowerBound ? (f, true) : (t, false)
            }
            guard let marker = next else { appendText(rest); break }

            appendText(rest[rest.startIndex..<marker.range.lowerBound])
            let after = rest[marker.range.upperBound...]

            if marker.isFence {
                // первая строка после ``` — язык
                var language: String?
                var bodyStart = after.startIndex
                if let nl = after.firstIndex(of: "\n") {
                    let lang = after[after.startIndex..<nl].trimmingCharacters(in: .whitespaces)
                    language = lang.isEmpty ? nil : lang
                    bodyStart = after.index(after: nl)
                } else {
                    // нет перевода строки: блок только что открыт ("```py" ещё печатается)
                    let lang = String(after).trimmingCharacters(in: .whitespaces)
                    out.append(.code(language: lang.isEmpty ? nil : lang, body: "", isOpen: true))
                    rest = ""
                    break
                }
                let body = after[bodyStart...]
                if let close = body.range(of: "```") {
                    var code = String(body[body.startIndex..<close.lowerBound])
                    if code.hasSuffix("\n") { code.removeLast() }
                    out.append(.code(language: language, body: code, isOpen: false))
                    rest = body[close.upperBound...]
                } else {
                    out.append(.code(language: language, body: String(body), isOpen: true))
                    rest = ""
                }
            } else {
                if let close = after.range(of: "</think>") {
                    let inner = String(after[after.startIndex..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    out.append(.think(inner, isOpen: false))
                    rest = after[close.upperBound...]
                } else {
                    out.append(.think(String(after).trimmingCharacters(in: .whitespacesAndNewlines), isOpen: true))
                    rest = ""
                }
            }
        }
        return out
    }
}
