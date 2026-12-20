import AppKit
import CryptoKit
import Foundation

enum ClipboardClassifier {
    private static let allowedLinkSchemes: Set<String> = ["http", "https", "ftp", "mailto"]

    private static let hexColorRegex = try! NSRegularExpression(
        pattern: #"^#(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$"#
    )
    private static let rgbColorRegex = try! NSRegularExpression(
        pattern: #"^rgba?\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})(?:\s*,\s*(\d*\.?\d+))?\s*\)$"#,
        options: [.caseInsensitive]
    )
    private static let hslColorRegex = try! NSRegularExpression(
        pattern: #"^hsla?\(\s*(\d{1,3}(?:\.\d+)?)\s*,\s*(\d{1,3}(?:\.\d+)?)%\s*,\s*(\d{1,3}(?:\.\d+)?)%(?:\s*,\s*(\d*\.?\d+))?\s*\)$"#,
        options: [.caseInsensitive]
    )

    static func sha256Hex(kind: ClipboardKind, payload: Data) -> String {
        var hasher = SHA256()
        hasher.update(data: Data((kind.rawValue + "\0").utf8))
        hasher.update(data: payload)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sha256Hex(kind: ClipboardKind, text: String) -> String {
        sha256Hex(kind: kind, payload: Data(text.utf8))
    }

    static func sha256Hex(kind: ClipboardKind, filePaths: [String]) -> String {
        sha256Hex(kind: kind, payload: Data(filePaths.joined(separator: "\n").utf8))
    }

    static func classifyText(_ raw: String) -> (kind: ClipboardKind, colorHex: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (.text, nil)
        }
        if let hex = parseColorHex(trimmed) {
            return (.color, hex)
        }
        if isStrictLink(trimmed) {
            return (.link, nil)
        }
        return (.text, nil)
    }

    static func isStrictLink(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              allowedLinkSchemes.contains(scheme) else {
            return false
        }

        if scheme == "mailto" {
            let path = components.path.trimmingCharacters(in: .whitespacesAndNewlines)
            if let host = components.host, !host.isEmpty {
                return true
            }
            let parts = path.split(separator: "@", omittingEmptySubsequences: false)
            return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".")
        }

