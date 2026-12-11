import AVFoundation
import Foundation
import IconiqSpeech

// MARK: - Live statistics (thread-safe; written from the audio tap and the
// model's partial callback, read from the main actor)

final class LiveStats: @unchecked Sendable {
    private let lock = NSLock()
    private var captureTimes: [Date] = []

    private(set) var fedSeconds: Double = 0
    /// Audio handed to the speech queue but not yet processed, in seconds.
    private(set) var pendingSeconds: Double = 0
    private(set) var processWallSeconds: Double = 0
    private(set) var lastDelaySeconds: Double?
    private(set) var maxDelaySeconds: Double = 0
    private(set) var lastError: String?

    func fed(audioSeconds: Double) {
        lock.lock()
        fedSeconds += audioSeconds
        pendingSeconds += audioSeconds
        captureTimes.append(Date())
        lock.unlock()
    }

    func processed(audioSeconds: Double, wallSeconds: Double) {
        lock.lock()
        pendingSeconds = max(0, pendingSeconds - audioSeconds)
        processWallSeconds += wallSeconds
        lock.unlock()
    }

    func registeredError(_ error: Error) {
        lock.lock()
        lastError = error.localizedDescription
        lock.unlock()
    }

    /// Called when the partial transcript changes: the delay is measured
    /// from the oldest captured-but-unacknowledged audio buffer to now.
    func registerPartial() {
        lock.lock()
        if !captureTimes.isEmpty {
            let delay = Date().timeIntervalSince(captureTimes.removeFirst())
            lastDelaySeconds = delay
            maxDelaySeconds = max(maxDelaySeconds, delay)
        }
        lock.unlock()
    }

    func snapshot() -> (fed: Double, pending: Double, processWall: Double, lastDelay: Double?, maxDelay: Double, error: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (fedSeconds, pendingSeconds, processWallSeconds, lastDelaySeconds, maxDelaySeconds, lastError)
    }

    /// Processing speed in multiples of real time: audio seconds fed divided
    /// by the wall time actually spent inside the model. 0 when unknown.
    var timesRealTime: Double {
        let snap = snapshot()
        guard snap.processWall > 0.001 else { return 0 }
        return snap.fed / snap.processWall
    }
}

// MARK: - Microphone recorder feeding FluidAudio at 16 kHz mono

final class LiveRecorder: @unchecked Sendable {
    private let engine: LabSpeechEngine
    let stats = LiveStats()

    private var audioEngine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var converterLock = NSLock()
    private var chain: Task<Void, Never>?

    init(engine: LabSpeechEngine) {
        self.engine = engine
    }

