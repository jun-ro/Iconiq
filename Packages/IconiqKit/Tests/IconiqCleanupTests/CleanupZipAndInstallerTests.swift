import CryptoKit
import XCTest
@testable import IconiqCleanup
import IconiqCore

final class CleanupZipAndInstallerTests: XCTestCase {
    // MARK: Hand-built stored-zip fixture builder

    private struct ZipEntrySpec {
        var name: String
        var data: Data = Data()
        var mode: UInt32 = 0o100644
    }

    private func u16le(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8(value >> 8)])
    }

    private func u32le(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
    }

    private func makeStoredZip(_ entries: [ZipEntrySpec]) -> Data {
        var out = Data()
        var centrals = Data()
        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let isDirectory = entry.name.hasSuffix("/")
            let crc = CleanupZipArchive.computeCRC32(entry.data)
            let offset = UInt32(out.count)

            var local = Data()
            local += u32le(CleanupZipArchive.localHeader)
            local += u16le(20) // version needed
            local += u16le(0) // flags
            local += u16le(CleanupZipArchive.stored)
            local += u16le(0) // time
            local += u16le(0) // date
            local += u32le(crc)
            local += u32le(UInt32(entry.data.count))
            local += u32le(UInt32(entry.data.count))
            local += u16le(UInt16(nameData.count))
            local += u16le(0) // extra
            local += nameData
            local += entry.data
            out += local

            let mode = entry.mode | (isDirectory ? 0o040000 : 0)
            var central = Data()
            central += u32le(CleanupZipArchive.centralHeader)
            central += u16le((UInt16(CleanupZipArchive.unixCreator) << 8) | 20) // made by
            central += u16le(20)
            central += u16le(0)
            central += u16le(CleanupZipArchive.stored)
            central += u16le(0)
            central += u16le(0)
            central += u32le(crc)
            central += u32le(UInt32(entry.data.count))
            central += u32le(UInt32(entry.data.count))
            central += u16le(UInt16(nameData.count))
            central += u16le(0) // extra
            central += u16le(0) // comment
            central += u16le(0) // disk
            central += u16le(0) // internal attrs
            central += u32le(mode << 16) // external attrs
            central += u32le(offset)
            central += nameData
            centrals += central
        }
        let cdStart = UInt32(out.count)
        out += centrals
        out += u32le(CleanupZipArchive.endOfCentral)
        out += u16le(0)
        out += u16le(0)
        out += u16le(UInt16(entries.count))
        out += u16le(UInt16(entries.count))
        out += u32le(UInt32(centrals.count))
        out += u32le(cdStart)
        out += u16le(0)
        return out
    }

    private func tempDir(_ suffix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("iconiq-cleanup-zip-\(suffix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeZip(_ data: Data, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("archive.zip")
        try data.write(to: url)
        return url
    }

    // MARK: Zip attacks

    func testStoredZipUnpacksNestedFiles() throws {
        let dir = try tempDir("ok")
        let archive = try writeZip(makeStoredZip([
            ZipEntrySpec(name: "cleanup-v3/", mode: 0o040755),
            ZipEntrySpec(name: "cleanup-v3/sub/", mode: 0o040755),
            ZipEntrySpec(name: "cleanup-v3/sub/file.txt", data: Data("hello".utf8)),
        ]), in: dir)
        let dest = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try CleanupZipArchive.unpack(
            archive: archive, destination: dest, root: "cleanup-v3",
            limits: CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)
        )
        let text = try String(contentsOf: dest.appendingPathComponent("cleanup-v3/sub/file.txt"), encoding: .utf8)
        XCTAssertEqual(text, "hello")
    }

    func testZipAttacksAreRejected() throws {
        let cases: [(String, [ZipEntrySpec], CleanupZipArchive.Limits)] = [
            ("traversal", [ZipEntrySpec(name: "cleanup-v3/../evil.txt", data: Data("x".utf8))],
             CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)),
            ("dotdot-first", [ZipEntrySpec(name: "../evil.txt", data: Data("x".utf8))],
             CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)),
            ("absolute", [ZipEntrySpec(name: "/cleanup-v3/evil.txt", data: Data("x".utf8))],
             CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)),
            ("outside-root", [ZipEntrySpec(name: "other/file.txt", data: Data("x".utf8))],
             CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)),
            ("backslash", [ZipEntrySpec(name: "cleanup-v3\\evil.txt", data: Data("x".utf8))],
             CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)),
            ("symlink", [ZipEntrySpec(name: "cleanup-v3/link", data: Data("/etc/passwd".utf8), mode: 0o120777)],
             CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)),
            ("oversized", [ZipEntrySpec(name: "cleanup-v3/big.bin", data: Data(repeating: 0x41, count: 100))],
             CleanupZipArchive.Limits(entries: 64, bytes: 10)),
            ("too-many-entries", [
                ZipEntrySpec(name: "cleanup-v3/a.txt", data: Data("a".utf8)),
                ZipEntrySpec(name: "cleanup-v3/b.txt", data: Data("b".utf8)),
            ], CleanupZipArchive.Limits(entries: 1, bytes: 1 << 20)),
        ]
        for (label, entries, limits) in cases {
            let dir = try tempDir(label)
            let archive = try writeZip(makeStoredZip(entries), in: dir)
            let dest = dir.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            XCTAssertThrowsError(
                try CleanupZipArchive.unpack(archive: archive, destination: dest, root: "cleanup-v3", limits: limits),
                label
            ) { error in
                XCTAssertTrue(
                    (error as? CleanupZipArchive.ArchiveError) != nil,
                    "\(label): expected ArchiveError, got \(error)"
                )
            }
        }
    }

    func testCorruptedZipDataIsRejected() throws {
        let dir = try tempDir("crc")
        var zip = makeStoredZip([
            ZipEntrySpec(name: "cleanup-v3/file.txt", data: Data("hello world".utf8)),
        ])
        // Flip a byte in the stored payload (last bytes before central dir).
        let payloadIndex = zip.count - 60
        zip[payloadIndex] = zip[payloadIndex] ^ 0xFF
        let archive = try writeZip(zip, in: dir)
        let dest = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        XCTAssertThrowsError(try CleanupZipArchive.unpack(
            archive: archive, destination: dest, root: "cleanup-v3",
            limits: CleanupZipArchive.Limits(entries: 64, bytes: 1 << 20)
        ))
    }

    func testZipPathUnderRules() {
        XCTAssertEqual(CleanupZipArchive.pathUnder("cleanup-v3/a/b.txt", root: "cleanup-v3"), "cleanup-v3/a/b.txt")
        XCTAssertEqual(CleanupZipArchive.pathUnder("cleanup-v3/", root: "cleanup-v3"), "cleanup-v3")
        XCTAssertNil(CleanupZipArchive.pathUnder("cleanup-v3//b", root: "cleanup-v3"))
        XCTAssertNil(CleanupZipArchive.pathUnder("cleanup-v3/./b", root: "cleanup-v3"))
        XCTAssertNil(CleanupZipArchive.pathUnder("cleanup-v3/C:/evil", root: "cleanup-v3"))
        XCTAssertNil(CleanupZipArchive.pathUnder("other/b", root: "cleanup-v3"))
    }

    // MARK: Installer

    private final class FetchCounter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        func bump() {
            lock.withLock { count += 1 }
        }
        var value: Int {
            lock.withLock { count }
        }
    }

    private func fakeBundleZip() throws -> Data {
        try makeStoredZip([
            ZipEntrySpec(name: "cleanup-v3/", mode: 0o040755),
            ZipEntrySpec(name: "cleanup-v3/runtime.json", data: Data(CleanupCoreTests.fixtureJSON().utf8)),
            ZipEntrySpec(name: "cleanup-v3/tokenizer.json", data: Data(try CleanupCoreTests.tinyTokenizerJSON().utf8)),
            ZipEntrySpec(name: "cleanup-v3/CleanupTaggerV3.mlmodelc/", mode: 0o040755),
            ZipEntrySpec(name: "cleanup-v3/CleanupTaggerV3.mlmodelc/marker", data: Data("fake".utf8)),
        ])
    }

    private func fakeArtifact(for zip: Data, sha256Override: String? = nil) -> CleanupModelStore.Artifact {
        let digest = sha256Override ?? SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined()
        return CleanupModelStore.Artifact(
            tag: "model-cleanup-tagger-3",
            asset: "HexCleanupTagger-3-macos.zip",
            bytes: Int64(zip.count),
            sha256: digest,
            root: "cleanup-v3",
            name: "HexCleanupTagger-3-macos"
        )
    }

    func testInstallerVerifiesInstallsAndRemoves() async throws {
        let modelsDir = try tempDir("install")
        let zip = try fakeBundleZip()
        let counter = FetchCounter()
        let installer = CleanupInstaller(
            artifact: fakeArtifact(for: zip),
            modelsDirectory: modelsDir,
            fetcher: { partial, _ in
                counter.bump()
                try zip.write(to: partial)
            }
        )
        XCTAssertEqual(installer.model, .speechCleanup)
        XCTAssertEqual(installer.approximateBytes, Int64(zip.count))
        let initiallyInstalled = try await installer.isInstalled()
        XCTAssertFalse(initiallyInstalled)

        var progressValues: [Double] = []
        try await installer.install(allowCellular: true) { progressValues.append($0) }
        let installedAfterInstall = try await installer.isInstalled()
        XCTAssertTrue(installedAfterInstall)
        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(progressValues.last, 1.0)

        let target = modelsDir.appendingPathComponent("cleanup-v3", isDirectory: true)
        let pin = try String(contentsOf: target.appendingPathComponent(".pin"), encoding: .utf8)
        XCTAssertEqual(pin, fakeArtifact(for: zip).sha256)
        let values = try target.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)

        // Second install is a no-op and does not fetch again.
        try await installer.install(allowCellular: true) { _ in }
        XCTAssertEqual(counter.value, 1)

        try await installer.remove()
        let installedAfterRemove = try await installer.isInstalled()
        XCTAssertFalse(installedAfterRemove)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testInstallerRejectsChecksumMismatchAndLeavesNothing() async throws {
        let modelsDir = try tempDir("badsum")
        let zip = try fakeBundleZip()
        let installer = CleanupInstaller(
            artifact: fakeArtifact(for: zip, sha256Override: String(repeating: "0", count: 64)),
            modelsDirectory: modelsDir,
            fetcher: { partial, _ in
                try zip.write(to: partial)
            }
        )
        do {
            try await installer.install(allowCellular: true) { _ in }
            XCTFail("install must throw on checksum mismatch")
        } catch let error as CleanupInstaller.InstallerError {
            XCTAssertEqual(error, .checksumMismatch)
        }
        let installedAfterFailure = try await installer.isInstalled()
        XCTAssertFalse(installedAfterFailure)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: modelsDir.appendingPathComponent("cleanup-v3", isDirectory: true).path
        ))
    }

    func testCellularGatePureLogic() {
        XCTAssertFalse(CleanupInstaller.mayDownload(allowCellular: false, unmetered: false))
        XCTAssertTrue(CleanupInstaller.mayDownload(allowCellular: false, unmetered: true))
        XCTAssertTrue(CleanupInstaller.mayDownload(allowCellular: true, unmetered: false))
        XCTAssertTrue(CleanupInstaller.mayDownload(allowCellular: true, unmetered: true))
    }

    func testPinnedArtifactMatchesRealRelease() {
        XCTAssertEqual(CleanupInstaller.modelBytes, 30_444_561)
        XCTAssertEqual(CleanupInstaller.modelSHA256, "7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603")
    }
}
