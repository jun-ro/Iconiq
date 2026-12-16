import AVFoundation
import CryptoKit
import Foundation
import IconiqCore
import UIKit
import Vision

public struct MediaPipelineConfig: Hashable, Sendable {
    public var fps: Int
    public var width: Int
    public var height: Int
    public var proofCheck: Bool
    public var minimumFreeBytes: Int64
    public var language: String?

    public init(
        fps: Int = 30, width: Int = 1920, height: Int = 1080, proofCheck: Bool = true,
        minimumFreeBytes: Int64 = 200_000_000, language: String? = nil
    ) {
        self.fps = max(1, fps); self.width = width; self.height = height
        self.proofCheck = proofCheck; self.minimumFreeBytes = minimumFreeBytes; self.language = language
    }

    /// Simulator tests encode software H.264 at 1080p; 10 fps keeps the end-to-end MP4 test
    /// fast while exercising the same pipeline (production default remains 30 fps).
    public static let testing = MediaPipelineConfig(fps: 10, proofCheck: false, minimumFreeBytes: 0)
}

/// Checkpoint written to `media/manifest.json` after every scene. A crash or cancel keeps it,
/// and the next `produce` call resumes from the scenes marked done.
public struct MediaManifest: Codable, Hashable, Sendable {
    public struct SceneRecord: Codable, Hashable, Sendable {
        public var id: String
        public var status: String // "narrated" | "rendered"
        public var duration: TimeInterval
        public var audioFiles: [String]
        public var stillFileName: String?

        public init(id: String, status: String, duration: TimeInterval, audioFiles: [String], stillFileName: String? = nil) {
            self.id = id; self.status = status; self.duration = duration
            self.audioFiles = audioFiles; self.stillFileName = stillFileName
        }
    }

    public var version: Int
    public var planHash: String
    /// Scenes lost while planning. `droppedScenes` adds the ones lost while rendering.
    public var droppedInPlan: Int?
    public var droppedScenes: Int
    public var warnings: [String]
    public var finished: Bool
    public var scenes: [SceneRecord]

    public init(version: Int = 1, planHash: String, droppedScenes: Int = 0, warnings: [String] = [],
                finished: Bool = false, scenes: [SceneRecord] = []) {
        self.version = version; self.planHash = planHash; self.droppedScenes = droppedScenes
        self.droppedInPlan = droppedScenes
        self.warnings = warnings; self.finished = finished; self.scenes = scenes
    }

    public func record(for id: String) -> SceneRecord? { scenes.first { $0.id == id } }
    public mutating func upsert(_ record: SceneRecord) {
        if let i = scenes.firstIndex(where: { $0.id == record.id }) { scenes[i] = record } else { scenes.append(record) }
    }
}

