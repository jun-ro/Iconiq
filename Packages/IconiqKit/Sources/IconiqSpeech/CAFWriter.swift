import Foundation
import IconiqCore

/// Writes 16 kHz mono 16-bit audio as a Core Audio Format file.
///
/// `AVAudioFile` may only write the final length when it closes, which a crash
/// prevents. The format allows an unknown length (-1) for the last chunk, so
/// this file is complete and readable after every single write.
final class CAFWriter {
    private static let headerSize: UInt64 = 8 + 12 + 32 + 12 + 4
    private let handle: FileHandle
    private var dataBytes: Int64 = 0

    init(url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Self.header(dataSize: -1).write(
            to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
    }

    func append(_ samples: [Float]) throws {
        let values = samples.map { Int16(max(-1, min(1, $0)) * 32_767).littleEndian }
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        try handle.write(contentsOf: data)
        dataBytes += Int64(data.count)
    }

    /// Fills in the real length. The file is valid without it.
    func close() {
        try? handle.seek(toOffset: Self.headerSize - 12)
        try? handle.write(contentsOf: Self.bytes(dataBytes + 4))
        try? handle.close()
    }

    private static func header(dataSize: Int64) -> Data {
        var data = Data("caff".utf8)
        data += bytes(UInt16(1)) + bytes(UInt16(0))
        data += Data("desc".utf8) + bytes(Int64(32))
        data += bytes(Double(AudioChunk.sampleRate).bitPattern)
        data += Data("lpcm".utf8)
        data += bytes(UInt32(2)) // little-endian integers
        data += bytes(UInt32(2)) // bytes per packet
        data += bytes(UInt32(1)) // frames per packet
        data += bytes(UInt32(1)) // channels
        data += bytes(UInt32(16)) // bits
        data += Data("data".utf8) + bytes(dataSize)
        data += bytes(UInt32(0)) // edit count, part of the data chunk
        return data
    }

    /// Header fields are big-endian.
    private static func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
