import Darwin
import Foundation

struct PasteSearchMatch: Equatable, Sendable {
    let item: PasteItem
    let score: Int
    let highlightRanges: [Range<String.Index>]
    let matchedTitle: String

    init(item: PasteItem, score: Int, highlightRanges: [Range<String.Index>], matchedTitle: String? = nil) {
        self.item = item
        self.score = score
        self.highlightRanges = highlightRanges
        self.matchedTitle = matchedTitle ?? item.listDisplayTitle
    }
}

enum FuzzySearch {
    static let maxInMemoryItemCount = 500
    private static let maxSecondaryChars = 2048

    private struct TokenChar {
        let folded: UInt32, start: String.Index, end: String.Index, isBoundary: Bool, isCJK: Bool
    }

    private struct PreparedTerm {
        let raw: String
        let folded: [UInt32]
        let asciiAlnumBytes: [UInt8]
        let asciiRawBytes: [UInt8]
        let isASCII: Bool
        let hasCJK: Bool
        let isRawUTF8Safe: Bool
        let rawUTF8: [UInt8]
        let utf8Chars: [[UInt8]]
        let utf8Bigrams: [[UInt8]]
        let subTokens: [[UInt32]]
        let bigrams: [(UInt32, UInt32)]
    }

    static func matchesFilter(_ item: PasteItem, filter: PasteFilter) -> Bool {
        switch filter {
        case .all: true
        case .pinned: item.isPinned
        case .text: item.kind == .text
        case .links: item.kind == .link
        case .images: item.kind == .image
        case .files: item.kind == .file
        case .colors: item.kind == .color
        }
    }

    static func search(
        items: [PasteItem],
        query: String,
        filter: PasteFilter,
        maxInMemoryCount: Int = maxInMemoryItemCount,
        fallback: (() -> [PasteItem])? = nil
    ) -> [PasteSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return items.filter { matchesFilter($0, filter: filter) }
                .sorted(by: PasteItem.sortComparator)
                .map { PasteSearchMatch(item: $0, score: 0, highlightRanges: [], matchedTitle: $0.listDisplayTitle) }
        }
        if items.count > maxInMemoryCount {
            let hits = fallback?() ?? items.filter { matchesFilter($0, filter: filter) && $0.matches(trimmed) }
            return hits.map { PasteSearchMatch(item: $0, score: 0, highlightRanges: [], matchedTitle: $0.listDisplayTitle) }
        }
        let terms = trimmed.split(whereSeparator: \.isWhitespace).map { prepareTerm(String($0)) }.filter { !$0.folded.isEmpty }
        guard !terms.isEmpty else { return [] }

