import Foundation

/// The two voice-match thresholds from the architecture, in one place.
/// These are unproven starting values.
public struct VoiceMatchConfig: Sendable, Equatable {
    /// Minimum cosine similarity for a suggestion.
    public var minimumCosine: Float
    /// How far the best voice must be above the next voice.
    public var minimumMargin: Float

    public init(minimumCosine: Float = 0.55, minimumMargin: Float = 0.08) {
        self.minimumCosine = minimumCosine.isFinite ? minimumCosine : 0.55
        self.minimumMargin = minimumMargin.isFinite ? minimumMargin : 0.08
    }

    public static let `default` = VoiceMatchConfig()
}

/// Pure cosine matching of an embedding against saved voices. No state.
public enum VoiceMatcher {
    /// Cosine similarity, or nil for empty/mismatched-length vectors,
    /// zero vectors, or non-finite elements.
    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for i in a.indices {
            let x = Double(a[i])
            let y = Double(b[i])
            guard x.isFinite, y.isFinite else { return nil }
            dot += x * y
            normA += x * x
            normB += y * y
        }
        guard normA > 0, normB > 0 else { return nil }
        let value = dot / (normA.squareRoot() * normB.squareRoot())
        return Float(min(1, max(-1, value)))
    }

    /// Best voice when its cosine is at least `config.minimumCosine` and at
    /// least `config.minimumMargin` above the next voice; otherwise nil.
    /// A single qualifying voice needs no margin. Voices with unusable
    /// embeddings (empty, mismatched length, zero, non-finite) are skipped.
    public static func bestMatch(
        embedding: [Float],
        among voices: [VoiceProfile],
        config: VoiceMatchConfig = .default
    ) -> VoiceProfile? {
        guard !embedding.isEmpty else { return nil }
        var best: (voice: VoiceProfile, score: Float)?
        var secondScore: Float?
        for voice in voices {
            guard let score = cosineSimilarity(embedding, voice.embedding) else { continue }
            if let current = best {
                if score > current.score {
                    secondScore = current.score
                    best = (voice, score)
                } else if secondScore == nil || score > secondScore! {
                    secondScore = score
                }
            } else {
                best = (voice, score)
            }
        }
        guard let best else { return nil }
        guard best.score >= config.minimumCosine else { return nil }
        if let secondScore, best.score - secondScore < config.minimumMargin { return nil }
        return best.voice
    }
}
