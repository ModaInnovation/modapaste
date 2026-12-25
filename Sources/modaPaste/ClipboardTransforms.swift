import Foundation
import ModaAppCore

enum ClipboardTransformKind: String, CaseIterable, Identifiable, Sendable {
    case formatJSON, stripANSI, redactSecrets
    var id: Self { self }
    var title: String {
        switch self {
        case .formatJSON: tr("格式化 JSON", "Format JSON")
        case .stripANSI: tr("去除 ANSI 转义", "Strip ANSI")
        case .redactSecrets: tr("脱敏并粘贴", "Redact & Paste")
        }
    }
    var symbol: String {
        switch self {
        case .formatJSON: "curlybraces"
        case .stripANSI: "terminal"
        case .redactSecrets: "shield.lefthalf.filled"
        }
    }
    var shortcutDisplay: String {
        switch self {
        case .formatJSON: "⇧⌘J"
        case .stripANSI: "⇧⌘A"
        case .redactSecrets: "⇧⌘R"
        }
    }
}

enum ClipboardTransformError: Error, Equatable, Sendable {
    case invalidJSON, unsupportedItemKind
}

struct ClipboardTransformOutcome: Equatable, Sendable {
    let text: String
    let detailCount: Int
}

enum ClipboardTransforms {
    private static let ansiRegex = try! NSRegularExpression(
        pattern: #"\u001B\[[0-?]*+[ -/]*+[@-~]|\u009B[0-?]*+[ -/]*+[@-~]|\u001B\][^\u0007\u001B\u009C]*+(?:\u0007|\u001B\\|\u009C)|\u009D[^\u0007\u001B\u009C\u009D]*+(?:\u0007|\u001B\\|\u009C)|\u001B[PX^_][^\u001B\u009C]*+(?:\u001B\\|\u009C)|\u001B[()][A-Za-z0-9]|\u001B[@-Z\\-_]"#
    )

    static func looksLikeJSON(_ text: String) -> Bool {
        let t = stripBOM(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return (t.hasPrefix("{") && t.hasSuffix("}")) || (t.hasPrefix("[") && t.hasSuffix("]"))
    }

    static func prettyPrintJSON(_ text: String) -> Result<String, ClipboardTransformError> {
        let t = stripBOM(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard looksLikeJSON(t), let data = t.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(obj),
              let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let string = String(data: out, encoding: .utf8) else { return .failure(.invalidJSON) }
        return .success(string)
    }

    static func containsANSI(_ text: String) -> Bool {
        guard text.contains("\u{001B}") || text.contains("\u{009B}") || text.contains("\u{009D}") else { return false }
        return ansiRegex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
    }

    static func stripANSI(_ text: String) -> String { stripANSICounting(text).text }

    static func stripANSICounting(_ text: String) -> (text: String, removedCount: Int) {
        guard text.contains("\u{001B}") || text.contains("\u{009B}") || text.contains("\u{009D}") else { return (text, 0) }
        let mutable = NSMutableString(string: text)
        let count = ansiRegex.replaceMatches(in: mutable, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: "")
        return (mutable as String, count)
    }

    static func redactSecrets(_ text: String) -> (text: String, redactedCount: Int) {
        (ModaSecretRedactor.redact(text), ModaSecretRedactor.matches(in: text).count)
    }

    static func apply(_ transform: ClipboardTransformKind, to item: PasteItem) -> Result<ClipboardTransformOutcome, ClipboardTransformError> {
        guard item.kind == .text || item.kind == .link || item.kind == .color else { return .failure(.unsupportedItemKind) }
        switch transform {
        case .formatJSON: return prettyPrintJSON(item.text).map { ClipboardTransformOutcome(text: $0, detailCount: 0) }
        case .stripANSI: let r = stripANSICounting(item.text); return .success(.init(text: r.text, detailCount: r.removedCount))
        case .redactSecrets: let r = redactSecrets(item.text); return .success(.init(text: r.text, detailCount: r.redactedCount))
        }
    }

    private static func stripBOM(_ text: String) -> String {
        text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }
}
