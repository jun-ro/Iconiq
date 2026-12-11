import Foundation

// Adapted from Hex `ios/HEXMobile/CleanupV3/CleanupV3Safety.swift` (MIT),
// plus the `norm` helper from `CleanupV3ITN.swift`. See THIRD_PARTY_NOTICES.md.

/// Vocabulary protection shared with the schema-3 safety kernel.
nonisolated struct CleanupProtectedTerms: Equatable, Sendable {
    private let terms: Set<String>

    init(_ rawTerms: [String] = []) {
        var collected: Set<String> = []
        for phrase in rawTerms {
            for piece in phrase.split(whereSeparator: { $0.unicodeScalars.allSatisfy(\.properties.isWhitespace) }) {
                let normalized = Self.bare(String(piece))
                if normalized.unicodeScalars.count >= 2 {
                    collected.insert(normalized)
                }
            }
        }
        self.terms = collected
    }

    func contains(_ word: String) -> Bool {
        terms.contains(Self.bare(word))
    }

    static func bare(_ word: String) -> String {
        let lowered = word.lowercased().precomposedStringWithCanonicalMapping
        let scalars = Array(lowered.unicodeScalars)
        var start = 0
        while start < scalars.count {
            let ch = scalars[start]
            if isWordScalar(ch) || ch == "$" || ch == "#" { break }
            start += 1
        }
        var end = scalars.count
        while end > start {
            let ch = scalars[end - 1]
            if isWordScalar(ch) || ch == "%" { break }
            end -= 1
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view)
    }

    fileprivate static func isNumericScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .decimalNumber, .letterNumber, .otherNumber:
            true
        default:
            false
        }
    }

    fileprivate static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || isNumericScalar(scalar) || scalar == "_"
    }
}

/// Lowercased word with edge quotes/brackets and trailing punctuation removed
/// (Hex `CleanupV3ITN.norm`). Used only for safety comparisons, never output.
nonisolated enum CleanupNorm {
    private static let quoteBracketScalars: Set<Unicode.Scalar> = [
        "\"", "'", "(", ")", "[", "]", "{", "}", "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}", "`",
    ]
    private static let trailingPunctScalars: Set<Unicode.Scalar> = [
        ",", ".", "?", "!", ";", ":",
    ]

    static func call(_ token: String) -> String {
        let scalars = Array(token.unicodeScalars)
        var start = 0
        while start < scalars.count && quoteBracketScalars.contains(scalars[start]) {
            start += 1
        }
        var end = scalars.count
        while end > start && quoteBracketScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        while end > start && trailingPunctScalars.contains(scalars[end - 1]) {
            end -= 1
        }
        guard start < end else { return "" }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[start..<end])
        return String(view).lowercased()
    }
}

