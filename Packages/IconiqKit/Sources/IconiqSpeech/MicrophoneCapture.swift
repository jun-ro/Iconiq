import AudioToolbox
import AVFoundation
import Foundation
import IconiqCore

/// Microphone capture: `AVAudioEngine` tap -> 16 kHz mono Float32 chunks
/// with absolute `startSample` (pauses excluded).
///
/// The realtime tap callback does almost nothing: it copies the incoming
/// buffer (a `memcpy`) and enqueues it on a bounded serial queue. Sample
/// conversion, metering, file writing and stream yields all happen on that
/// queue, never on the audio thread.
///
/// Events:
/// - audio chunks carry a `startSample` that counts only recorded samples;
///   pausing the engine does not advance it;
/// - level is emitted about 10 times per second while chunks flow;
/// - interruptions, route changes, engine configuration changes and media
///   services resets stop/restart the engine and surface as events.
///
/// Safety audio: when a URL is given, converted audio is always written
/// there too, independently of any speech engine, so a failed engine (or
/// an app crash) never loses the recording. The container is
/// crash-tolerant: a `.caf` URL gets one linear-PCM CAF file (readable up
/// to the last write after a crash); any other URL is treated
/// as a directory receiving rolling 30-second AAC segments
/// (`segment-000000.m4a`, …), each closed before the next begins, so a
/// crash loses at most the open segment. A file failure disables file
/// writing only; capture continues.
public final class MicrophoneCapture: AudioCapturing, @unchecked Sendable {
    /// Maximum buffers waiting for conversion (roughly a few seconds).
    static let maxQueuedBuffers = 32
    /// Samples of converted audio between level events (~50 ms at 16 kHz).
    static let levelEverySamples = 800

    private let audioFileURL: URL?
    private let safetyWriter: SafetyAudioWriter?
    private let lock = NSLock()

    private var engine = AVAudioEngine()
    private var converter = Mono16kConverter()
    private var continuation: AsyncThrowingStream<CaptureEvent, Error>.Continuation?
    private var started = false
    private var userPaused = false
    private var interrupted = false
    private var canRestartPausedEngine = false
    private var restartPending = false
    private var clock = SampleClock()
    private var samplesSinceLevel = 0
    private var queuedBuffers: [AVAudioPCMBuffer] = []
    private var observers: [NSObjectProtocol] = []

    private let convertQueue = DispatchQueue(label: "iconiq.speech.capture.convert", qos: .userInitiated)

    public init(audioFileURL: URL? = nil) {
        self.audioFileURL = audioFileURL
        self.safetyWriter = audioFileURL.map { SafetyAudioWriter(url: $0) }
    }

    /// Safety audio into rolling 30-second AAC segments in a directory.
    public convenience init(safetyAudioDirectory: URL) {
        self.init(audioFileURL: safetyAudioDirectory)
    }

    // MARK: - AudioCapturing

    public func start() async throws -> AsyncThrowingStream<CaptureEvent, Error> {
        let granted = await Self.requestPermission()
        guard granted else { throw SpeechError.microphoneDenied }

        lock.lock()
        if started {
            lock.unlock()
            throw SpeechError.engineUnavailable
        }
        started = true
        userPaused = false
        interrupted = false
        lock.unlock()

        // The conversion queue behind this stream is bounded (oldest
        // buffer dropped); the stream itself must not drop audio events.
        let stream = AsyncThrowingStream<CaptureEvent, Error>(bufferingPolicy: .unbounded) { continuation in
            lock.lock()
            self.continuation = continuation
            lock.unlock()
        }

        do {
            try configureSession()
            try startEngine()
            installObservers()
        } catch {
            lock.lock()
            started = false
            userPaused = false
            lock.unlock()
            continuation?.finish(throwing: SpeechErrorMapping.map(error))
            lock.lock()
            continuation = nil
            lock.unlock()
            throw SpeechErrorMapping.map(error)
        }
        return stream
    }