/// `MediaProducing` actor: plan -> narrate -> render per scene -> join, with stills, a resumable
/// manifest and a free-space check up front. One job runs at a time; others wait their turn.
public actor MediaPipeline: MediaProducing {
    private let store: any SessionStoring
    private let llm: any LLMCompleting
    private let narrator: any SentenceNarrating
    private let equations: any EquationRendering
    private let config: MediaPipelineConfig

    private var activeSession: UUID?
    private var activeTask: Task<Void, Never>?
    private var waiting: [UUID] = []
    private var cancelledSessions: Set<UUID> = []
    private var continuations: [UUID: [UUID: AsyncStream<MediaStage>.Continuation]] = [:]

    public init(
        store: any SessionStoring,
        llm: any LLMCompleting,
        narrator: (any SentenceNarrating)? = nil,
        equations: (any EquationRendering)? = nil,
        config: MediaPipelineConfig = MediaPipelineConfig()
    ) {
        self.store = store
        self.llm = llm
        self.narrator = narrator ?? SpeechNarrator()
        self.equations = equations ?? KaTeXEquationRenderer(cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("iconiq-equations"))
        self.config = config
    }

    // MARK: MediaProducing

    public func produce(session: UUID) async -> AsyncStream<MediaStage> {
        let token = UUID()
        let stream = AsyncStream<MediaStage> { continuation in
            self.continuations[session, default: [:]][token] = continuation
            continuation.onTermination = { _ in
                Task { await self.removeContinuation(session: session, token: token) }
            }
        }
        // Register before returning so an immediate pause cannot miss the job.
        startIfNeeded(session: session)
        return stream
    }

    public func cancel(session: UUID) async {
        if activeSession == session {
            cancelledSessions.insert(session)
            activeTask?.cancel()
        } else if let index = waiting.firstIndex(of: session) {
            waiting.remove(at: index)
            broadcast(.paused, session: session)
            finishStreams(session: session)
        }
    }

    private func removeContinuation(session: UUID, token: UUID) {
        continuations[session]?[token] = nil
        if continuations[session]?.isEmpty == true { continuations[session] = nil }
    }

    private func broadcast(_ stage: MediaStage, session: UUID) {
        guard let map = continuations[session] else { return }
        for continuation in map.values { continuation.yield(stage) }
    }

    private func finishStreams(session: UUID) {
        guard let map = continuations[session] else { return }
        continuations[session] = nil
        for continuation in map.values { continuation.finish() }
    }

    private func startIfNeeded(session: UUID) {
        // A second caller for the same session follows the job that is already there.
        if activeSession == session || waiting.contains(session) { return }
        waiting.append(session)
        startNext()
    }

    private func startNext() {
        guard activeSession == nil, !waiting.isEmpty else { return }
        let session = waiting.removeFirst()
        cancelledSessions.remove(session)
        activeSession = session
        activeTask = Task(priority: .utility) { await self.execute(session: session) }
    }

    // MARK: Job

    private struct Cancelled: Error {}

    private func execute(session: UUID) async {
        let outcome: MediaStage
        do {
            outcome = .finished(try await run(session: session))
        } catch {
            let stopped = error is Cancelled || Task.isCancelled || cancelledSessions.contains(session)
            outcome = stopped ? .paused : .failed(Self.message(for: error))
        }
        activeSession = nil
        activeTask = nil
        cancelledSessions.remove(session)
        broadcast(outcome, session: session)
        finishStreams(session: session)
        startNext()
    }

    /// Says what happened and what helps. These words are shown to the user as they are.
    static func message(for error: Error) -> String {
        switch error {
        case PipelineError.insufficientDiskSpace:
            return "There is not enough free space for a video. Free some space, then try again."
        case PipelineError.noValidScenes, ScenePlannerError.insufficientScenes:
            return "This lecture does not have enough clear content for a video yet."
        case ScenePlannerError.undecodable, LLMError.truncated, LLMError.invalidResponse:
            return "The model's lesson plan could not be read. Try again, or choose another model in Settings."
        case LLMError.notConfigured:
            return "No notes provider is set up. Add one in Settings to make videos."
        case LLMError.unauthorized:
            return "The provider refused the API key. Paste a new key in Settings."
        case LLMError.refused(let reason):
            return reason.isEmpty ? "The provider refused this request. Try another model in Settings." : reason
        case LLMError.rateLimited, LLMError.server:
            return "The provider is busy. Try again in a few minutes."
        case LLMError.offline:
            return "No internet. The video needs a connection to plan its scenes."
        case is NarratorError:
            return "The phone could not read the lesson aloud. Try again."
        default:
            return "The video could not be made. Try again."
        }
    }

    private func checkCancelled(_ session: UUID) throws {
        if Task.isCancelled || cancelledSessions.contains(session) { throw Cancelled() }
    }

    private func run(session: UUID) async throws -> MediaResult {
        let mediaDir = try await store.mediaDirectory(session)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try checkFreeSpace(in: mediaDir)

        let manifestURL = mediaDir.appendingPathComponent("manifest.json")
        let saved = Self.loadManifest(from: manifestURL)

        let segments = try await store.transcript(session)
        let notes = try await store.notes(session) ?? LectureNotes()

        // Finished jobs are free to repeat.
        if let saved, saved.finished,
           FileManager.default.fileExists(atPath: mediaDir.appendingPathComponent("video.mp4").path) {
            return Self.result(from: saved, plan: try await store.plan(session))
        }

        let plan: ScenePlan
        var manifest: MediaManifest
        if let found = saved, let savedPlan = try await store.plan(session), Self.planHash(savedPlan) == found.planHash {
            plan = savedPlan
            manifest = found
        } else {
            broadcast(.planning, session: session)
            let planned = try await ScenePlanner(llm: llm).plan(session: session, notes: notes, segments: segments)
            try checkCancelled(session)
            try await store.save(planned.plan, for: session)
            plan = planned.plan
            manifest = MediaManifest(planHash: Self.planHash(plan), droppedScenes: planned.droppedScenes)
        }
        manifest.warnings = []

        // The transcript may have changed since the plan was made: leave out scenes that no longer hold.
        let validation = ScenePlanValidator.validate(plan, segments: segments)
        let scenes = plan.scenes.filter { validation.validSceneIDs.contains($0.id) }
        guard !scenes.isEmpty else { throw PipelineError.noValidScenes }
        var dropped = (manifest.droppedInPlan ?? 0) + plan.scenes.count - scenes.count
        manifest.droppedScenes = dropped
        try Self.save(manifest, to: manifestURL)

        let audioDir = mediaDir.appendingPathComponent("audio", isDirectory: true)
        let stillsDir = mediaDir.appendingPathComponent("stills", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stillsDir, withIntermediateDirectories: true)

        // Typeset every equation now. WebKit may stop when the app is in the background, and the
        // renderer keeps finished tiles. A failure here shows up again, and is handled, per scene.
        for step in scenes.flatMap({ $0.content.equation?.steps ?? [] }) {
            try checkCancelled(session)
            _ = try? await equations.render(latex: step.latex)
        }

        let writer = VideoWriter(outputURL: mediaDir.appendingPathComponent("video.mp4"),
                                 width: config.width, height: config.height, fps: config.fps)
        try writer.start()
        do {
            var globalTime: TimeInterval = 0
            var stills: [MediaResult.Still] = []

            for (sceneIndex, scene) in scenes.enumerated() {
                try checkCancelled(session)
                func drop(_ reason: String) throws {
                    manifest.warnings.append("Dropped scene \(scene.id): \(reason)")
                    dropped += 1
                    manifest.droppedScenes = dropped
                    try Self.save(manifest, to: manifestURL)
                }
                // The number keeps names apart when two ids differ only in punctuation.
                let prefix = "\(sceneIndex + 1)-" + Self.sanitized(scene.id)
                broadcast(.narrating(done: sceneIndex, total: scenes.count), session: session)

                // Narration: reuse persisted per-sentence audio when the manifest says it is done.
                let sentenceAudios: [SentenceAudio]
                if let record = manifest.record(for: scene.id), record.status == "narrated" || record.status == "rendered",
                   let reused = Self.reusedAudio(record: record, in: audioDir) {
                    sentenceAudios = reused
                } else {
                    let narrated = try await narrator.narrate(sentences: scene.narration, into: audioDir,
                                                              prefix: prefix, language: config.language)
                    try checkCancelled(session)
                    sentenceAudios = narrated
                    manifest.upsert(MediaManifest.SceneRecord(
                        id: scene.id, status: "narrated", duration: 0,
                        audioFiles: narrated.map { $0.fileURL.lastPathComponent }))
                    try Self.save(manifest, to: manifestURL)
                }

                let timing = Self.timing(for: scene, durations: sentenceAudios.map(\.duration))

                // Equation tiles are rendered (and cached) before any frame of this scene is drawn.
                var tiles: [String: CGImage] = [:]
                if let eq = scene.content.equation {
                    do {
                        for step in eq.steps {
                            let tile = try await equations.render(latex: step.latex)
                            tiles[step.id] = tile
                        }
                    } catch {
                        try checkCancelled(session)
                        try drop("equation could not be typeset (\(error)).")
                        continue
                    }
                }

                broadcast(.rendering(done: sceneIndex, total: scenes.count), session: session)
                // Final still first (proof frame), then the frames themselves. A scene the
                // renderer rejects here is dropped before anything was appended for it.
                let still: CGImage
                do {
                    still = try SceneRenderer.finalStill(scene: scene, timing: timing, equationTiles: tiles)
                } catch {
                    try drop("\(error).")
                    continue
                }
                if config.proofCheck {
                    if let warning = Self.ocrWarning(for: scene, image: still) {
                        manifest.warnings.append(warning)
                    }
                }
                let stillName = prefix + ".png"
                let stillURL = stillsDir.appendingPathComponent(stillName)
                guard let png = UIImage(cgImage: still).pngData() else { throw PipelineError.stillFailed }
                try png.write(to: stillURL, options: .atomic)
                stills.append(MediaResult.Still(id: scene.id, fileName: "stills/" + stillName, altText: scene.altText))

                // Scenes start on a frame boundary, so frame times stay evenly spaced.
                let fps = Double(config.fps)
                let frameCount = max(1, Int(ceil(timing.duration * fps)))
                let sceneEnd = globalTime + Double(frameCount) / fps
                let clips = sentenceAudios.map {
                    VideoWriter.AudioClip(fileURL: $0.fileURL, start: globalTime + timing.start(ofSentence: $0.index))
                }
                var drawn: (image: CGImage, time: TimeInterval)?
                for frame in 0..<frameCount {
                    if frame % 30 == 0 {
                        try checkCancelled(session)
                        await Task.yield()
                    }
                    let t = Double(frame) / fps
                    try autoreleasepool {
                        let image: CGImage
                        if let drawn, SceneRenderer.isUnchanged(from: drawn.time, to: t, scene: scene, timing: timing) {
                            image = drawn.image
                        } else {
                            image = try SceneRenderer.render(scene: scene, timing: timing, time: t, equationTiles: tiles)
                            drawn = (image, t)
                        }
                        try writer.appendFrame(
                            image: image, presentationTime: CMTime(seconds: globalTime + t, preferredTimescale: 90_000),
                            progress: (Double(sceneIndex) + Double(frame + 1) / Double(frameCount)) / Double(scenes.count))
                    }
                    try writer.appendAudio(clips: clips, upTo: min(sceneEnd, globalTime + t + 0.25))
                }
                try writer.appendAudio(clips: clips, upTo: sceneEnd)
                writer.closeAudioFiles()
                globalTime = sceneEnd
                manifest.upsert(MediaManifest.SceneRecord(
                    id: scene.id, status: "rendered", duration: timing.duration,
                    audioFiles: sentenceAudios.map { $0.fileURL.lastPathComponent }, stillFileName: stillName))
                try Self.save(manifest, to: manifestURL)
            }
            guard !stills.isEmpty else { throw PipelineError.noValidScenes }

            let duration = try writer.finish()
            let finalURL = mediaDir.appendingPathComponent("video.mp4")
            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: writer.temporaryURL, to: finalURL)
            manifest.finished = true
            try Self.save(manifest, to: manifestURL)
            // The narration is inside the video now. Left-over files would only take space.
            try? FileManager.default.removeItem(at: audioDir)
            return MediaResult(videoFileName: "video.mp4", videoDuration: duration, stills: stills, droppedScenes: dropped)
        } catch {
            writer.cancel()
            throw error
        }
    }

    // MARK: Helpers

    private enum PipelineError: Error, Equatable {
        case noValidScenes
        case insufficientDiskSpace(bytes: Int64)
        case stillFailed
    }

    private func checkFreeSpace(in directory: URL) throws {
        guard config.minimumFreeBytes > 0 else { return }
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = values?.volumeAvailableCapacityForImportantUsage ?? Int64(values?.volumeAvailableCapacity ?? 0)
        if free > 0 && free < config.minimumFreeBytes {
            throw PipelineError.insufficientDiskSpace(bytes: free)
        }
    }

    static func planHash(_ plan: ScenePlan) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(plan)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sanitized(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics
        var out = ""
        for ch in id {
            if ch.unicodeScalars.allSatisfy({ allowed.contains($0) }) { out.append(ch) } else { out.append("-") }
        }
        return out.isEmpty ? "scene" : out
    }

    static func loadManifest(from url: URL) -> MediaManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MediaManifest.self, from: data)
    }

    static func save(_ manifest: MediaManifest, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: url, options: .atomic)
    }

    /// When each sentence starts. A recall check leaves a real pause between question and answer,
    /// so there is time to think.
    static func timing(for scene: TeachingScene, durations: [TimeInterval]) -> SceneTiming {
        let isCheck = scene.content.check != nil
        let answer = isCheck ? SceneRenderer.answerSentence(in: scene) : nil
        var starts: [TimeInterval] = []
        var cursor: TimeInterval = 0.3
        for (index, duration) in durations.enumerated() {
            if index == answer { cursor += 2.5 }
            starts.append(cursor)
            cursor += duration + 0.15
        }
        let tail: TimeInterval = isCheck ? (answer == nil ? 2.5 + SceneRenderer.answerHold : 2.5) : 0.9
        return SceneTiming(duration: cursor + tail, sentenceStarts: starts)
    }

    static func result(from manifest: MediaManifest, plan: ScenePlan?) -> MediaResult {
        let altByID = Dictionary((plan?.scenes ?? []).map { ($0.id, $0.altText) }, uniquingKeysWith: { first, _ in first })
        let stills = manifest.scenes.compactMap { record -> MediaResult.Still? in
            guard let name = record.stillFileName else { return nil }
            return MediaResult.Still(id: record.id, fileName: "stills/" + name, altText: altByID[record.id] ?? "")
        }
        return MediaResult(videoFileName: "video.mp4", videoDuration: manifest.scenes.map(\.duration).reduce(0, +),
                           stills: stills, droppedScenes: manifest.droppedScenes)
    }

    static func reusedAudio(record: MediaManifest.SceneRecord, in audioDir: URL) -> [SentenceAudio]? {
        guard !record.audioFiles.isEmpty else { return nil }
        var out: [SentenceAudio] = []
        for (i, name) in record.audioFiles.enumerated() {
            let url = audioDir.appendingPathComponent(name)
            guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
            let duration = Double(file.length) / file.fileFormat.sampleRate
            out.append(SentenceAudio(index: i, text: "", spokenText: "", fileURL: url, duration: duration))
        }
        return out
    }

    /// Vision OCR proof check: warns (once, in the manifest) when the recogniser reads almost none
    /// of the scene's own words. It never loops and never blocks on its own — worst case the still
    /// is exported with a warning, matching "warns or drops, never loops".
    static func ocrWarning(for scene: TeachingScene, image: CGImage) -> String? {
        let expected = expectedTokens(scene)
        guard !expected.isEmpty else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        } catch {
            return "Scene \(scene.id): OCR proof check could not run (\(error.localizedDescription))."
        }
        let recognized = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").lowercased()
        guard !recognized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Scene \(scene.id): OCR proof check read no text from the proof frame."
        }
        let hits = expected.filter { recognized.contains($0) }.count
        if Double(hits) / Double(expected.count) < 0.3 {
            return "Scene \(scene.id): OCR proof check read only \(hits) of \(expected.count) expected words; check the still."
        }
        return nil
    }

    static func expectedTokens(_ scene: TeachingScene) -> [String] {
        var texts = [scene.heading]
        let c = scene.content
        if let b = c.bullets { texts += b.map(\.text) }
        if let t = c.timeline { texts += t.flatMap { [$0.text, $0.label ?? ""] } }
        if let f = c.flow { texts += f.nodes.map(\.text) }
        if let g = c.graph { texts += [g.xLabel, g.yLabel] + g.series.map(\.label) }
        if let t = c.comparison { texts += t.columns + t.rows.flatMap(\.cells) }
        if let e = c.equation { texts += [e.problem, e.answer] }
        if let ch = c.check { texts += [ch.question, ch.answer] }
        var tokens: [String] = []
        for text in texts {
            for word in text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
                let token = String(word)
                if token.count >= 3, !tokens.contains(token) { tokens.append(token) }
            }
        }
        return tokens
    }
}