/// Permanent pure safety invariants.
nonisolated enum CleanupSafety {
    private static let fullwidthPunct: Set<Unicode.Scalar> = [
        "。", "、", "，", "！", "？", "：", "；",
    ]
    private static let codeSurfaceMarks: Set<Unicode.Scalar> = [
        "@", "/", "\\", "_", "`", "-",
    ]
    private static let negations: Set<String> = [
        "no", "not", "never", "none", "nothing", "nobody", "cannot", "neither", "nor", "without",
    ]
    private static let quotativeLeft: Set<String> = [
        "am", "is", "are", "was", "were", "be", "been",
        "i'm", "he's", "she's", "it's", "we're", "they're", "you're",
        "say", "says", "said", "go", "goes", "went",
    ]
    private static let quotativeRight: Set<String> = [
        "i", "we", "you", "he", "she", "they", "it",
        "let's", "wait", "stop", "hey", "wow", "oh", "what", "why", "how",
    ]

    static func surfaceLocked(_ word: String) -> Bool {
        let scalars = Array(word.unicodeScalars)
        if scalars.contains(where: CleanupAtoms.cjk)
            || scalars.contains(where: { fullwidthPunct.contains($0) })
            || scalars.contains(where: { codeSurfaceMarks.contains($0) })
            || word.hasPrefix("--") {
            return true
        }
        let hasNumeric = scalars.contains(where: CleanupProtectedTerms.isNumericScalar)
        if hasNumeric {
            let normalized = CleanupNorm.call(word)
            let allAsciiDigits = normalized.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
            if !allAsciiDigits {
                return true
            }
        }
        if zip(scalars, scalars.dropFirst()).contains(where: { $0.properties.isLowercase && $1.properties.isUppercase }) {
            return true
        }
        if word.contains(".") {
            let alnumParts = word.split(separator: ".", omittingEmptySubsequences: false).filter { part in
                part.unicodeScalars.contains {
                    $0.properties.isAlphabetic || CleanupProtectedTerms.isNumericScalar($0)
                }
            }
            if alnumParts.count > 1 {
                return true
            }
        }
        return false
    }

    static func caseLocked(_ word: String) -> Bool {
        surfaceLocked(word) || word.unicodeScalars.contains(where: CleanupProtectedTerms.isNumericScalar)
    }

    private static func isProtected(_ word: String, terms: CleanupProtectedTerms) -> Bool {
        let bare = CleanupNorm.call(word).replacingOccurrences(of: "\u{2019}", with: "'")
        return terms.contains(word)
            || caseLocked(word)
            || word.unicodeScalars.contains(where: CleanupAtoms.cjk)
            || word.contains("-")
            || negations.contains(bare)
            || bare.hasSuffix("n't")
    }

    private static func isQuotative(_ words: [String], at index: Int) -> Bool {
        guard index > 0, index + 1 < words.count, CleanupNorm.call(words[index]) == "like" else {
            return false
        }
        let left = CleanupNorm.call(words[index - 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        let right = CleanupNorm.call(words[index + 1]).replacingOccurrences(of: "\u{2019}", with: "'")
        guard quotativeLeft.contains(left) else { return false }
        let nextWord = words[index + 1]
        if let first = nextWord.unicodeScalars.first, first == "\"" || first == "\u{201C}" || first == "\u{2018}" {
            return true
        }
        return quotativeRight.contains(right)
    }

    @discardableResult
    static func enforce(
        words: [String],
        actions: inout [CleanupAction],
        paired: [Bool],
        terms: CleanupProtectedTerms
    ) -> Int {
        var restored = 0
        var start = 0
        while start < actions.count {
            guard actions[start].isDelete else {
                start += 1
                continue
            }
            var end = start
            while end < actions.count && actions[end].isDelete {
                end += 1
            }
            let len = end - start

            var repeatEnd: Int?
            for split in stride(from: end, through: start + 1, by: -1) {
                let n = split - start
                guard end + n <= words.count,
                      actions[split..<end].allSatisfy({ $0 == .deleteFiller }),
                      actions[end..<(end + n)].allSatisfy({ !$0.isDelete }) else {
                    continue
                }
                let exactMatch = zip(words[start..<split], words[end..<(end + n)]).allSatisfy { left, right in
                    let nl = CleanupNorm.call(left)
                    return !nl.isEmpty && nl == CleanupNorm.call(right)
                }
                guard exactMatch else { continue }
                let firstNorm = CleanupNorm.call(words[start])
                if n == 1 && (firstNorm == "no" || firstNorm == "not" || firstNorm == "never") {
                    continue
                }
                repeatEnd = split
                break
            }

            let veto = (start..<end).contains { i in
                if isQuotative(words, at: i) && actions[i] == .deleteFiller {
                    return true
                }
                let inRepeat = repeatEnd.map { i < $0 } ?? false
                return !paired[i] && !inRepeat && isProtected(words[i], terms: terms)
            }
            if veto {
                for index in start..<end {
                    actions[index] = .keep
                }
                restored += len
            }
            start = end
        }

        if !actions.isEmpty && actions.allSatisfy(\.isDelete) {
            restored += actions.count
            for index in actions.indices {
                actions[index] = .keep
            }
        }
        return restored
    }

    // MARK: Iconiq's stricter hiding rules

    private static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety", "hundred", "thousand", "million", "billion", "dozen",
    ]

    static func isNegation(_ word: String) -> Bool {
        let bare = CleanupNorm.call(word).replacingOccurrences(of: "\u{2019}", with: "'")
        return negations.contains(bare) || bare.hasSuffix("n't") || bare == "cant" || bare == "wont"
    }

    static func isNumber(_ word: String) -> Bool {
        if word.unicodeScalars.contains(where: CleanupProtectedTerms.isNumericScalar) {
            return true
        }
        return numberWords.contains(CleanupNorm.call(word))
    }

    /// Iconiq-only vetoes, applied after Hex safety: never hide negations or
    /// numbers, never hide a punctuation-only atom, and never hide the only
    /// surviving copy of a word through a restart, correction or opener
    /// deletion (fillers may still hide their sole occurrence).
    static func neverHide(words: [String], actions: inout [CleanupAction]) {
        var keptNorms = Set<String>()
        for (index, action) in actions.enumerated() where !action.isDelete {
            keptNorms.insert(CleanupNorm.call(words[index]))
        }
        for index in actions.indices where actions[index].isDelete {
            let word = words[index]
            let norm = CleanupNorm.call(word)
            if norm.isEmpty || isNegation(word) || isNumber(word) {
                actions[index] = .keep
                keptNorms.insert(norm)
                continue
            }
            guard actions[index] != .deleteFiller, !keptNorms.contains(norm) else { continue }
            actions[index] = .keep
            keptNorms.insert(norm)
        }
    }
}