    public func pause() async {
        lock.lock()
        guard !userPaused else { lock.unlock(); return }
        canRestartPausedEngine = !interrupted && engine.isRunning
        userPaused = true
        let engine = self.engine
        lock.unlock()
        engine.pause()
    }

    public func resume() async throws {
        let granted = await Self.requestPermission()
        guard granted else { throw SpeechError.microphoneDenied }
        lock.lock()
        guard started else {
            lock.unlock()
            throw SpeechError.engineUnavailable
        }
        let pausedEngine = canRestartPausedEngine && !interrupted ? engine : nil
        canRestartPausedEngine = false
        userPaused = false
        interrupted = false
        lock.unlock()
        // Keep the input tap and prepared graph for ordinary pauses.
        if let pausedEngine {
            do {
                try pausedEngine.start()
                return
            } catch {
                // A route change can invalidate the graph before its notification arrives.
                pausedEngine.stop()
            }
        }
        do {
            try configureSession()
            try startEngine()
        } catch {
            // A call may still hold the microphone. Treat it as an
            // interruption, so recording starts again when it can.
            lock.lock()
            interrupted = true
            lock.unlock()
            throw SpeechErrorMapping.map(error)
        }
    }

    public func stop() async {
        lock.lock()
        guard started || continuation != nil else {
            lock.unlock()
            return
        }
        userPaused = true
        let engine = self.engine
        let observers = self.observers
        self.observers = []
        lock.unlock()

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        // The last buffers hold the end of the last sentence.
        convertQueue.sync {
            while self.drainOne() {}
            self.safetyWriter?.close()
        }
        lock.lock()
        started = false
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.finish()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Permission & session

    static func requestPermission() async -> Bool {
        if #available(iOS 17, *) {
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        }
        return await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // `.default` mode and no voice processing: far-field lectures should
        // reach the models with a measurement-clean signal.
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)
    }

    // MARK: - Engine lifecycle (call on any queue; engine ops are serialised by lock where needed)

    /// Always a new engine: one that lived through a route change can keep the
    /// old hardware format, and installing a tap with it crashes the app.
    private func startEngine() throws {
        let engine = AVAudioEngine()
        lock.lock()
        let old = self.engine
        self.engine = engine
        lock.unlock()
        old.inputNode.removeTap(onBus: 0)
        old.stop()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw SpeechError.engineUnavailable
        }
        // A nil format means "whatever the hardware delivers"; the converter
        // adapts to each buffer.
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, _ in
            self?.handleTap(buffer: buffer)
        }
        try engine.start()

        // Pause or stop may have arrived while this engine was starting.
        lock.lock()
        let unwanted = userPaused || !started
        lock.unlock()
        if unwanted { engine.stop() }
    }

    /// Restarts after a hardware change. Several notifications arrive for one
    /// change, so they are combined, and nothing happens while the engine still
    /// runs. A Bluetooth switch can fail for a moment, so it tries for 10 s.
    private func restartEngine(force: Bool = false, attempt: Int = 0) {
        lock.lock()
        guard started, !userPaused, !interrupted, !restartPending || attempt > 0 else {
            lock.unlock()
            return
        }
        restartPending = true
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.2 : 0.5)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldRun = self.started && !self.userPaused && !self.interrupted
                && (force || attempt > 0 || !self.engine.isRunning)
            if !shouldRun { self.restartPending = false }
            self.lock.unlock()
            guard shouldRun else { return }
            do {
                try self.configureSession()
                try self.startEngine()
                self.lock.lock()
                self.restartPending = false
                self.lock.unlock()
            } catch {
                guard attempt >= 20 else {
                    self.restartEngine(force: force, attempt: attempt + 1)
                    return
                }
                self.lock.lock()
                self.restartPending = false
                let continuation = self.continuation
                self.lock.unlock()
                continuation?.finish(throwing: SpeechErrorMapping.map(error))
            }
        }
    }

    /// Starts again after a call or another app took the microphone. When iOS
    /// refuses, the session stays interrupted and the next chance tries again.
    private func recoverFromInterruption() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldResume = self.started && !self.userPaused && self.interrupted
            self.lock.unlock()
            guard shouldResume else { return }
            do {
                try self.configureSession()
                try self.startEngine()
            } catch {
                return
            }
            self.lock.lock()
            self.interrupted = false
            let continuation = self.continuation
            self.lock.unlock()
            _ = continuation?.yield(.resumed)
        }
    }

    // MARK: - Tap (realtime) and conversion queue

    private func handleTap(buffer: AVAudioPCMBuffer) {
        // Realtime thread: copy bytes and enqueue. No conversion, no I/O,
        // no allocation beyond the one buffer copy.
        guard let copy = Self.copyBuffer(buffer) else { return }
        lock.lock()
        if queuedBuffers.count >= Self.maxQueuedBuffers {
            queuedBuffers.removeFirst()
        }
        queuedBuffers.append(copy)
        lock.unlock()
        convertQueue.async { [weak self] in
            self?.drainOne()
        }
    }

    /// Returns false when nothing was waiting.
    @discardableResult
    private func drainOne() -> Bool {
        lock.lock()
        guard started, !queuedBuffers.isEmpty else {
            lock.unlock()
            return false
        }
        let buffer = queuedBuffers.removeFirst()
        lock.unlock()

        let samples = converter.convert(buffer)
        guard !samples.isEmpty else { return true }

        lock.lock()
        let start = clock.takeStart(count: samples.count)
        let continuation = self.continuation
        lock.unlock()

        let chunk = AudioChunk(samples: samples, startSample: start)
        _ = continuation?.yield(.audio(chunk))

        lock.lock()
        samplesSinceLevel += samples.count
        let shouldEmitLevel = samplesSinceLevel >= Self.levelEverySamples
        if shouldEmitLevel { samplesSinceLevel = 0 }
        lock.unlock()
        if shouldEmitLevel {
            _ = continuation?.yield(.level(AudioMath.displayLevel(for: samples)))
        }

        safetyWriter?.write(samples: samples, startSample: start)
        return true
    }

    private static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        if let source = buffer.floatChannelData, let destination = copy.floatChannelData {
            for channel in 0..<channels {
                memcpy(destination[channel], source[channel], frames * MemoryLayout<Float>.size)
            }
            return copy
        }
        if let source = buffer.int16ChannelData, let destination = copy.int16ChannelData {
            for channel in 0..<channels {
                memcpy(destination[channel], source[channel], frames * MemoryLayout<Int16>.size)
            }
            return copy
        }
        // Other hardware formats are dropped rather than risking a slow
        // generic path on the realtime thread.
        return nil
    }

    // MARK: - Safety audio (see SafetyAudioWriter below)

    // MARK: - Notifications

    private func installObservers() {
        let center = NotificationCenter.default
        var newObservers: [NSObjectProtocol] = []

        newObservers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] note in
            self?.handleInterruption(note: note)
        })
        newObservers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] note in
            self?.handleRouteChange(note: note)
        })
        newObservers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
            self?.handleMediaServicesReset()
        })
        newObservers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { [weak self] note in
            self?.handleConfigurationChange(note: note)
        })
        // iOS can refuse to restart the microphone while the app is in the
        // background. Opening the app is the next chance.
        newObservers.append(center.addObserver(forName: Notification.Name("UIApplicationDidBecomeActiveNotification"), object: nil, queue: nil) { [weak self] _ in
            self?.recoverFromInterruption()
        })

        lock.lock()
        observers.append(contentsOf: newObservers)
        lock.unlock()
    }

    private func handleInterruption(note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            lock.lock()
            interrupted = true
            let engine = self.engine
            let continuation = self.continuation
            lock.unlock()
            engine.stop()
            _ = continuation?.yield(.interrupted)
        case .ended:
            // Also without `.shouldResume`: that hint is for music. A lecture
            // recorder that stays silent after a call loses the lecture.
            recoverFromInterruption()
        @unknown default:
            break
        }
    }

    private func handleRouteChange(note: Notification) {
        let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
        let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
        let label: String
        switch reason {
        case .oldDeviceUnavailable: label = "oldDeviceUnavailable"
        case .newDeviceAvailable: label = "newDeviceAvailable"
        case .categoryChange: label = "categoryChange"
        case .override: label = "override"
        case .wakeFromSleep: label = "wakeFromSleep"
        case .noSuitableRouteForCategory: label = "noSuitableRouteForCategory"
        case .routeConfigurationChange: label = "routeConfigurationChange"
        @unknown default: label = "unknown(\(reasonRaw))"
        }
        lock.lock()
        canRestartPausedEngine = false
        let continuation = self.continuation
        lock.unlock()
        _ = continuation?.yield(.routeChanged(label))
        restartEngine()
    }

    private func handleConfigurationChange(note: Notification) {
        lock.lock()
        guard (note.object as? AVAudioEngine) === engine else {
            lock.unlock()
            return
        }
        canRestartPausedEngine = false
        let continuation = self.continuation
        lock.unlock()
        _ = continuation?.yield(.routeChanged("engineConfigurationChange"))
        restartEngine()
    }

    private func handleMediaServicesReset() {
        lock.lock()
        canRestartPausedEngine = false
        let continuation = self.continuation
        lock.unlock()
        _ = continuation?.yield(.routeChanged("mediaServicesReset"))
        restartEngine(force: true)
    }
}