        guard let host = components.host, !host.isEmpty else {
            return false
        }
        return true
    }

    static func parseColorHex(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .newlines) == nil else {
            return nil
        }

        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)

        if hexColorRegex.firstMatch(in: trimmed, range: range) != nil {
            let digits = String(trimmed.dropFirst()).uppercased()
            switch digits.count {
            case 3:
                let expanded = digits.map { "\($0)\($0)" }.joined()
                return "#\(expanded)"
            case 6, 8:
                return "#\(digits)"
            default:
                return nil
            }
        }

        if let match = rgbColorRegex.firstMatch(in: trimmed, range: range),
           let r = intGroup(match, 1, in: trimmed),
           let g = intGroup(match, 2, in: trimmed),
           let b = intGroup(match, 3, in: trimmed),
           (0...255).contains(r), (0...255).contains(g), (0...255).contains(b) {
            if let alpha = doubleGroup(match, 4, in: trimmed) {
                guard (0...1).contains(alpha) else { return nil }
                if alpha < 1 {
                    let a = Int((alpha * 255).rounded())
                    return String(format: "#%02X%02X%02X%02X", r, g, b, a)
                }
            }
            return String(format: "#%02X%02X%02X", r, g, b)
        }

        if let match = hslColorRegex.firstMatch(in: trimmed, range: range),
           let h = doubleGroup(match, 1, in: trimmed),
           let s = doubleGroup(match, 2, in: trimmed),
           let l = doubleGroup(match, 3, in: trimmed),
           (0...360).contains(h), (0...100).contains(s), (0...100).contains(l) {
            let alpha = doubleGroup(match, 4, in: trimmed) ?? 1.0
            guard (0...1).contains(alpha) else { return nil }
            let (r, g, b) = hslToRGB(h: h, s: s / 100.0, l: l / 100.0)
            if alpha < 1 {
                let a = Int((alpha * 255).rounded())
                return String(format: "#%02X%02X%02X%02X", r, g, b, a)
            }
            return String(format: "#%02X%02X%02X", r, g, b)
        }

        return nil
    }

    struct ColorFormats: Equatable, Sendable {
        let hex: String
        let rgb: String
        let hsl: String
    }

    static func colorFormats(fromHex hex: String) -> ColorFormats? {
        guard let color = nsColor(fromHex: hex)?.usingColorSpace(.sRGB) else {
            return nil
        }
        let r = Int((color.redComponent * 255).rounded())
        let g = Int((color.greenComponent * 255).rounded())
        let b = Int((color.blueComponent * 255).rounded())
        let a = Double(color.alphaComponent)

        let rf = Double(r) / 255.0
        let gf = Double(g) / 255.0
        let bf = Double(b) / 255.0
        let maxC = max(rf, gf, bf)
        let minC = min(rf, gf, bf)
        let delta = maxC - minC
        let l = (maxC + minC) / 2.0
        var h = 0.0
        var s = 0.0
        if delta > 0.00001 {
            s = l > 0.5 ? delta / (2.0 - maxC - minC) : delta / (maxC + minC)
            if maxC == rf {
                h = ((gf - bf) / delta) + (gf < bf ? 6.0 : 0.0)
            } else if maxC == gf {
                h = ((bf - rf) / delta) + 2.0
            } else {
                h = ((rf - gf) / delta) + 4.0
            }
            h *= 60.0
        }
        let hInt = Int(h.rounded()) % 360
        let sInt = Int((s * 100.0).rounded())
        let lInt = Int((l * 100.0).rounded())

        let cleanHex = hex.uppercased().hasPrefix("#") ? hex.uppercased() : "#\(hex.uppercased())"
        if a < 0.999 {
            let alphaText = String(format: "%.2f", a)
            return ColorFormats(
                hex: cleanHex,
                rgb: "rgba(\(r), \(g), \(b), \(alphaText))",
                hsl: "hsla(\(hInt), \(sInt)%, \(lInt)%, \(alphaText))"
            )
        }
        return ColorFormats(
            hex: cleanHex,
            rgb: "rgb(\(r), \(g), \(b))",
            hsl: "hsl(\(hInt), \(sInt)%, \(lInt)%)"
        )
    }

    static func nsColor(fromHex hex: String) -> NSColor? {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            let r = CGFloat((value >> 16) & 0xFF) / 255.0
            let g = CGFloat((value >> 8) & 0xFF) / 255.0
            let b = CGFloat(value & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        } else {
            let r = CGFloat((value >> 24) & 0xFF) / 255.0
            let g = CGFloat((value >> 16) & 0xFF) / 255.0
            let b = CGFloat((value >> 8) & 0xFF) / 255.0
            let a = CGFloat(value & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
        }
    }

    private static func intGroup(_ match: NSTextCheckingResult, _ index: Int, in text: String) -> Int? {
        let nsRange = match.range(at: index)
        guard nsRange.location != NSNotFound, let range = Range(nsRange, in: text) else { return nil }
        return Int(text[range])
    }

    private static func doubleGroup(_ match: NSTextCheckingResult, _ index: Int, in text: String) -> Double? {
        let nsRange = match.range(at: index)
        guard nsRange.location != NSNotFound, let range = Range(nsRange, in: text) else { return nil }
        return Double(text[range])
    }

    private static func hslToRGB(h: Double, s: Double, l: Double) -> (Int, Int, Int) {
        let normalizedH = h.truncatingRemainder(dividingBy: 360.0) / 360.0
        guard s > 0 else {
            let gray = Int((l * 255.0).rounded())
            return (gray, gray, gray)
        }
        let q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
        let p = 2.0 * l - q
        let r = hueToRGB(p, q, normalizedH + 1.0 / 3.0)
        let g = hueToRGB(p, q, normalizedH)
        let b = hueToRGB(p, q, normalizedH - 1.0 / 3.0)
        return (
            Int((r * 255.0).rounded()),
            Int((g * 255.0).rounded()),
            Int((b * 255.0).rounded())
        )
    }

    private static func hueToRGB(_ p: Double, _ q: Double, _ t: Double) -> Double {
        var x = t
        if x < 0 { x += 1 }
        if x > 1 { x -= 1 }
        if x < 1.0 / 6.0 { return p + (q - p) * 6.0 * x }
        if x < 1.0 / 2.0 { return q }
        if x < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - x) * 6.0 }
        return p
    }
}
