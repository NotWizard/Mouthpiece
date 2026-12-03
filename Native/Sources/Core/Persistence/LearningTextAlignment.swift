import Foundation

/// Word tokens prevent a long vocabulary word from outweighing the unchanged
/// surrounding phrase. Opposite diff directions expose ambiguous occurrences.
enum LearningTextAlignment {
    private struct Token {
        var text: String
        var key: String
        var range: LearningTextRange
        var protected: Bool
        var separator: Bool { text.allSatisfy { !$0.isLetter && !$0.isNumber } }
    }
    private struct Edit { var old: Range<Int>; var new: Range<Int> }
    private struct Plan {
        var removed: Set<Int>
        var pairs: [Int: Int]
        var edits: [Edit]
    }

    static func reviewIsAligned(original: String, final: String, before: LearningTextRange,
                                after: LearningTextRange, needsChange: Bool) -> Bool {
        guard before.text(in: original) != nil, after.text(in: final, allowEmpty: needsChange) != nil else { return false }
        if original == final { return !needsChange && before == after }
        if !needsChange {
            let a = tokens(original, protected: [], canonical: nil)
            let b = tokens(final, protected: [], canonical: nil)
            let left = a.indices.filter { a[$0].range.location >= before.location && a[$0].range.location + a[$0].range.length <= before.location + before.length }
            let right = b.indices.filter { b[$0].range.location >= after.location && b[$0].range.location + b[$0].range.length <= after.location + after.length }
            guard let first = left.first, let last = left.last, let firstRight = right.first, let lastRight = right.last,
                  a[first].range.location == before.location, a[last].range.location + a[last].range.length == before.location + before.length,
                  b[firstRight].range.location == after.location, b[lastRight].range.location + b[lastRight].range.length == after.location + after.length,
                  left.count == right.count, let plans = plans(a, b) else { return false }
            return plans.allSatisfy { plan in zip(left, right).allSatisfy { plan.pairs[$0.0] == $0.1 } }
        }
        let a = tokens(original, protected: [before], canonical: nil)
        let b = tokens(final, protected: after.length == 0 ? [] : [after], canonical: nil)
        guard let i = a.firstIndex(where: { $0.protected }), let plans = plans(a, b) else { return false }
        let j = b.firstIndex(where: { $0.protected })
        return plans.contains { plan in
            if !needsChange { return j != nil && plan.pairs[i] == j }
            return plan.edits.contains { edit in
                guard edit.old.contains(i), edit.old.allSatisfy({ $0 == i || a[$0].separator }) else { return false }
                if let j {
                    return edit.new.contains(j) && edit.new.allSatisfy { $0 == j || b[$0].separator }
                }
                guard edit.new.allSatisfy({ b[$0].separator }) else { return false }
                let start = edit.new.lowerBound < b.count ? b[edit.new.lowerBound].range.location : final.utf16.count
                let end = edit.new.upperBound < b.count ? b[edit.new.upperBound].range.location : final.utf16.count
                return (start...end).contains(after.location)
            }
        }
    }

    /// Nil means the change cannot be uniquely aligned within the local budget.
    static func removedOccurrences(of term: String, original: String, final: String,
                                   reviews: [LearningTermReview]) -> [LearningTextRange]? {
        if original == final { return [] }
        let originalRanges = occurrences(of: term, in: original)
        guard !originalRanges.isEmpty else { return [] }
        let finalRanges = occurrences(of: term, in: final)
        var a = tokens(original, protected: originalRanges, canonical: term.lowercased())
        var b = tokens(final, protected: finalRanges, canonical: term.lowercased())
        guard a.filter(\.protected).count == originalRanges.count,
              b.filter(\.protected).count == finalRanges.count else { return nil }
        // Explicit review scopes constrain the alignment, rather than merely
        // subtracting from a total after an arbitrary duplicate was matched.
        for review in reviews {
            let old = a.firstIndex { $0.protected && $0.range == review.originalRange }
            let new = b.firstIndex { $0.protected && $0.range == review.finalRange }
            if let old, let new {
                let key = "confirmed:\(a[old].range.location):\(b[new].range.location)"
                a[old].key = key
                b[new].key = key
            } else if review.outcome == .intentionalRewrite, let old {
                a[old].key = "removed:\(a[old].range.location)"
            } else if review.outcome == .neededCorrection, let new {
                b[new].key = "inserted:\(b[new].range.location)"
            }
        }
        guard let plans = plans(a, b) else { return nil }
        var removed: [LearningTextRange] = []
        for index in a.indices where a[index].protected {
            let range = a[index].range
            if reviews.contains(where: { $0.originalRange == range && $0.outcome == .expectedCorrect }) { continue }
            if reviews.contains(where: { $0.originalRange == range && $0.outcome == .intentionalRewrite }) { continue }
            let outcomes = plans.map { $0.removed.contains(index) }
            guard outcomes.allSatisfy({ $0 == outcomes[0] }) else { return nil }
            if outcomes[0] { removed.append(range) }
        }
        return removed
    }

