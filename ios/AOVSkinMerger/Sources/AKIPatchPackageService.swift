import CryptoKit
import Foundation
import ZIPFoundation

struct AKIPatchRule: Codable, Hashable, Sendable {
    let relativePath: String
    let payloadPath: String
    let sha256: String
    let size: UInt64
}

struct AKIPatchManifest: Codable, Hashable, Sendable {
    let schemaVersion: Int
    let id: UUID
    let name: String
    let author: String
    let createdAt: Date
    let rules: [AKIPatchRule]
}

struct AKIPatchPackageSummary: Sendable {
    let id: UUID
    let name: String
    let fileCount: Int
    let expandedBytes: UInt64
}

enum AKIPatchPackageError: LocalizedError {
    case invalidPackage, unsupportedVersion, missingManifest
    case duplicatePayload(String), missingPayload(String), digestMismatch(String)
    case invalidManifest, outputExists

    var errorDescription: String? {
        switch self {
        case .invalidPackage: return "Gói Patch không hợp lệ hoặc không mở được."
        case .unsupportedVersion: return "Phiên bản cấu trúc Patch này chưa được hỗ trợ."
        case .missingManifest: return "Không tìm thấy manifest.json trong gói Patch."
        case .duplicatePayload(let path): return "Payload bị trùng hoặc xung đột: \(path)"
        case .missingPayload(let path): return "Thiếu payload: \(path)"
        case .digestMismatch(let path): return "SHA-256 payload không khớp: \(path)"
        case .invalidManifest: return "Manifest Patch thiếu trường hoặc chứa dữ liệu không hợp lệ."
        case .outputExists: return "File đầu ra đã tồn tại; AKI không tự ghi đè."
        }
    }
}

/// AKI-owned ZIP patch format, schema v1. This is not a Totorox private-package clone.
enum AKIPatchPackageService {
    private static let manifestName = "manifest.json"
    private static let maximumRules = 20_000
    private static let maximumTotal = 1024 * 1024 * 1024