        var results: [PasteSearchMatch] = []
        for item in items where matchesFilter(item, filter: filter) {
            let title = item.listDisplayTitle
            var titleChars: [TokenChar]?
            var metadataCache: String?
            var secondaryTextCache: String?
            var secondaryChars: [TokenChar]?
            var score = 0, ranges: [Range<String.Index>] = [], ok = true

            for term in terms {
                if canPossiblyMatch(term, in: title) {
                    let tChars = titleChars ?? tokenize(title)
                    titleChars = tChars
                    if let primary = matchTerm(term, in: tChars, highlight: true) {
                        score += primary.score
                        ranges.append(contentsOf: primary.ranges)
                        continue
                    }
                }

                let metadata = metadataCache ?? secondaryMetadata(for: item)
                metadataCache = metadata
                let (prefixPossible, checkedFullRawUTF8, rawUTF8Hit) = evaluateSecondaryPrefilter(
                    term: term,
                    metadata: metadata,
                    text: item.text
                )

                if prefixPossible {
                    let secondary = secondaryTextCache ?? (metadata + " " + String(item.text.prefix(maxSecondaryChars)))
                    secondaryTextCache = secondary
                    let tokens = secondaryChars ?? tokenize(secondary)
                    secondaryChars = tokens
                    if let hit = matchTerm(term, in: tokens, highlight: false) {
                        score += min(115, max(10, hit.score / 5))
                        continue
                    }
                }

                if item.text.utf8.count > maxSecondaryChars {
                    let fullHit: Bool
                    if checkedFullRawUTF8 {
                        fullHit = rawUTF8Hit
                    } else {
                        fullHit = containsFullTextMatch(term, in: item.text)
                    }
                    if fullHit {
                        score += 60
                        continue
                    }
                }
                ok = false
                break
            }
            if ok {
                results.append(PasteSearchMatch(item: item, score: score, highlightRanges: mergeRanges(ranges, in: title), matchedTitle: title))
            }
        }
        return results.sorted { $0.score != $1.score ? $0.score > $1.score : PasteItem.sortComparator($0.item, $1.item) }
    }

    static func mergeRanges(_ ranges: [Range<String.Index>], in text: String) -> [Range<String.Index>] {
        let sorted = ranges.compactMap { r -> Range<String.Index>? in
            let lo = max(r.lowerBound, text.startIndex), hi = min(r.upperBound, text.endIndex)
            return lo < hi ? lo..<hi : nil
        }.sorted { $0.lowerBound != $1.lowerBound ? $0.lowerBound < $1.lowerBound : $0.upperBound < $1.upperBound }
        return sorted.reduce(into: []) { acc, r in
            if let last = acc.last, r.lowerBound <= last.upperBound { acc[acc.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound) }
            else { acc.append(r) }
        }
    }

    private static func prepareTerm(_ raw: String) -> PreparedTerm {
        let tokens = tokenize(raw)
        let folded = tokens.map(\.folded)
        let hasCJK = tokens.contains(where: \.isCJK)
        let isASCII = raw.utf8.allSatisfy { $0 < 0x80 }
        let asciiRawBytes = isASCII ? raw.utf8.map(foldASCIIByte) : []
        let asciiAlnumBytes = asciiRawBytes.filter(isASCIIAlnum)
        let isRawUTF8Safe = raw.unicodeScalars.allSatisfy(isCaselessRawUTF8Scalar)
        let rawUTF8 = isRawUTF8Safe ? Array(raw.utf8) : []
        let utf8Chars: [[UInt8]] = isRawUTF8Safe ? raw.map { Array($0.utf8) } : []
        let utf8Bigrams: [[UInt8]] = (isRawUTF8Safe && hasCJK && utf8Chars.count >= 3)
            ? (0..<(utf8Chars.count - 1)).map { utf8Chars[$0] + utf8Chars[$0 + 1] }
            : []
        let subTokens = splitTokens(tokens)
        let bigrams: [(UInt32, UInt32)] = (hasCJK && folded.count >= 3) ? (0..<(folded.count - 1)).map { (folded[$0], folded[$0 + 1]) } : []
        return PreparedTerm(
            raw: raw, folded: folded, asciiAlnumBytes: asciiAlnumBytes, asciiRawBytes: asciiRawBytes,
            isASCII: isASCII, hasCJK: hasCJK, isRawUTF8Safe: isRawUTF8Safe,
            rawUTF8: rawUTF8, utf8Chars: utf8Chars, utf8Bigrams: utf8Bigrams,
            subTokens: subTokens, bigrams: bigrams
        )
    }

    private static func secondaryMetadata(for item: PasteItem) -> String {
        let files = item.filePaths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: " ")
        return [files, item.colorHex ?? "", item.sourceApp ?? "", item.sourceBundleID ?? "", item.kind.title].joined(separator: " ")
    }

    private static func canPossiblyMatch(_ term: PreparedTerm, in text: String) -> Bool {
        if term.isASCII && !term.asciiAlnumBytes.isEmpty {
            return containsASCIISubsequence(term.asciiAlnumBytes, in: text)
        }
        if term.isRawUTF8Safe {
            return withUTF8Buffer(text) { canMatchRawUTF8(term, in: $0) }
        }
        return true
    }

    private static func evaluateSecondaryPrefilter(
        term: PreparedTerm,
        metadata: String,
        text: String
    ) -> (prefixPossible: Bool, checkedFullRawUTF8: Bool, rawUTF8Hit: Bool) {
        if term.isASCII && !term.asciiAlnumBytes.isEmpty {
            let ok = containsASCIISubsequence(term.asciiAlnumBytes, in: metadata, thenIn: text, textByteLimit: maxSecondaryChars * 4)
            return (ok, false, false)
        }
        if term.isRawUTF8Safe {
            let metaHit = withUTF8Buffer(metadata) { canMatchRawUTF8(term, in: $0) }
            if metaHit { return (true, false, false) }
            let (textCanMatch, textExactHit) = withUTF8Buffer(text) { hay -> (Bool, Bool) in
                if findRawUTF8(term.rawUTF8, in: hay) != nil { return (true, true) }
                return (canMatchRawUTF8NonContiguous(term, in: hay), false)
            }
            if textCanMatch { return (true, true, textExactHit) }
            let metaHasAny = withUTF8Buffer(metadata) { mBuf in
                term.utf8Chars.contains { findRawUTF8($0, in: mBuf) != nil }
            }
            return (metaHasAny, true, false)
        }
        return (true, false, false)
    }

    private static func withUTF8Buffer<R>(_ text: String, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        if let result = text.utf8.withContiguousStorageIfAvailable(body) { return result }
        return Array(text.utf8).withUnsafeBufferPointer(body)
    }

    private static func findRawUTF8(_ needle: [UInt8], in hay: UnsafeBufferPointer<UInt8>, from offset: Int = 0) -> Int? {
        guard !needle.isEmpty, offset <= hay.count, hay.count - offset >= needle.count,
              let hayBase = hay.baseAddress else { return nil }
        return needle.withUnsafeBufferPointer { nBuf in
            guard let nBase = nBuf.baseAddress,
                  let hit = memmem(hayBase + offset, hay.count - offset, nBase, nBuf.count) else { return nil }
            return UnsafePointer(hit.assumingMemoryBound(to: UInt8.self)) - hayBase
        }
    }

    private static func canMatchRawUTF8(_ term: PreparedTerm, in hay: UnsafeBufferPointer<UInt8>) -> Bool {
        if findRawUTF8(term.rawUTF8, in: hay) != nil { return true }
        return canMatchRawUTF8NonContiguous(term, in: hay)
    }

    private static func canMatchRawUTF8NonContiguous(_ term: PreparedTerm, in hay: UnsafeBufferPointer<UInt8>) -> Bool {
        guard term.utf8Chars.count >= 2 else { return false }
        var offset = 0, ordered = true
        for ch in term.utf8Chars {
            guard let pos = findRawUTF8(ch, in: hay, from: offset) else { ordered = false; break }
            offset = pos + ch.count
        }
        if ordered { return true }
        guard !term.utf8Bigrams.isEmpty else { return false }
        let needed = (term.utf8Bigrams.count + 1) / 2
        var hits = 0
        for (idx, bg) in term.utf8Bigrams.enumerated() {
            if findRawUTF8(bg, in: hay) != nil {
                hits += 1
                if hits >= needed { return true }
            } else if hits + (term.utf8Bigrams.count - idx - 1) < needed {
                return false
            }
        }
        return hits >= needed
    }

    private static func containsFullTextMatch(_ term: PreparedTerm, in text: String) -> Bool {
        if term.isRawUTF8Safe {
            return withUTF8Buffer(text) { findRawUTF8(term.rawUTF8, in: $0) != nil }
        }
        if term.isASCII && !term.asciiRawBytes.isEmpty {
            return containsASCIISubstring(term.asciiRawBytes, in: text)
        }
        return text.range(of: term.raw, options: .caseInsensitive) != nil
    }

    private static func containsASCIISubsequence(_ needle: [UInt8], in text: String) -> Bool {
        var ni = 0
        for byte in text.utf8 {
            if foldASCIIByte(byte) == needle[ni] {
                ni += 1
                if ni == needle.count { return true }
            }
        }
        return false
    }

    private static func containsASCIISubsequence(
        _ needle: [UInt8],
        in metadata: String,
        thenIn text: String,
        textByteLimit: Int
    ) -> Bool {
        var ni = 0
        for byte in metadata.utf8 {
            if foldASCIIByte(byte) == needle[ni] {
                ni += 1
                if ni == needle.count { return true }
            }
        }
        var scanned = 0
        for byte in text.utf8 {
            if scanned >= textByteLimit { return false }
            scanned += 1
            if foldASCIIByte(byte) == needle[ni] {
                ni += 1
                if ni == needle.count { return true }
            }
        }
        return false
    }

    private static func containsASCIISubstring(_ needle: [UInt8], in text: String) -> Bool {
        let m = needle.count
        guard m > 0 else { return false }
        let first = needle[0]
        return withUTF8Buffer(text) { hay in
            guard m <= hay.count else { return false }
            let limit = hay.count - m
            var i = 0
            while i <= limit {
                if foldASCIIByte(hay[i]) == first {
                    var j = 1
                    while j < m && foldASCIIByte(hay[i + j]) == needle[j] { j += 1 }
                    if j == m { return true }
                }
                i += 1
            }
            return false
        }
    }

    private static func tokenize(_ text: String) -> [TokenChar] {
        let chars = Array(text)
        var out: [TokenChar] = []; out.reserveCapacity(chars.count)
        var idx = text.startIndex
        for i in chars.indices {
            let ch = chars[i], next = text.index(after: idx), cjk = isCJK(ch)
            let prev = i > 0 ? chars[i - 1] : nil
            let nextCh = i + 1 < chars.count ? chars[i + 1] : nil
            let prevCJK = prev.map(isCJK) ?? false
            let boundary = prev.map { p in
                isSep(p) || cjk != prevCJK || (p.isLowercase && ch.isUppercase)
                    || (p.isUppercase && ch.isUppercase && nextCh?.isLowercase == true)
                    || (p.isNumber != ch.isNumber && !cjk && !prevCJK && !isSep(ch))
            } ?? true
            out.append(TokenChar(folded: fold(ch), start: idx, end: next, isBoundary: boundary, isCJK: cjk))
            idx = next
        }
        return out
    }

    private static func matchTerm(_ term: PreparedTerm, in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        guard !cand.isEmpty else { return nil }
        if let hit = findBestContiguous(term.folded, in: cand, highlight: highlight) { return hit }
        if term.subTokens.count >= 2, let cross = matchSubTokens(term.subTokens, in: cand, highlight: highlight) { return cross }
        if !term.hasCJK && term.folded.count >= 2, let fuzzy = matchSubsequence(term.folded, in: cand, isCJK: false, highlight: highlight) { return fuzzy }
        if term.hasCJK && term.folded.count >= 2 {
            if let cjkSub = matchSubsequence(term.folded, in: cand, isCJK: true, highlight: highlight) { return cjkSub }
            if !term.bigrams.isEmpty, let bg = matchBigrams(term.bigrams, in: cand, highlight: highlight) { return bg }
        }
        return nil
    }

    private static func findBestContiguous(_ needle: [UInt32], in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        let m = needle.count
        guard m > 0, m <= cand.count else { return nil }
        var best: (score: Int, start: Int)?
        for start in 0...(cand.count - m) where matchesAt(needle, in: cand, at: start) {
            let score = (start == 0 && m == cand.count) ? 1000
                : start == 0 ? 820 + min(m * 4, 40)
                : cand[start].isBoundary ? 680 + min(m * 4, 40) : 520 + min(m * 3, 30)
            if best == nil || score > best!.score { best = (score, start); if score >= 1000 { break } }
        }
        guard let best else { return nil }
        return (best.score, highlight ? [cand[best.start].start..<cand[best.start + m - 1].end] : [])
    }

    private static func matchSubTokens(_ tokens: [[UInt32]], in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        var cursor = 0, total = 340, ranges: [Range<String.Index>] = []
        for token in tokens {
            guard let pos = findFirstContiguous(token, in: cand, from: cursor) else { return nil }
            total += cand[pos].isBoundary ? 30 : 12
            if highlight { ranges.append(cand[pos].start..<cand[pos + token.count - 1].end) }
            cursor = pos + token.count
        }
        return (min(total, 480), ranges)
    }

    private static func matchSubsequence(_ needle: [UInt32], in cand: [TokenChar], isCJK: Bool, highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        var idxs: [Int] = [], cursor = 0
        for target in needle {
            var boundary: Int?, first: Int?
            for i in cursor..<cand.count where cand[i].folded == target {
                if first == nil { first = i }
                if !isCJK && cand[i].isBoundary { boundary = i; break }
                if isCJK { break }
            }
            guard let pick = isCJK ? first : (boundary ?? first) else { return nil }
            idxs.append(pick); cursor = pick + 1
        }
        let span = idxs.last! - idxs.first! + 1
        let allBound = idxs.indices.allSatisfy { p in (p == 0 || idxs[p] != idxs[p - 1] + 1) ? cand[idxs[p]].isBoundary : true }
        guard span <= max(needle.count * (isCJK ? 6 : 4), isCJK ? 36 : 24) || (!isCJK && allBound) else { return nil }
        var score = isCJK ? 240 : (200 + (allBound ? 35 : 0))
        for p in idxs.indices {
            let i = idxs[p]
            if !isCJK { score += i == 0 ? 28 : (cand[i].isBoundary ? 24 : 0) }
            if p > 0 { score += i == idxs[p - 1] + 1 ? (isCJK ? 35 : 18) : -min(i - idxs[p - 1] - 1, isCJK ? 6 : 8) }
        }
        let clamped = min(max(score, isCJK ? 140 : 120), isCJK ? 470 : 460)
        return (clamped, highlight ? idxs.map { cand[$0].start..<cand[$0].end } : [])
    }

    private static func matchBigrams(_ bigrams: [(UInt32, UInt32)], in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        guard cand.count >= 2 else { return nil }
        var hits = 0, ranges: [Range<String.Index>] = []
        for (a, b) in bigrams {
            if let pos = (0...(cand.count - 2)).first(where: { cand[$0].folded == a && cand[$0 + 1].folded == b }) {
                hits += 1
                if highlight { ranges.append(cand[pos].start..<cand[pos + 1].end) }
            }
        }
        guard hits * 2 >= bigrams.count else { return nil }
        return (min(120 + (hits * 260) / bigrams.count, 420), ranges)
    }

    private static func splitTokens(_ tokens: [TokenChar]) -> [[UInt32]] {
        var out: [[UInt32]] = [], cur: [UInt32] = []
        for ch in tokens {
            let isWord = ch.isCJK || (Unicode.Scalar(ch.folded).map { CharacterSet.alphanumerics.contains($0) } ?? false)
            if isWord {
                if ch.isBoundary && !cur.isEmpty { out.append(cur); cur = [] }
                cur.append(ch.folded)
            } else if !cur.isEmpty { out.append(cur); cur = [] }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private static func findFirstContiguous(_ needle: [UInt32], in cand: [TokenChar], from startIdx: Int) -> Int? {
        guard !needle.isEmpty, startIdx + needle.count <= cand.count else { return nil }
        return (startIdx...(cand.count - needle.count)).first { matchesAt(needle, in: cand, at: $0) }
    }

    private static func matchesAt(_ needle: [UInt32], in cand: [TokenChar], at start: Int) -> Bool {
        for offset in needle.indices where cand[start + offset].folded != needle[offset] { return false }
        return true
    }

    @inline(__always)
    private static func foldASCIIByte(_ b: UInt8) -> UInt8 { (b >= 65 && b <= 90) ? b + 32 : b }

    @inline(__always)
    private static func isASCIIAlnum(_ b: UInt8) -> Bool { (b >= 97 && b <= 122) || (b >= 48 && b <= 57) }

    @inline(__always)
    private static func isCaselessRawUTF8Scalar(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if v >= 0x20 && v <= 0x7E {
            return !(v >= 0x41 && v <= 0x5A) && !(v >= 0x61 && v <= 0x7A)
        }
        return (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0xAC00...0xD7AF).contains(v)
            || (0x3000...0x303F).contains(v)
    }

    @inline(__always)
    private static func fold(_ ch: Character) -> UInt32 {
        if let ascii = ch.asciiValue { return UInt32(foldASCIIByte(ascii)) }
        let scalars = ch.unicodeScalars
        if let first = scalars.first, scalars.index(after: scalars.startIndex) == scalars.endIndex,
           !first.properties.isCased {
            return first.value
        }
        return ch.lowercased().unicodeScalars.first?.value ?? 0
    }

    private static func isSep(_ ch: Character) -> Bool {
        ch.isWhitespace || "_-./:\\|()[]{}<>,;\"'".contains(ch)
    }

    private static func isCJK(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { s in
            (0x3400...0x4DBF).contains(s.value) || (0x4E00...0x9FFF).contains(s.value)
                || (0xF900...0xFAFF).contains(s.value) || (0x3040...0x30FF).contains(s.value)
                || (0xAC00...0xD7AF).contains(s.value)
        }
    }
}
