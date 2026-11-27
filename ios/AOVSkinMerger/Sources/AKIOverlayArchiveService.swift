import Foundation
import ZIPFoundation

struct AKIOverlayArchiveSummary: Sendable {
    let fileCount: Int
    let expandedBytes: UInt64
    let filePaths: [String]
}

enum AKIOverlayArchiveError: LocalizedError {
    case invalidArchive, emptyArchive, unsafePath(String), duplicatePath(String)
    case unsupportedEntry(String), tooManyEntries, entryTooLarge(String), expandedTooLarge

    var errorDescription: String? {
        switch self {
        case .invalidArchive: return "Không mở được ZIP hoặc cấu trúc ZIP bị lỗi."
        case .emptyArchive: return "ZIP không chứa file để áp dụng."
        case .unsafePath(let path): return "ZIP chứa đường dẫn không an toàn: \(path)"
        case .duplicatePath(let path): return "ZIP có đường dẫn trùng hoặc xung đột: \(path)"
        case .unsupportedEntry(let path): return "ZIP chứa mục không hỗ trợ: \(path)"
        case .tooManyEntries: return "ZIP vượt giới hạn 20.000 mục."
        case .entryTooLarge(let path): return "File quá lớn: \(path)"
        case .expandedTooLarge: return "Tổng dữ liệu sau giải nén vượt 1 GiB."
        }
    }
}

/// Inspects and stages ordinary ZIP overlays. It never writes to the selected target folder.
enum AKIOverlayArchiveService {
    static let maximumEntries = 20_000
    static let maximumSingleBytes: UInt64 = 512 * 1024 * 1024
    static let maximumExpandedBytes: UInt64 = 1024 * 1024 * 1024

    static func inspect(_ url: URL) throws -> AKIOverlayArchiveSummary {
        let archive: Archive
        do { archive = try Archive(url: url, accessMode: .read) }
        catch { throw AKIOverlayArchiveError.invalidArchive }

        var seen = Set<String>()
        var pathKinds: [String: Bool] = [:] // true = directory, false = file
        var paths: [String] = []
        var expanded: UInt64 = 0
        var entries = 0

        for entry in archive {
            entries += 1
            guard entries <= maximumEntries else { throw AKIOverlayArchiveError.tooManyEntries }
            guard entry.type == .file || entry.type == .directory else {
                throw AKIOverlayArchiveError.unsupportedEntry(entry.path)
            }
            guard let safe = AKIChangeSessionStore.safeRelativePath(entry.path) else {
                throw AKIOverlayArchiveError.unsafePath(entry.path)
            }
            let isDirectory = entry.type == .directory
            let components = safe.split(separator: "/").map(String.init)
            var parent = ""
            for component in components.dropLast() {
                parent = parent.isEmpty ? component.lowercased() : parent + "/" + component.lowercased()
                if pathKinds[parent] == false { throw AKIOverlayArchiveError.duplicatePath(parent) }
                pathKinds[parent] = true
            }
            let key = safe.lowercased()
            if let previous = pathKinds[key] {
                guard isDirectory && previous else { throw AKIOverlayArchiveError.duplicatePath(safe) }
            } else {
                pathKinds[key] = isDirectory
            }
            if isDirectory { continue }
            guard seen.insert(key).inserted else { throw AKIOverlayArchiveError.duplicatePath(safe) }
            guard entry.uncompressedSize <= maximumSingleBytes else { throw AKIOverlayArchiveError.entryTooLarge(safe) }
            let sum = expanded.addingReportingOverflow(entry.uncompressedSize)
            guard !sum.overflow, sum.partialValue <= maximumExpandedBytes else {
                throw AKIOverlayArchiveError.expandedTooLarge
            }
            expanded = sum.partialValue
            paths.append(safe)
        }

        guard !paths.isEmpty else { throw AKIOverlayArchiveError.emptyArchive }
        return AKIOverlayArchiveSummary(fileCount: paths.count, expandedBytes: expanded, filePaths: paths.sorted())
    }

    static func apply(_ archiveURL: URL, to targetRoot: URL, name: String) throws -> AKIChangeSession {
        let summary = try inspect(archiveURL)
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AKI-Overlay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let archive = try Archive(url: archiveURL, accessMode: .read)
        var files: [AKIOverlayFile] = []
        files.reserveCapacity(summary.fileCount)
        var count: UInt64 = 0

        for entry in archive where entry.type == .file {
            guard let path = AKIChangeSessionStore.safeRelativePath(entry.path), path == entry.path else {
                throw AKIOverlayArchiveError.unsafePath(entry.path)
            }
            let sum = count.addingReportingOverflow(entry.uncompressedSize)
            guard !sum.overflow, sum.partialValue <= maximumExpandedBytes else {
                throw AKIOverlayArchiveError.expandedTooLarge
            }
            count = sum.partialValue
            let destination = tempRoot.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try archive.extract(entry, to: destination, bufferSize: 64 * 1024)
            files.append(AKIOverlayFile(relativePath: path, sourceURL: destination))
        }
        return try AKIChangeSessionStore().apply(files, to: targetRoot, name: name)
    }
}