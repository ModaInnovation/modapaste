import Foundation

struct PasteSearchMatch: Equatable, Sendable {
    let item: PasteItem
    let score: Int
    let highlightRanges: [Range<String.Index>]
}

enum FuzzySearch {
    static let maxInMemoryItemCount = 500
    private static let maxSecondaryChars = 2048

    private struct TokenChar {
        let lower: String, start: String.Index, end: String.Index, isBoundary: Bool, isCJK: Bool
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
                .map { PasteSearchMatch(item: $0, score: 0, highlightRanges: []) }
        }
        if items.count > maxInMemoryCount {
            let hits = fallback?() ?? items.filter { matchesFilter($0, filter: filter) && $0.matches(trimmed) }
            return hits.map { PasteSearchMatch(item: $0, score: 0, highlightRanges: []) }
        }
        let terms = trimmed.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        var results: [PasteSearchMatch] = []
        for item in items where matchesFilter(item, filter: filter) {
            let title = item.listDisplayTitle
            let titleChars = tokenize(title)
            var secondaryChars: [TokenChar]?, score = 0, ranges: [Range<String.Index>] = [], ok = true
            for term in terms {
                if let primary = matchTerm(term, in: titleChars, highlight: true) {
                    score += primary.score
                    ranges.append(contentsOf: primary.ranges)
                } else {
                    let secondary = secondaryChars ?? tokenize(secondaryText(for: item))
                    secondaryChars = secondary
                    if let hit = matchTerm(term, in: secondary, highlight: false) {
                        score += min(115, max(10, hit.score / 5))
                    } else { ok = false; break }
                }
            }
            if ok { results.append(PasteSearchMatch(item: item, score: score, highlightRanges: mergeRanges(ranges, in: title))) }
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

    private static func secondaryText(for item: PasteItem) -> String {
        let files = item.filePaths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: " ")
        let head = item.text.count > maxSecondaryChars ? String(item.text.prefix(maxSecondaryChars)) : item.text
        return [head, files, item.colorHex ?? "", item.sourceApp ?? "", item.sourceBundleID ?? "", item.kind.title].joined(separator: " ")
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
            out.append(TokenChar(lower: ch.lowercased(), start: idx, end: next, isBoundary: boundary, isCJK: cjk))
            idx = next
        }
        return out
    }

    private static func matchTerm(_ raw: String, in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        guard !cand.isEmpty else { return nil }
        let chars = Array(raw), needle = chars.map { $0.lowercased() }, hasCJK = chars.contains(where: isCJK)
        if let hit = findBestContiguous(needle, in: cand, highlight: highlight) { return hit }
        let subTokens = splitTokens(raw)
        if subTokens.count >= 2, let cross = matchSubTokens(subTokens, in: cand, highlight: highlight) { return cross }
        if !hasCJK && needle.count >= 2, let fuzzy = matchSubsequence(needle, in: cand, isCJK: false, highlight: highlight) { return fuzzy }
        if hasCJK && needle.count >= 2 {
            if let cjkSub = matchSubsequence(needle, in: cand, isCJK: true, highlight: highlight) { return cjkSub }
            if needle.count >= 3, let bg = matchBigrams(needle, in: cand, highlight: highlight) { return bg }
        }
        return nil
    }

    private static func findBestContiguous(_ needle: [String], in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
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

    private static func matchSubTokens(_ tokens: [String], in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        var cursor = 0, total = 340, ranges: [Range<String.Index>] = []
        for token in tokens {
            let needle = Array(token).map { $0.lowercased() }
            guard let pos = findFirstContiguous(needle, in: cand, from: cursor) else { return nil }
            total += cand[pos].isBoundary ? 30 : 12
            if highlight { ranges.append(cand[pos].start..<cand[pos + needle.count - 1].end) }
            cursor = pos + needle.count
        }
        return (min(total, 480), ranges)
    }

    private static func matchSubsequence(_ needle: [String], in cand: [TokenChar], isCJK: Bool, highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        var idxs: [Int] = [], cursor = 0
        for target in needle {
            var boundary: Int?, first: Int?
            for i in cursor..<cand.count where cand[i].lower == target {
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

    private static func matchBigrams(_ needle: [String], in cand: [TokenChar], highlight: Bool) -> (score: Int, ranges: [Range<String.Index>])? {
        let bigrams = (0..<(needle.count - 1)).map { [needle[$0], needle[$0 + 1]] }
        var hits = 0, ranges: [Range<String.Index>] = []
        for bg in bigrams {
            if let pos = findFirstContiguous(bg, in: cand, from: 0) {
                hits += 1
                if highlight { ranges.append(cand[pos].start..<cand[pos + 1].end) }
            }
        }
        guard !bigrams.isEmpty && hits * 2 >= bigrams.count else { return nil }
        return (min(120 + (hits * 260) / bigrams.count, 420), ranges)
    }

    private static func splitTokens(_ text: String) -> [String] {
        var out: [String] = [], cur = ""
        for ch in tokenize(text) {
            let isWord = ch.isCJK || ch.lower.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
            if isWord {
                if ch.isBoundary && !cur.isEmpty { out.append(cur); cur = "" }
                cur.append(ch.lower)
            } else if !cur.isEmpty { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    private static func findFirstContiguous(_ needle: [String], in cand: [TokenChar], from startIdx: Int) -> Int? {
        guard !needle.isEmpty, startIdx + needle.count <= cand.count else { return nil }
        return (startIdx...(cand.count - needle.count)).first { matchesAt(needle, in: cand, at: $0) }
    }

    private static func matchesAt(_ needle: [String], in cand: [TokenChar], at start: Int) -> Bool {
        for offset in needle.indices where cand[start + offset].lower != needle[offset] { return false }
        return true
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
