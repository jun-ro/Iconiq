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
/// - level is emitted about 20 times per second while chunks flow;
/// - interruptions, route changes, engine configuration changes and media
///   services resets stop/restart the engine and surface as events.
///
/// If `audioFileURL` is given, converted audio is also written there as
/// small AAC. A file failure disables file writing only; capture continues.
public final class MicrophoneCapture: AudioCapturing, @unchecked Sendable {
    /// Maximum buffers waiting for conversion (roughly a few seconds).
    static let maxQueuedBuffers = 32
    /// Samples of converted audio between level events (~50 ms at 16 kHz).
    static let levelEverySamples = 800

    private let audioFileURL: URL?
    private let lock = NSLock()

    private var engine = AVAudioEngine()
    private var converter = Mono16kConverter()
    private var continuation: AsyncThrowingStream<CaptureEvent, Error>.Continuation?
    private var started = false
    private var userPaused = false
    private var interrupted = false
    private var wasRunningBeforeInterruption = false
    private var clock = SampleClock()
    private var samplesSinceLevel = 0
    private var audioFile: AVAudioFile?
    private var fileWritingDisabled = false
    private var queuedBuffers: [AVAudioPCMBuffer] = []
    private var observers: [NSObjectProtocol] = []

    private let convertQueue = DispatchQueue(label: "iconiq.speech.capture.convert", qos: .userInitiated)

    public init(audioFileURL: URL? = nil) {
        self.audioFileURL = audioFileURL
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
        lock.unlock()

        let stream = AsyncThrowingStream<CaptureEvent, Error>(bufferingPolicy: .bounded(maxBufferSize: 128)) { continuation in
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
        userPaused = true
        let engine = self.engine
        lock.unlock()
        engine.stop()
    }

    public func resume() async throws {
        let granted = await Self.requestPermission()
        guard granted else { throw SpeechError.microphoneDenied }
        lock.lock()
        guard started else {
            lock.unlock()
            throw SpeechError.engineUnavailable
        }
        userPaused = false
        interrupted = false
        lock.unlock()
        try configureSession()
        try startEngine()
    }

    public func stop() async {
        lock.lock()
        guard started || continuation != nil else {
            lock.unlock()
            return
        }
        started = false
        userPaused = true
        let engine = self.engine
        let continuation = self.continuation
        self.continuation = nil
        let observers = self.observers
        self.observers = []
        lock.unlock()

        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        convertQueue.sync {
            if let audioFile = self.audioFile {
                self.audioFile = nil
                _ = audioFile
            }
            self.queuedBuffers.removeAll()
        }
        lock.lock()
        fileWritingDisabled = audioFileURL != nil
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

    private func startEngine() throws {
        lock.lock()
        let engine = self.engine
        lock.unlock()

        let input = engine.inputNode
        let inputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw SpeechError.engineUnavailable
        }

        engine.mainMixerNode.removeTap(onBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.handleTap(buffer: buffer)
        }
        converter.reset()
        openAudioFileIfNeeded()
        try engine.start()
    }

    private func restartEngine() {
        lock.lock()
        let shouldRun = started && !userPaused && !interrupted
        lock.unlock()
        guard shouldRun else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.engine.stop()
            do {
                try self.configureSession()
                try self.startEngine()
            } catch {
                self.lock.lock()
                let continuation = self.continuation
                self.lock.unlock()
                continuation?.finish(throwing: SpeechErrorMapping.map(error))
            }
        }
    }

    private func recreateEngine() {
        lock.lock()
        let shouldRun = started && !userPaused && !interrupted
        engine = AVAudioEngine()
        converter = Mono16kConverter()
        lock.unlock()
        guard shouldRun else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            do {
                try self.configureSession()
                try self.startEngine()
            } catch {
                self.lock.lock()
                let continuation = self.continuation
                self.lock.unlock()
                continuation?.finish(throwing: SpeechErrorMapping.map(error))
            }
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
        let count = queuedBuffers.count
        lock.unlock()
        _ = count
        convertQueue.async { [weak self] in
            self?.drainOne()
        }
    }

