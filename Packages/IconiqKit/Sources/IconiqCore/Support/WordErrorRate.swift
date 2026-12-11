import Foundation

/// Word error rate between a reference transcript and a hypothesis transcript.
///
/// Both strings are normalized first: lowercased, punctuation removed, and
/// split on whitespace. The rate is (substitutions + deletions + insertions)
/// divided by the number of reference words, computed with the classic
/// word-level Levenshtein dynamic program.
public enum WordErrorRate {

    public struct Result: Sendable, Equatable {
        /// (substitutions + deletions + insertions) / reference word count.
        /// When the reference is empty this is 0 for an empty hypothesis and
        /// 1 for a non-empty one.
        public let rate: Double
        public let substitutions: Int
        public let deletions: Int
        public let insertions: Int
        public let referenceWordCount: Int

        public init(rate: Double, substitutions: Int, deletions: Int, insertions: Int, referenceWordCount: Int) {
            self.rate = rate
            self.substitutions = substitutions
            self.deletions = deletions
            self.insertions = insertions
            self.referenceWordCount = referenceWordCount
        }
    }

    public static func compute(reference: String, hypothesis: String) -> Result {
        let ref = normalize(reference)
        let hyp = normalize(hypothesis)

        if ref.isEmpty {
            let rate = hyp.isEmpty ? 0.0 : 1.0
            return Result(
                rate: rate, substitutions: 0, deletions: 0,
                insertions: hyp.count, referenceWordCount: 0)
        }

        // distances[i][j] = edit distance between ref.prefix(i) and hyp.prefix(j)
        var distances = [[Int]](repeating: [Int](repeating: 0, count: hyp.count + 1), count: ref.count + 1)
        for i in 0...ref.count { distances[i][0] = i }
        for j in 0...hyp.count { distances[0][j] = j }

        // stride(through:) is empty when the hypothesis is empty, where
        // 1...0 would trap.
        for i in stride(from: 1, through: ref.count, by: 1) {
            for j in stride(from: 1, through: hyp.count, by: 1) {
                let substitutionCost = ref[i - 1] == hyp[j - 1] ? 0 : 1
                distances[i][j] = min(
                    distances[i - 1][j] + 1,       // deletion
                    distances[i][j - 1] + 1,       // insertion
                    distances[i - 1][j - 1] + substitutionCost)
            }
        }

        // Backtrack one optimal alignment to split the distance into
        // substitutions, deletions and insertions.
        var substitutions = 0
        var deletions = 0
        var insertions = 0
        var i = ref.count
        var j = hyp.count
        while i > 0 || j > 0 {
            if i > 0, j > 0, ref[i - 1] == hyp[j - 1], distances[i][j] == distances[i - 1][j - 1] {
                i -= 1
                j -= 1
            } else if i > 0, j > 0, distances[i][j] == distances[i - 1][j - 1] + 1 {
                substitutions += 1
                i -= 1
                j -= 1
            } else if i > 0, distances[i][j] == distances[i - 1][j] + 1 {
                deletions += 1
                i -= 1
            } else {
                insertions += 1
                j -= 1
            }
        }

        let errors = substitutions + deletions + insertions
        return Result(
            rate: Double(errors) / Double(ref.count),
            substitutions: substitutions,
            deletions: deletions,
            insertions: insertions,
            referenceWordCount: ref.count)
    }

    /// Lowercase, drop every character that is not a letter, digit or space,
    /// then split on whitespace.
    public static func normalize(_ text: String) -> [String] {
        let lowered = text.lowercased()
        var kept = String.UnicodeScalarView()
        for scalar in lowered.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || CharacterSet.decimalDigits.contains(scalar) || scalar == " " {
                kept.append(scalar)
            } else {
                kept.append(" ")
            }
        }
        return String(kept).split(separator: " ").map(String.init)
    }
}
