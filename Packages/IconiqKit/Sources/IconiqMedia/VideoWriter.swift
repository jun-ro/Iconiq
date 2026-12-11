import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

public enum VideoWriterError: Error, Equatable, Sendable {
    case setupFailed(String)
    case notReady(String)
    case appendFailed(String)
    case cancelled
    case finishFailed(String)
}

/// Streaming H.264 + AAC writer. One frame is held at a time (pixel buffer pool + autoreleasepool
/// per append), the writer is fed through `isReadyForMoreMediaData` backpressure, and output goes
/// to a temporary file that the caller moves into place only after `finish()` succeeds — a killed
/// render never leaves a corrupt final file. No GPU work is involved.
public final class VideoWriter: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let fps: Int
    /// The file being written; move it to the real destination after `finish()`.
    public let temporaryURL: URL

    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var pool: CVPixelBufferPool?
    private var started = false
    private var finished = false
    private var cancelledFlag = false
    private var lastFrameTime = CMTime.zero
    /// Samples written so far. The audio track has no gaps: pauses are written as silence, so
    /// sound and picture cannot drift apart.
    private var audioPosition: Int64 = 0
    private var openAudio: [URL: AVAudioFile] = [:]

    public init(outputURL: URL, width: Int = 1920, height: Int = 1080, fps: Int = 30) {
        self.width = width
        self.height = height
        self.fps = max(1, fps)
        self.temporaryURL = outputURL
            .deletingLastPathComponent()
            .appendingPathComponent(outputURL.deletingPathExtension().lastPathComponent + ".tmp.mp4")
    }

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledFlag
    }

    /// Stops writing and deletes the unfinished file.
    public func cancel() {
        let writer = lock.withLock { () -> AVAssetWriter? in
            cancelledFlag = true
            return self.writer
        }
        if writer?.status == .writing { writer?.cancelWriting() }
        try? FileManager.default.removeItem(at: temporaryURL)
    }

    public func start() throws {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        try? FileManager.default.removeItem(at: temporaryURL)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: temporaryURL, fileType: .mp4)
        } catch {
            throw VideoWriterError.setupFailed(error.localizedDescription)
        }
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
            ],
        ]
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        video.expectsMediaDataInRealTime = false
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: SpeechNarrator.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRatePerChannelKey: 64_000,
        ]
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audio.expectsMediaDataInRealTime = false

        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            // IOSurface backing: hand-created buffers without it are rejected by the writer
            // encoder with Fig error -12780 once the pool runs dry.
            kCVPixelBufferIOSurfacePropertiesKey as String: NSDictionary(),
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: video, sourcePixelBufferAttributes: pixelAttributes)
        guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
            throw VideoWriterError.setupFailed("H.264 \(width)x\(height) is not supported by this device")
        }
        guard writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else {
            throw VideoWriterError.setupFailed("AAC audio is not supported by this device")
        }
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else {
            throw VideoWriterError.setupFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.videoInput = video
        self.audioInput = audio
        self.adaptor = adaptor
        self.pool = adaptor.pixelBufferPool
        self.started = true
    }

    private func waitReady(_ input: AVAssetWriterInput, field: String) throws {
        var spins = 0
        while !input.isReadyForMoreMediaData {
            if isCancelled || Task.isCancelled { throw VideoWriterError.cancelled }
            spins += 1
            if spins > 24000 { throw VideoWriterError.notReady("\(field) input stalled") } // ~120 s ceiling
            Thread.sleep(forTimeInterval: 0.005)
        }
    }

    /// Appends one frame. Caller renders; this converts into a pooled BGRA buffer and appends.
    /// `progress` (0 to 1) draws the line along the bottom of the video.
    public func appendFrame(image: CGImage, presentationTime: CMTime, progress: Double? = nil) throws {
        guard let videoInput, let adaptor, let pool else {
            throw VideoWriterError.setupFailed("call start() first")
        }
        if isCancelled { throw VideoWriterError.cancelled }
        try waitReady(videoInput, field: "video")
        var frameError: VideoWriterError?
        autoreleasepool {
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            guard status == kCVReturnSuccess, let pixelBuffer else {
                // Fall back to a freshly allocated buffer if the pool is momentarily empty.
                let attrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferIOSurfacePropertiesKey as String: NSDictionary(),
                ]
                guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                          attrs as CFDictionary, &pixelBuffer) == kCVReturnSuccess,
                      let buffer = pixelBuffer else {
                    frameError = VideoWriterError.appendFailed("pixel buffer pool exhausted")
                    return
                }
                frameError = append(buffer: buffer, image: image, time: presentationTime, progress: progress, adaptor: adaptor)
                return
            }
            frameError = append(buffer: pixelBuffer, image: image, time: presentationTime, progress: progress, adaptor: adaptor)
        }
        if let frameError {
            throw frameError
        }
        lock.lock(); lastFrameTime = presentationTime; lock.unlock()
    }

    private func append(buffer: CVPixelBuffer, image: CGImage, time: CMTime, progress: Double?, adaptor: AVAssetWriterInputPixelBufferAdaptor) -> VideoWriterError? {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: width, height: height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else {
            return .appendFailed("cannot create drawing context for pixel buffer")
        }
        context.setFillColor(red: 0.043, green: 0.043, blue: 0.051, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if let progress {
            context.scaleBy(x: CGFloat(width) / SceneRenderer.width, y: CGFloat(height) / SceneRenderer.height)
            SceneRenderer.drawProgressBar(in: context, fraction: progress)
        }
        if !adaptor.append(buffer, withPresentationTime: time) {
            return .appendFailed(writer?.error?.localizedDescription ?? "video append failed at \(CMTimeGetSeconds(time))s")
        }
        return nil
    }

    /// One narration file and the time it starts in the video.
    public struct AudioClip: Sendable {
        public var fileURL: URL
        public var start: TimeInterval

        public init(fileURL: URL, start: TimeInterval) {
            self.fileURL = fileURL
            self.start = start
        }
    }

    /// Writes the sound track up to `end` seconds: the clips where they play, silence elsewhere.
    /// Call it again with a later `end` to continue. The pipeline feeds sound in step with the
    /// picture, because AVAssetWriter stalls one input when the other runs far ahead.
    public func appendAudio(clips: [AudioClip], upTo end: TimeInterval) throws {
        guard let audioInput else { throw VideoWriterError.setupFailed("call start() first") }
        let rate = SpeechNarrator.sampleRate
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: true),
              let description = audioFormatDescription(format: format) else {
            throw VideoWriterError.appendFailed("cannot describe the audio format")
        }
        let target = Int64((end * rate).rounded())
        while audioPosition < target {
            if isCancelled || Task.isCancelled { throw VideoWriterError.cancelled }
            let count = AVAudioFrameCount(min(4096, target - audioPosition))
            guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count), let output = chunk.floatChannelData?[0] else {
                throw VideoWriterError.appendFailed("audio buffer allocation failed")
            }
            chunk.frameLength = count
            output.update(repeating: 0, count: Int(count))
            for clip in clips {
                try copy(clip, into: output, from: audioPosition, count: Int64(count))
            }
            try waitReady(audioInput, field: "audio")
            let scale = CMTimeScale(rate)
            guard let sample = makeSampleBuffer(buffer: chunk, formatDescription: description,
                                                presentationTime: CMTime(value: audioPosition, timescale: scale),
                                                duration: CMTime(value: 1, timescale: scale)) else {
                throw VideoWriterError.appendFailed("cannot build audio sample buffer")
            }
            guard audioInput.append(sample) else {
                throw VideoWriterError.appendFailed(writer?.error?.localizedDescription ?? "audio append failed")
            }
            audioPosition += Int64(count)
        }
    }

    /// Adds the part of `clip` that plays inside the chunk starting at sample `position`.
    private func copy(_ clip: AudioClip, into output: UnsafeMutablePointer<Float>, from position: Int64, count: Int64) throws {
        let file: AVAudioFile
        if let open = openAudio[clip.fileURL] {
            file = open
        } else {
            file = try AVAudioFile(forReading: clip.fileURL)
            openAudio[clip.fileURL] = file
        }
        let format = file.processingFormat
        guard format.sampleRate == SpeechNarrator.sampleRate, format.channelCount == 1 else {
            throw VideoWriterError.appendFailed("unexpected narration format \(format)")
        }
        let clipStart = Int64((clip.start * format.sampleRate).rounded())
        let from = max(position, clipStart)
        let to = min(position + count, clipStart + file.length)
        guard from < to else { return }
        if file.framePosition != from - clipStart { file.framePosition = from - clipStart }
        var written = Int(from - position)
        var left = Int(to - from)
        while left > 0 {
            guard let piece = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left)) else {
                throw VideoWriterError.appendFailed("audio buffer allocation failed")
            }
            try file.read(into: piece, frameCount: AVAudioFrameCount(left))
            guard piece.frameLength > 0, let samples = piece.floatChannelData?[0] else { return }
            for i in 0..<Int(piece.frameLength) { output[written + i] += samples[i] }
            written += Int(piece.frameLength)
            left -= Int(piece.frameLength)
        }
    }

    /// Narration files are no longer needed once their scene is written.
    public func closeAudioFiles() { openAudio = [:] }

    private func audioFormatDescription(format: AVAudioFormat) -> CMAudioFormatDescription? {
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription, layoutSize: 0,
                                                    layout: nil, magicCookieSize: 0, magicCookie: nil,
                                                    extensions: nil, formatDescriptionOut: &description)
        guard status == noErr else { return nil }
        return description
    }

    private func makeSampleBuffer(buffer: AVAudioPCMBuffer, formatDescription: CMAudioFormatDescription,
                                  presentationTime: CMTime, duration: CMTime) -> CMSampleBuffer? {
        guard buffer.frameLength > 0, buffer.format.channelCount == 1,
              let channelData = buffer.floatChannelData else { return nil }
        let bytes = Int(buffer.frameLength) * MemoryLayout<Float>.size
        // The block buffer takes ownership of a malloc'd copy (default block allocator frees it).
        guard let copied = malloc(bytes) else { return nil }
        copied.copyMemory(from: UnsafeRawPointer(channelData[0]), byteCount: bytes)
        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: copied, blockLength: bytes,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes, flags: 0, blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer else {
            free(copied)
            return nil
        }
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: presentationTime, decodeTimeStamp: .invalid)
        var sampleSize = MemoryLayout<Float>.size
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
                                          makeDataReadyCallback: nil, refcon: nil,
                                          formatDescription: formatDescription,
                                          sampleCount: Int(buffer.frameLength), sampleTimingEntryCount: 1,
                                          sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                          sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer)
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    /// Finishes writing and returns the total duration in seconds. The temporary file is complete
    /// only when this returns without throwing.
    @discardableResult
    public func finish() throws -> TimeInterval {
        lock.lock()
        guard started, !finished else {
            lock.unlock()
            throw VideoWriterError.finishFailed("writer was not started or already finished")
        }
        finished = true
        let writer = self.writer
        let video = self.videoInput
        let audio = self.audioInput
        let last = lastFrameTime
        lock.unlock()

        guard let writer, let video, let audio else {
            throw VideoWriterError.finishFailed("writer inputs missing")
        }
        if isCancelled { throw VideoWriterError.cancelled }
        video.markAsFinished()
        audio.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        writer.finishWriting {
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 60)
        switch writer.status {
        case .completed:
            let frameDuration = Double(1) / Double(fps)
            return CMTimeGetSeconds(last) + frameDuration
        case .cancelled:
            throw VideoWriterError.cancelled
        default:
            throw VideoWriterError.finishFailed(writer.error?.localizedDescription ?? "finishWriting failed with status \(writer.status.rawValue)")
        }
    }
}