/// Crash-tolerant safety audio writer. Called from the capture conversion
/// queue only. A `.caf` URL produces a single linear-PCM CAF file; any
/// other URL is a directory for rolling 30-second AAC segments. Completed
/// segments are closed files; a crash loses at most the open segment.
/// Any failure disables writing (capture continues).
final class SafetyAudioWriter: @unchecked Sendable {
    static let segmentSeconds: TimeInterval = 30
    static let segmentSamples = Int(segmentSeconds) * AudioChunk.sampleRate

    private let url: URL
    private let isCAF: Bool
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var caf: CAFWriter?
    private var segmentIndex = 0
    private var samplesInSegment = 0
    private var disabled = false

    init(url: URL) {
        self.url = url
        self.isCAF = url.pathExtension.lowercased() == "caf"
    }

    /// Segment index that would contain an absolute start sample.
    static func segmentIndex(forStartSample startSample: Int64) -> Int {
        Int(max(0, startSample) / Int64(segmentSamples))
    }

    static func segmentName(index: Int) -> String {
        String(format: "segment-%06d.m4a", index)
    }

    /// Ordered segment files in a safety directory (completed and open).
    static func segmentURLs(in directory: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        return items.filter { $0.lastPathComponent.hasPrefix("segment-") && $0.pathExtension == "m4a" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func write(samples: [Float], startSample: Int64) {
        guard !samples.isEmpty else { return }
        lock.lock()
        if disabled {
            lock.unlock()
            return
        }
        if isCAF {
            do {
                let writer = try caf ?? CAFWriter(url: url)
                caf = writer
                try writer.append(samples)
            } catch {
                disabled = true
                caf = nil
            }
            lock.unlock()
            return
        }
        do {
            if file == nil {
                file = try openNext()
                samplesInSegment = 0
            }
            guard let file, let buffer = makeBuffer(samples: samples, format: file.processingFormat) else {
                disabled = true
                lock.unlock()
                return
            }
            try file.write(from: buffer)
            samplesInSegment += samples.count
            if samplesInSegment >= Self.segmentSamples {
                self.file = nil
                segmentIndex += 1
                samplesInSegment = 0
            }
        } catch {
            disabled = true
            file = nil
        }
        lock.unlock()
    }

    func close() {
        lock.lock()
        file = nil
        caf?.close()
        caf = nil
        lock.unlock()
    }

    private func openNext() throws -> AVAudioFile {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let segmentURL = url.appendingPathComponent(Self.segmentName(index: segmentIndex))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRatePerChannelKey: 32_000,
        ]
        return try AVAudioFile(forWriting: segmentURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    private func makeBuffer(samples: [Float], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        PCMBufferFactory.makeBuffer(samples: samples)
    }
}
