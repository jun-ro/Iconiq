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
    public var droppedScenes: Int
    public var warnings: [String]
    public var finished: Bool
    public var scenes: [SceneRecord]

    public init(version: Int = 1, planHash: String, droppedScenes: Int = 0, warnings: [String] = [],
                finished: Bool = false, scenes: [SceneRecord] = []) {
        self.version = version; self.planHash = planHash; self.droppedScenes = droppedScenes
        self.warnings = warnings; self.finished = finished; self.scenes = scenes
    }

    public func record(for id: String) -> SceneRecord? { scenes.first { $0.id == id } }
    public mutating func upsert(_ record: SceneRecord) {
        if let i = scenes.firstIndex(where: { $0.id == record.id }) { scenes[i] = record } else { scenes.append(record) }
    }
}

/// `MediaProducing` actor: plan -> narrate -> render per scene -> join, with stills, a resumable
/// manifest, a free-space check up front, and at most one job at a time.
public actor MediaPipeline: MediaProducing {
    private let store: any SessionStoring
    private let llm: any LLMCompleting
    private let narrator: any SentenceNarrating
    private let equations: any EquationRendering
    private let config: MediaPipelineConfig

    private var activeSession: UUID?
    private var activeTask: Task<Void, Never>?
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
        return AsyncStream { continuation in
            self.continuations[session, default: [:]][token] = continuation
            continuation.onTermination = { _ in
                Task { await self.removeContinuation(session: session, token: token) }
            }
            Task { await self.startIfNeeded(session: session) }
        }
    }

    public func cancel(session: UUID) async {
        cancelledSessions.insert(session)
        activeTask?.cancel()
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

    private func startIfNeeded(session: UUID) async {
        if activeSession == session { return } // attach: existing job keeps running for this stream too
        if let active = activeSession, active != session {
            broadcast(.failed("Another media job is already running."), session: session)
            finishStreams(session: session)
            return
        }
        cancelledSessions.remove(session)
        activeSession = session
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.execute(session: session)
        }
    }

    // MARK: Job

    private struct Cancelled: Error {}

    private func execute(session: UUID) async {
        defer {
            activeSession = nil
            activeTask = nil
        }
        do {
            let result = try await run(session: session)
            broadcast(.finished(result), session: session)
        } catch is Cancelled {
            broadcast(.paused, session: session)
        } catch let error as ScenePlannerError {
            broadcast(.failed("Planning failed: \(error)"), session: session)
        } catch {
            if Task.isCancelled || cancelledSessions.contains(session) {
                broadcast(.paused, session: session)
            } else {
                broadcast(.failed(String(describing: error)), session: session)
            }
        }
        finishStreams(session: session)
    }

    private func checkCancelled(_ session: UUID) throws {
        if Task.isCancelled || cancelledSessions.contains(session) { throw Cancelled() }
    }

    private func run(session: UUID) async throws -> MediaResult {
        let mediaDir = try await store.mediaDirectory(session)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try checkFreeSpace(in: mediaDir)

        let manifestURL = mediaDir.appendingPathComponent("manifest.json")
        var manifest = Self.loadManifest(from: manifestURL)

        let segments = try await store.transcript(session)
        let notes = try await store.notes(session) ?? LectureNotes()

        // Finished jobs are free to repeat.
        if let manifest, manifest.finished,
           FileManager.default.fileExists(atPath: mediaDir.appendingPathComponent("video.mp4").path) {
            let result = Self.result(from: manifest, mediaDir: mediaDir, plan: try await store.plan(session))
            return result
        }

        let plan: ScenePlan
        var dropped = manifest?.droppedScenes ?? 0
        if let manifest, let saved = try await store.plan(session), Self.planHash(saved) == manifest.planHash {
            plan = saved
        } else {
            broadcast(.planning, session: session)
            let planner = ScenePlanner(llm: llm)
            let planned = try await planner.plan(session: session, notes: notes, segments: segments)
            try checkCancelled(session)
            try await store.save(planned.plan, for: session)
            plan = planned.plan
            dropped = planned.droppedScenes
            manifest = MediaManifest(planHash: Self.planHash(plan), droppedScenes: dropped)
        }
        guard var manifest else { throw Cancelled() }
        manifest.planHash = Self.planHash(plan)

        // Re-validate the (possibly resumed) plan; scenes that fail now are dropped, never looped on.
        let validation = ScenePlanValidator.validate(plan, segments: segments)
        var scenes = plan.scenes.filter { validation.validSceneIDs.contains($0.id) }
        if scenes.count < plan.scenes.count {
            dropped += plan.scenes.count - scenes.count
            manifest.warnings.append("Dropped \(plan.scenes.count - scenes.count) scene(s) that failed validation on resume.")
        }
        guard !scenes.isEmpty else {
            throw PipelineError.noValidScenes
        }
        manifest.droppedScenes = dropped
        Self.save(manifest, to: manifestURL)

        let audioDir = mediaDir.appendingPathComponent("audio", isDirectory: true)
        let stillsDir = mediaDir.appendingPathComponent("stills", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stillsDir, withIntermediateDirectories: true)

        let writer = VideoWriter(outputURL: mediaDir.appendingPathComponent("video.mp4"),
                                 width: config.width, height: config.height, fps: config.fps)
        try writer.start()
        do {
            var globalTime: TimeInterval = 0
            var stills: [MediaResult.Still] = []

            for (sceneIndex, scene) in scenes.enumerated() {
                try checkCancelled(session)
                let prefix = Self.sanitized(scene.id)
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
                    Self.save(manifest, to: manifestURL)
                }

                var starts: [TimeInterval] = []
                var cursor: TimeInterval = 0
                for audio in sentenceAudios { starts.append(cursor); cursor += audio.duration }
                let isCheck = scene.content.check != nil
                let tail: TimeInterval = isCheck ? 2.2 : 0.9 // recall answers land after a real pause
                let timing = SceneTiming(duration: cursor + tail, sentenceStarts: starts)

                // Equation tiles are rendered (and cached) before any frame of this scene is drawn.
                var tiles: [String: CGImage] = [:]
                if let eq = scene.content.equation {
                    do {
                        for step in eq.steps {
                            let tile = try await equations.render(latex: step.latex)
                            tiles[step.id] = tile
                        }
                    } catch {
                        manifest.warnings.append("Dropped scene \(scene.id): equation rendering failed (\(error)).")
                        manifest.droppedScenes += 1
                        dropped += 1
                        Self.save(manifest, to: manifestURL)
                        continue
                    }
                }

                broadcast(.rendering(done: sceneIndex, total: scenes.count), session: session)
                // Final still first (proof frame), then the frames themselves. A scene the
                // renderer rejects here is dropped before anything was appended for it.
                let still: CGImage
                do {
                    still = try SceneRenderer.finalStill(scene: scene, timing: timing, sceneIndex: sceneIndex,
                                                         sceneCount: scenes.count, equationTiles: tiles)
                } catch {
                    manifest.warnings.append("Dropped scene \(scene.id): \(error).")
                    manifest.droppedScenes += 1
                    dropped += 1
                    Self.save(manifest, to: manifestURL)
                    continue
                }
                if config.proofCheck {
                    if let warning = Self.ocrWarning(for: scene, image: still) {
                        manifest.warnings.append(warning)
                    }
                }
                let stillName = prefix + ".png"
                let stillURL = stillsDir.appendingPathComponent(stillName)
                if let data = UIImage(cgImage: still).pngData() {
                    try data.write(to: stillURL, options: .atomic)
                }
                stills.append(MediaResult.Still(id: scene.id, fileName: "stills/" + stillName, altText: scene.altText))

                let frameCount = max(1, Int(ceil(timing.duration * Double(config.fps))))
                var lastImage: CGImage?
                var lastImageTime: TimeInterval = -1
                // Audio is fed in slices alongside the frames (0.25 s lookahead): AVAssetWriter
                // stalls either input when the other runs far ahead of the shared timeline.
                var audioCursors: [Int: TimeInterval] = [:]
                func feedAudio(upTo sceneTime: TimeInterval) throws {
                    for audio in sentenceAudios {
                        let sentenceStart = timing.start(ofSentence: audio.index)
                        let cursor = audioCursors[audio.index] ?? 0
                        let target = min(audio.duration, max(0, sceneTime - sentenceStart))
                        if target > cursor + 0.001 {
                            try writer.appendAudio(
                                fileURL: audio.fileURL,
                                at: CMTime(seconds: globalTime + sentenceStart + cursor, preferredTimescale: 600),
                                startOffset: cursor, duration: target - cursor)
                            audioCursors[audio.index] = target
                        }
                    }
                }
                for frame in 0..<frameCount {
                    if frame % 30 == 0 {
                        try checkCancelled(session)
                        await Task.yield()
                    }
                    let t = Double(frame) / Double(config.fps)
                    let image: CGImage
                    if let lastImage, Self.canReuse(lastImageAt: lastImageTime, now: t, scene: scene, timing: timing) {
                        image = lastImage
                    } else {
                        image = try autoreleasepool {
                            try SceneRenderer.render(scene: scene, timing: timing, time: t,
                                                     sceneIndex: sceneIndex, sceneCount: scenes.count, equationTiles: tiles)
                        }
                        lastImage = image
                        lastImageTime = t
                    }
                    try autoreleasepool {
                        try writer.appendFrame(image: image, presentationTime: CMTime(seconds: globalTime + t, preferredTimescale: 600))
                    }
                    try feedAudio(upTo: t + 0.25)
                }
                try feedAudio(upTo: timing.duration + 1)
                globalTime += timing.duration
                manifest.upsert(MediaManifest.SceneRecord(
                    id: scene.id, status: "rendered", duration: timing.duration,
                    audioFiles: sentenceAudios.map { $0.fileURL.lastPathComponent }, stillFileName: stillName))
                manifest.droppedScenes = dropped
                Self.save(manifest, to: manifestURL)
            }

            let duration = try writer.finish()
            let finalURL = mediaDir.appendingPathComponent("video.mp4")
            if FileManager.default.fileExists(atPath: finalURL.path) {
                try FileManager.default.removeItem(at: finalURL)
            }
            try FileManager.default.moveItem(at: writer.temporaryURL, to: finalURL)
            manifest.finished = true
            manifest.droppedScenes = dropped
            Self.save(manifest, to: manifestURL)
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

    static func save(_ manifest: MediaManifest, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(manifest) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func result(from manifest: MediaManifest, mediaDir: URL, plan: ScenePlan?) -> MediaResult {
        let altByID = Dictionary(uniqueKeysWithValues: (plan?.scenes ?? []).map { ($0.id, $0.altText) })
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

    /// True when nothing animates between `lastImageAt` and `now`: no reveal starts in between and
    /// the last reveal's 0.45 s ease has finished.
    static func canReuse(lastImageAt: TimeInterval, now: TimeInterval, scene: TeachingScene, timing: SceneTiming) -> Bool {
        var revealTimes: [TimeInterval] = []
        for reveal in scene.reveals { revealTimes.append(timing.start(ofSentence: reveal.sentence)) }
        if scene.content.check != nil, !scene.reveals.contains(where: { $0.element == "answer" }) {
            let lastStart = timing.sentenceStarts.last ?? 0
            revealTimes.append(lastStart + 1.0)
        }
        for start in revealTimes {
            if now >= start && lastImageAt < start + 0.45 { return false }
        }
        return now - lastImageAt < 1.0 || revealTimes.isEmpty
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