    private lazy var targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        // .playAndRecord + the `audio` background mode keep recording with
        // the screen locked.
        try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .duckOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4_096, format: inputFormat) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
        try engine.start()
        audioEngine = engine
    }

    func stop() {
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// Waits until already-fed audio has been processed (used on stop).
    func waitForChain() async {
        await chain?.value
    }

    private func handle(_ buffer: AVAudioPCMBuffer) {
        guard let converted = convert(buffer) else { return }
        let audioSeconds = Double(converted.frameLength) / 16_000.0
        stats.fed(audioSeconds: audioSeconds)

        let previous = chain
        chain = Task { [engine, stats] in
            await previous?.value
            let started = Date()
            do {
                try await engine.appendAudio(converted)
                try await engine.processBufferedAudio()
            } catch {
                stats.registeredError(error)
            }
            stats.processed(audioSeconds: audioSeconds, wallSeconds: Date().timeIntervalSince(started))
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        converterLock.lock()
        defer { converterLock.unlock() }

        if converter == nil {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let converter else { return nil }

        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1_024
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

// MARK: - Synthetic lecture audio for the speed test

enum LectureSynth {
    /// About 200 words. Knowledge: photosynthesis.
    static let referenceText = """
    Photosynthesis is the process by which green plants, algae, and some bacteria convert light energy into chemical energy stored in sugars. Chlorophyll in the leaves absorbs sunlight, mostly in the blue and red parts of the spectrum, while green light is largely reflected. Water taken up by the roots is split to release oxygen, and carbon dioxide from the air is fixed into organic molecules through a cycle of reactions in the chloroplast. The overall equation is often written as six molecules of carbon dioxide plus six molecules of water producing one molecule of glucose and six molecules of oxygen. This process underpins nearly all life on Earth, because it produces the oxygen we breathe and forms the base of most food chains. Environmental factors such as light intensity, temperature, and the concentration of carbon dioxide all affect the rate of photosynthesis. When light is scarce, plants conserve energy; when temperatures rise, enzymes work faster until heat begins to damage them. Understanding these limits helps farmers improve crop yields and helps scientists predict how forests will respond to a changing climate over the coming decades.
    """

    static var referenceWordCount: Int {
        referenceText.split(separator: " ").count
    }

    static var audioURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("Lab", isDirectory: true)
            .appendingPathComponent("lecture.wav", isDirectory: false)
    }

    /// Creates the fixed recording with AVSpeechSynthesizer.write on first
    /// use (16 kHz mono float WAV), then reuses it. Returns (url, seconds).
    static func makeAudioIfNeeded() async throws -> (url: URL, durationSeconds: Double) {
        let url = audioURL
        if let duration = readDuration(url), duration > 5 {
            return (url, duration)
        }

        let samples = try await synthesize()
        guard !samples.isEmpty else {
            throw NSError(domain: "LabSynth", code: 1, userInfo: [NSLocalizedDescriptionKey: "Speech synthesis produced no audio."])
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        var index = 0
        while index < samples.count {
            let chunk = samples[index..<min(index + 16_000, samples.count)]
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk.count))!
            buffer.frameLength = AVAudioFrameCount(chunk.count)
            Array(chunk).withUnsafeBufferPointer { source in
                if let destination = buffer.floatChannelData?[0], let base = source.baseAddress {
                    destination.update(from: base, count: chunk.count)
                }
            }
            try file.write(from: buffer)
            index += chunk.count
        }
        return (url, Double(samples.count) / 16_000.0)
    }

    private static func readDuration(_ url: URL) -> Double? {
        guard FileManager.default.fileExists(atPath: url.path),
              let file = try? AVAudioFile(forReading: url) else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// All samples at 16 kHz mono float32.
    static func loadSamples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let converter = AVAudioConverter(from: file.fileFormat, to: format)
        var samples: [Float] = []
        // Read the whole file in 1-second buffers and convert.
        let readBuffer = AVAudioPCMBuffer(pcmFormat: file.fileFormat, frameCapacity: AVAudioFrameCount(file.fileFormat.sampleRate))!
        while true {
            do {
                try file.read(into: readBuffer)
            } catch {
                break
            }
            if readBuffer.frameLength == 0 { break }
            if let converter {
                guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(16_000 + 1_024)) else { break }
                var consumed = false
                let status = converter.convert(to: output, error: nil) { _, outStatus in
                    if consumed {
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    consumed = true
                    outStatus.pointee = .haveData
                    return readBuffer
                }
                if status == .error || output.frameLength == 0 { break }
                if let channel = output.floatChannelData?[0] {
                    samples.append(contentsOf: channel.mapBuffer(count: Int(output.frameLength)))
                }
            } else if let channel = readBuffer.floatChannelData?[0] {
                // No converter (identical formats): copy samples directly.
                samples.append(contentsOf: channel.mapBuffer(count: Int(readBuffer.frameLength)))
            }
        }
        return samples
    }

    static func makeBuffer(from slice: ArraySlice<Float>) -> AVAudioPCMBuffer? {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(slice.count)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(slice.count)
        Array(slice).withUnsafeBufferPointer { source in
            if let destination = buffer.floatChannelData?[0], let base = source.baseAddress {
                destination.update(from: base, count: slice.count)
            }
        }
        return buffer
    }

    private static func synthesize() async throws -> [Float] {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Float], Error>) in
            let box = SynthBox(continuation: continuation)
            let synthesizer = AVSpeechSynthesizer()
            box.synthesizer = synthesizer
            let utterance = AVSpeechUtterance(string: referenceText)
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            if let voice = AVSpeechSynthesisVoice(language: "en-US") {
                utterance.voice = voice
            }
            synthesizer.write(utterance) { buffer in
                box.append(buffer)
            }
        }
    }

    /// Collects AVSpeechSynthesizer buffers; a buffer with frameLength == 0
    /// marks the end of the utterance.
    private final class SynthBox: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [Float] = []
        private var converter: AVAudioConverter?
        private var targetFormat: AVAudioFormat?
        private var continuation: CheckedContinuation<[Float], Error>?
        var synthesizer: AVSpeechSynthesizer?

        init(continuation: CheckedContinuation<[Float], Error>) {
            self.continuation = continuation
        }

        func append(_ buffer: AVAudioBuffer) {
            lock.lock()
            guard let continuation else {
                lock.unlock()
                return
            }
            if buffer.frameLength == 0 {
                self.continuation = nil
                let result = samples
                lock.unlock()
                continuation.resume(returning: result)
                return
            }
            guard let pcm = buffer as? AVAudioPCMBuffer else {
                lock.unlock()
                return
            }
            if converter == nil {
                targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
                converter = AVAudioConverter(from: pcm.format, to: targetFormat!)
            }
            guard let converter, let targetFormat else {
                lock.unlock()
                return
            }
            let ratio = targetFormat.sampleRate / pcm.format.sampleRate
            let capacity = AVAudioFrameCount(Double(pcm.frameLength) * ratio) + 1_024
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                lock.unlock()
                return
            }
            var consumed = false
            let status = converter.convert(to: output, error: nil) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return pcm
            }
            if status != .error, output.frameLength > 0, let channel = output.floatChannelData?[0] {
                samples.append(contentsOf: channel.mapBuffer(count: Int(output.frameLength)))
            }
            lock.unlock()
        }
    }
}

private extension UnsafeMutablePointer<Float> {
    func mapBuffer(count: Int) -> [Float] {
        [Float](UnsafeBufferPointer(start: self, count: count))
    }
}