    private func drainOne() {
        lock.lock()
        guard started, !queuedBuffers.isEmpty else {
            lock.unlock()
            return
        }
        let buffer = queuedBuffers.removeFirst()
        lock.unlock()

        let samples = converter.convert(buffer)
        guard !samples.isEmpty else { return }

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
            _ = continuation?.yield(.level(AudioMath.level(for: samples)))
        }

        writeToAudioFile(samples: samples)
    }

    private static func copyBuffer(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let sourcePointers = UnsafeMutableAudioBufferListPointer(buffer.audioBufferList)
        let destPointers = UnsafeMutableAudioBufferListPointer(copy.audioBufferList)
        for (index, source) in sourcePointers.enumerated() {
            guard index < destPointers.count else { break }
            let destination = destPointers[index]
            guard let srcData = source.mData, let dstData = destination.mData else { continue }
            let bytes = min(source.mDataByteSize, destination.mDataByteSize)
            if bytes > 0 {
                memcpy(dstData, srcData, Int(bytes))
            }
        }
        return copy
    }

    // MARK: - Optional AAC file

    private func openAudioFileIfNeeded() {
        guard let audioFileURL else { return }
        lock.lock()
        if fileWritingDisabled || audioFile != nil {
            lock.unlock()
            return
        }
        lock.unlock()

        convertQueue.async { [weak self] in
            guard let self else { return }
            guard let format = Mono16kConverter.outputFormat else { return }
            do {
                let directory = audioFileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let settings: [String: Any] = [
                    AVAudioFormatIDKey: kAudioFormatMPEG4AAC,
                    AVAudioSampleRateKey: 16_000,
                    AVAudioNumberOfChannelsKey: 1,
                    AVAudioEncoderBitRatePerChannelKey: 32_000,
                ]
                let file = try AVAudioFile(forWriting: audioFileURL, settings: settings, commonFormat: .float32, interleaved: false)
                _ = format
                self.lock.lock()
                self.audioFile = file
                self.lock.unlock()
            } catch {
                // Losing the optional audio file must never stop capture.
                self.lock.lock()
                self.fileWritingDisabled = true
                self.lock.unlock()
            }
        }
    }

    private func writeToAudioFile(samples: [Float]) {
        lock.lock()
        let file = audioFile
        let disabled = fileWritingDisabled
        lock.unlock()
        guard !disabled, let file, let buffer = PCMBufferFactory.makeBuffer(samples: samples) else { return }
        do {
            try file.write(from: buffer)
        } catch {
            lock.lock()
            fileWritingDisabled = true
            audioFile = nil
            lock.unlock()
        }
    }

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
        newObservers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.handleConfigurationChange()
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
            if started && !userPaused && !interrupted {
                wasRunningBeforeInterruption = true
            }
            interrupted = true
            let engine = self.engine
            let continuation = self.continuation
            lock.unlock()
            engine.stop()
            _ = continuation?.yield(.interrupted)
        case .ended:
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            lock.lock()
            let shouldResume = wasRunningBeforeInterruption && !userPaused && options.contains(.shouldResume)
            interrupted = false
            wasRunningBeforeInterruption = false
            let continuation = self.continuation
            lock.unlock()
            if shouldResume {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    do {
                        try self.configureSession()
                        try self.startEngine()
                        _ = continuation?.yield(.resumed)
                    } catch {
                        continuation?.finish(throwing: SpeechErrorMapping.map(error))
                    }
                }
            }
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
        let continuation = self.continuation
        let running = started && !userPaused && !interrupted
        lock.unlock()
        _ = continuation?.yield(.routeChanged(label))
        if running, reason == .oldDeviceUnavailable || reason == .routeConfigurationChange || reason == .categoryChange {
            restartEngine()
        }
    }

    private func handleConfigurationChange() {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        _ = continuation?.yield(.routeChanged("engineConfigurationChange"))
        restartEngine()
    }

    private func handleMediaServicesReset() {
        lock.lock()
        let continuation = self.continuation
        lock.unlock()
        _ = continuation?.yield(.routeChanged("mediaServicesReset"))
        recreateEngine()
    }
}