    static func create(fromReplacementZIP sourceURL: URL, name: String, author: String = "AKI", outputURL: URL) throws -> AKIPatchPackageSummary {
        guard !FileManager.default.fileExists(atPath: outputURL.path) else { throw AKIPatchPackageError.outputExists }
        let sourceArchive: Archive
        do { sourceArchive = try Archive(url: sourceURL, accessMode: .read) }
        catch { throw AKIPatchPackageError.invalidPackage }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AKI-Patch-Create-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var seen = Set<String>()
        var rules: [AKIPatchRule] = []
        var staged: [(String, URL)] = []
        var total: UInt64 = 0
        var count = 0

        for entry in sourceArchive {
            count += 1
            guard count <= AKIOverlayArchiveService.maximumEntries else { throw AKIOverlayArchiveError.tooManyEntries }
            guard entry.type == .file || entry.type == .directory else {
                throw AKIOverlayArchiveError.unsupportedEntry(entry.path)
            }
            guard let path = AKIChangeSessionStore.safeRelativePath(entry.path) else {
                throw AKIOverlayArchiveError.unsafePath(entry.path)
            }
            if entry.type == .directory { continue }
            guard seen.insert(path.lowercased()).inserted else { throw AKIOverlayArchiveError.duplicatePath(path) }
            guard entry.uncompressedSize <= AKIOverlayArchiveService.maximumSingleBytes else {
                throw AKIOverlayArchiveError.entryTooLarge(path)
            }
            let sum = total.addingReportingOverflow(entry.uncompressedSize)
            guard !sum.overflow, sum.partialValue <= maximumTotal else { throw AKIOverlayArchiveError.expandedTooLarge }
            total = sum.partialValue

            let payloadURL = tempRoot.appendingPathComponent("payload", isDirectory: true).appendingPathComponent(path)
            try FileManager.default.createDirectory(at: payloadURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try sourceArchive.extract(entry, to: payloadURL, bufferSize: 64 * 1024)
            let digest = try sha256File(payloadURL)
            let payloadPath = "payload/\(path)"
            rules.append(AKIPatchRule(relativePath: path, payloadPath: payloadPath, sha256: digest, size: entry.uncompressedSize))
            staged.append((payloadPath, payloadURL))
        }

        guard !rules.isEmpty, rules.count <= maximumRules else { throw AKIOverlayArchiveError.emptyArchive }
        let patchName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !patchName.isEmpty else { throw AKIPatchPackageError.invalidManifest }
        let manifest = AKIPatchManifest(schemaVersion: 1, id: UUID(), name: patchName, author: author, createdAt: Date(), rules: rules)
        let manifestURL = tempRoot.appendingPathComponent(manifestName)
        try JSONEncoder().encode(manifest).write(to: manifestURL, options: .atomic)

        let output = try Archive(url: outputURL, accessMode: .create)
        try output.addEntry(with: manifestName, fileURL: manifestURL, compressionMethod: .deflate, bufferSize: 64 * 1024)
        for (path, payloadURL) in staged {
            try output.addEntry(with: path, fileURL: payloadURL, compressionMethod: .deflate, bufferSize: 64 * 1024)
        }

        let reopened = try inspect(outputURL)
        guard reopened.id == manifest.id, reopened.fileCount == rules.count else {
            try? FileManager.default.removeItem(at: outputURL)
            throw AKIPatchPackageError.invalidPackage
        }
        return reopened
    }

    static func inspect(_ packageURL: URL) throws -> AKIPatchPackageSummary {
        let archive: Archive
        do { archive = try Archive(url: packageURL, accessMode: .read) }
        catch { throw AKIPatchPackageError.invalidPackage }
        guard let manifestEntry = archive.first(where: { $0.path == manifestName && $0.type == .file }) else {
            throw AKIPatchPackageError.missingManifest
        }
        var manifestData = Data()
        _ = try archive.extract(manifestEntry, bufferSize: 64 * 1024, consumer: { manifestData.append($0) })

        let manifest: AKIPatchManifest
        do { manifest = try JSONDecoder().decode(AKIPatchManifest.self, from: manifestData) }
        catch { throw AKIPatchPackageError.invalidManifest }
        guard manifest.schemaVersion == 1 else { throw AKIPatchPackageError.unsupportedVersion }
        guard !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !manifest.rules.isEmpty, manifest.rules.count <= maximumRules else {
            throw AKIPatchPackageError.invalidManifest
        }

        var seen = Set<String>()
        var pathKinds: [String: Bool] = [:]
        var total: UInt64 = 0
        for rule in manifest.rules {
            guard let target = AKIChangeSessionStore.safeRelativePath(rule.relativePath), target == rule.relativePath,
                  let payloadPath = AKIChangeSessionStore.safeRelativePath(rule.payloadPath), payloadPath == rule.payloadPath,
                  payloadPath.hasPrefix("payload/") else {
                throw AKIPatchPackageError.invalidManifest
            }
            let key = target.lowercased()
            guard seen.insert(key).inserted else { throw AKIPatchPackageError.duplicatePayload(target) }
            let components = target.split(separator: "/").map(String.init)
            var parent = ""
            for component in components.dropLast() {
                parent = parent.isEmpty ? component.lowercased() : parent + "/" + component.lowercased()
                if pathKinds[parent] == false { throw AKIPatchPackageError.duplicatePayload(parent) }
                pathKinds[parent] = true
            }
            if pathKinds[key] == true { throw AKIPatchPackageError.duplicatePayload(target) }
            pathKinds[key] = false

            guard let payloadEntry = archive.first(where: { $0.path == payloadPath && $0.type == .file }) else {
                throw AKIPatchPackageError.missingPayload(payloadPath)
            }
            guard payloadEntry.uncompressedSize == rule.size,
                  rule.size <= AKIOverlayArchiveService.maximumSingleBytes else {
                throw AKIPatchPackageError.invalidManifest
            }
            let sum = total.addingReportingOverflow(rule.size)
            guard !sum.overflow, sum.partialValue <= maximumTotal else { throw AKIOverlayArchiveError.expandedTooLarge }
            total = sum.partialValue
        }
        return AKIPatchPackageSummary(id: manifest.id, name: manifest.name, fileCount: manifest.rules.count, expandedBytes: total)
    }

    static func apply(_ packageURL: URL, to targetRoot: URL) throws -> (summary: AKIPatchPackageSummary, session: AKIChangeSession) {
        let summary = try inspect(packageURL)
        let archive = try Archive(url: packageURL, accessMode: .read)
        guard let manifestEntry = archive.first(where: { $0.path == manifestName && $0.type == .file }) else {
            throw AKIPatchPackageError.missingManifest
        }
        var manifestData = Data()
        _ = try archive.extract(manifestEntry, bufferSize: 64 * 1024, consumer: { manifestData.append($0) })
        let manifest = try JSONDecoder().decode(AKIPatchManifest.self, from: manifestData)

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AKI-Patch-Apply-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var files: [AKIOverlayFile] = []
        files.reserveCapacity(manifest.rules.count)
        for rule in manifest.rules {
            guard let entry = archive.first(where: { $0.path == rule.payloadPath && $0.type == .file }) else {
                throw AKIPatchPackageError.missingPayload(rule.payloadPath)
            }
            let destination = tempRoot.appendingPathComponent(rule.relativePath)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try archive.extract(entry, to: destination, bufferSize: 64 * 1024)
            guard try sha256File(destination) == rule.sha256 else {
                throw AKIPatchPackageError.digestMismatch(rule.relativePath)
            }
            files.append(AKIOverlayFile(relativePath: rule.relativePath, sourceURL: destination))
        }
        let session = try AKIChangeSessionStore().apply(files, to: targetRoot, name: "Patch · \(summary.name)")
        return (summary, session)
    }

    private static func sha256File(_ url: URL) throws -> String {
        var hasher = SHA256()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let data = try handle.read(upToCount: 64 * 1024) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}