    static func occurrences(of term: String, in text: String) -> [LearningTextRange] {
        guard !term.isEmpty else { return [] }
        var cursor = text.startIndex
        var ranges: [LearningTextRange] = []
        while cursor < text.endIndex, let range = text.range(of: term, options: .caseInsensitive, range: cursor..<text.endIndex) {
            let leftOK = !asciiWord(term.first) || range.lowerBound == text.startIndex || !asciiWord(text[text.index(before: range.lowerBound)])
            let rightOK = !asciiWord(term.last) || range.upperBound == text.endIndex || !asciiWord(text[range.upperBound])
            let nsRange = NSRange(range, in: text)
            let captured = LearningTextRange(location: nsRange.location, length: nsRange.length)
            if leftOK, rightOK { ranges.append(captured) }
            cursor = range.upperBound
        }
        return ranges
    }

    static func presenceMatcher(for term: String) -> NSRegularExpression? {
        guard !term.isEmpty else { return nil }
        let pattern = (asciiWord(term.first) ? "(?<![A-Za-z0-9_])" : "") + NSRegularExpression.escapedPattern(for: term)
            + (asciiWord(term.last) ? "(?![A-Za-z0-9_])" : "")
        return try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
    }

    private static func asciiWord(_ character: Character?) -> Bool {
        guard let character else { return false }
        return character.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") }
    }

    private static func tokens(_ text: String, protected ranges: [LearningTextRange], canonical: String?) -> [Token] {
        let protected = Dictionary(uniqueKeysWithValues: ranges.map { ($0.location, $0) })
        var result: [Token] = []
        var cursor = text.startIndex
        var offset = 0
        while cursor < text.endIndex {
            if let range = protected[offset], let captured = range.text(in: text),
               let indices = Range(NSRange(location: range.location, length: range.length), in: text) {
                result.append(Token(text: captured, key: "text:" + (canonical ?? captured), range: range, protected: true))
                cursor = indices.upperBound
                offset += range.length
                continue
            }
            let start = cursor
            let startOffset = offset
            let word = asciiWord(text[cursor])
            let whitespace = text[cursor].isWhitespace
            repeat {
                offset += text[cursor].utf16.count
                cursor = text.index(after: cursor)
                if cursor == text.endIndex || protected[offset] != nil { break }
            } while (word && asciiWord(text[cursor])) || (whitespace && text[cursor].isWhitespace)
            let value = String(text[start..<cursor])
            result.append(Token(text: value, key: "text:" + value,
                                range: LearningTextRange(location: startOffset, length: offset - startOffset), protected: false))
        }
        return result
    }

    private static func plans(_ a: [Token], _ b: [Token]) -> [Plan]? {
        let left = a.map(\.key), right = b.map(\.key)
        let prefix = zip(left, right).prefix(while: { $0 == $1 }).count
        let suffix = zip(left.dropFirst(prefix).reversed(), right.dropFirst(prefix).reversed()).prefix(while: { $0 == $1 }).count
        guard max(left.count, right.count) - prefix - suffix <= 2_048 else { return nil }
        return [false, true].map { reversed in
            // Run on the full sequences. Fixing a shared prefix first would
            // silently choose the wrong duplicate in "Foo Foo" -> "Foo".
            let difference = (reversed ? Array(right.reversed()) : right).difference(from: reversed ? Array(left.reversed()) : left)
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in difference {
                switch change {
                case .remove(let offset, _, _): removed.insert(reversed ? left.count - offset - 1 : offset)
                case .insert(let offset, _, _): inserted.insert(reversed ? right.count - offset - 1 : offset)
                }
            }
            var pairs: [Int: Int] = [:], edits: [Edit] = []
            var i = 0, j = 0
            while i < a.count || j < b.count {
                if removed.contains(i) || inserted.contains(j) {
                    let x = i, y = j
                    while removed.contains(i) { i += 1 }
                    while inserted.contains(j) { j += 1 }
                    edits.append(Edit(old: x..<i, new: y..<j))
                } else {
                    pairs[i] = j
                    i += 1
                    j += 1
                }
            }
            return Plan(removed: removed, pairs: pairs, edits: edits)
        }
    }
}
