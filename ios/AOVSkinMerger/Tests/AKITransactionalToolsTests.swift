import XCTest
import Foundation
import ZIPFoundation
@testable import AOVSkinMerger

final class AKITransactionalToolsTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AKI-Transactional-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeZIP(at url: URL, entries: [(String, Data)]) throws {
        let root = url.deletingLastPathComponent().appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            let file = root.appendingPathComponent(UUID().uuidString)
            try data.write(to: file)
            try archive.addEntry(with: path, fileURL: file, compressionMethod: .deflate, bufferSize: 64 * 1024)
        }
    }

    func testOverwriteCreatesSnapshotAndRestoreReturnsOriginalFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("config", isDirectory: true), withIntermediateDirectories: true)
        try Data("old-value".utf8).write(to: target.appendingPathComponent("config/settings.txt"))
        let archive = root.appendingPathComponent("overlay.zip")
        try makeZIP(at: archive, entries: [
            ("config/settings.txt", Data("new-value".utf8)),
            ("skins/new.bytes", Data("new-skin".utf8))
        ])

        let session = try AKIOverlayArchiveService.apply(archive, to: target, name: "Overwrite · test")
        XCTAssertEqual(session.entries.count, 2)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("config/settings.txt"), encoding: .utf8), "new-value")
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("skins/new.bytes"), encoding: .utf8), "new-skin")

        let failures = try AKIChangeSessionStore().restore(session, into: target)
        XCTAssertTrue(failures.isEmpty)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("config/settings.txt"), encoding: .utf8), "old-value")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("skins/new.bytes").path))
    }

    func testPatchPackageCreatesVerifiablePayloadAndCanBeRestored() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("replacement.zip")
        try makeZIP(at: source, entries: [("Data/config.json", Data("{\"new\":true}".utf8))])
        let patch = root.appendingPathComponent("Test.aki-patch.zip")
        let created = try AKIPatchPackageService.create(fromReplacementZIP: source, name: "Test Patch", outputURL: patch)
        XCTAssertEqual(created.fileCount, 1)
        let inspected = try AKIPatchPackageService.inspect(patch)
        XCTAssertEqual(inspected.id, created.id)
        XCTAssertEqual(inspected.name, "Test Patch")

        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("Data", isDirectory: true), withIntermediateDirectories: true)
        try Data("{\"old\":true}".utf8).write(to: target.appendingPathComponent("Data/config.json"))
        let result = try AKIPatchPackageService.apply(patch, to: target)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Data/config.json"), encoding: .utf8), "{\"new\":true}")
        XCTAssertTrue(try AKIChangeSessionStore().restore(result.session, into: target).isEmpty)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("Data/config.json"), encoding: .utf8), "{\"old\":true}")
    }

    func testRejectsUnsafeRelativePaths() {
        XCTAssertNil(AKIChangeSessionStore.safeRelativePath("../escape.txt"))
        XCTAssertNil(AKIChangeSessionStore.safeRelativePath("/absolute/file"))
        XCTAssertNil(AKIChangeSessionStore.safeRelativePath("folder\\escape.txt"))
        XCTAssertEqual(AKIChangeSessionStore.safeRelativePath("folder/file.txt"), "folder/file.txt")
    }

    func testOverlayPreflightRejectsDuplicateCaseInsensitivePaths() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("duplicate.zip")
        try makeZIP(at: archive, entries: [
            ("Data/File.bin", Data([1])),
            ("data/file.bin", Data([2]))
        ])
        XCTAssertThrowsError(try AKIOverlayArchiveService.inspect(archive))
    }
}