import Foundation

/// Finds filler words, stutters and abandoned phrases. It only hides words and never writes new ones,
/// so the stored transcript stays complete.
public protocol SpeechCleaning: Sendable {
    func prepare() async throws
    /// Indices into `segment.words` that the interface may hide. Empty when unsure.
    func hiddenWords(in segment: TranscriptSegment, engine: SpeechEngineID) async throws -> Set<Int>
}
