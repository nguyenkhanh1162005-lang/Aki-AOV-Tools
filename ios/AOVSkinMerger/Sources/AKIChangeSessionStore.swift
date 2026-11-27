import Foundation

struct AKIOverlayFile: Sendable {
    let relativePath: String
    let sourceURL: URL
}

struct AKIChangeBackupEntry: Codable, Hashable, Sendable {
    let relativePath: String
    let backupRelativePath: String?
    let wasNewFile: Bool
    let originalSize: UInt64
    let writtenSize: UInt64
}

struct AKIChangeSession: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    let targetRootPath: String
    let targetRootName: String
    var status: String
    let entries: [AKIChangeBackupEntry]
}

enum AKIChangeSessionError: LocalizedError {
    case invalidRoot, emptyOperation, tooManyFiles, tooLarge
    case unsafePath(String), duplicatePath(String), sourceNotRegular(String)
    case targetIsDirectory(String), targetIsSymbolicLink(String), parentIsNotDirectory(String)
    case missingBackup(String), wrongTargetFolder, sessionNotFound, rollbackFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidRoot: return "Thư mục đích không hợp lệ hoặc không còn quyền truy cập."
        case .emptyOperation: return "Không có file nào để áp dụng."
        case .tooManyFiles: return "Một thao tác không được vượt quá 20.000 file."
        case .tooLarge: return "Dữ liệu giải nén vượt giới hạn 1 GiB hoặc một file vượt 512 MiB."
        case .unsafePath(let path): return "Đường dẫn không an toàn: \(path)"
        case .duplicatePath(let path): return "Gói chứa đường dẫn trùng hoặc xung đột: \(path)"
        case .sourceNotRegular(let path): return "Payload không phải file thông thường: \(path)"
        case .targetIsDirectory(let path): return "Đích đang là thư mục, không thể thay bằng file: \(path)"
        case .targetIsSymbolicLink(let path): return "Từ chối symbolic link tại: \(path)"
        case .parentIsNotDirectory(let path): return "Thành phần cha không phải thư mục: \(path)"
        case .missingBackup(let path): return "Không tìm thấy snapshot gốc: \(path)"
        case .wrongTargetFolder: return "Hãy chọn đúng thư mục đích đã dùng khi áp dụng lần trước."
        case .sessionNotFound: return "Không tìm thấy phiên thay đổi trong kho AKI."
        case .rollbackFailed(let detail): return "Thao tác thất bại và rollback chưa hoàn tất: \(detail)"
        }
    }
}

/// Applies overlays only inside a user-selected directory. Existing targets are
/// snapshotted before commit; failed batches are rolled back in reverse order.
struct AKIChangeSessionStore {
    private let fileManager = FileManager.default
    private let maximumFiles = 20_000
    private let maximumSingleBytes: UInt64 = 512 * 1024 * 1024
    private let maximumTotalBytes: UInt64 = 1024 * 1024 * 1024

    func apply(_ files: [AKIOverlayFile], to root: URL, name: String) throws -> AKIChangeSession {
        try validateRoot(root)
        guard !files.isEmpty else { throw AKIChangeSessionError.emptyOperation }
        guard files.count <= maximumFiles else { throw AKIChangeSessionError.tooManyFiles }

        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = canonicalRoot.path
        var seen = Set<String>()
        var pathKinds: [String: Bool] = [:]
        var total: UInt64 = 0
        var prepared: [(file: AKIOverlayFile, destination: URL, size: UInt64, existed: Bool)] = []
        prepared.reserveCapacity(files.count)

        for file in files {
            guard let safePath = Self.safeRelativePath(file.relativePath), safePath == file.relativePath else {
                throw AKIChangeSessionError.unsafePath(file.relativePath)
            }
            let key = safePath.lowercased()
            guard seen.insert(key).inserted else { throw AKIChangeSessionError.duplicatePath(safePath) }
            let components = safePath.split(separator: "/").map(String.init)
            var parent = ""
            for component in components.dropLast() {
                parent = parent.isEmpty ? component.lowercased() : parent + "/" + component.lowercased()
                if pathKinds[parent] == false { throw AKIChangeSessionError.duplicatePath(parent) }
                pathKinds[parent] = true
            }
            if pathKinds[key] == true { throw AKIChangeSessionError.duplicatePath(safePath) }
            pathKinds[key] = false

            let sourceValues = try file.sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard sourceValues.isSymbolicLink != true, sourceValues.isRegularFile == true else {
                throw AKIChangeSessionError.sourceNotRegular(safePath)
            }
            let size = UInt64(max(sourceValues.fileSize ?? 0, 0))
            guard size <= maximumSingleBytes else { throw AKIChangeSessionError.tooLarge }
            let sum = total.addingReportingOverflow(size)
            guard !sum.overflow, sum.partialValue <= maximumTotalBytes else { throw AKIChangeSessionError.tooLarge }
            total = sum.partialValue

            let destination = safeDestination(safePath, root: canonicalRoot)
            let boundary = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            guard destination.standardizedFileURL.path.hasPrefix(boundary) else {
                throw AKIChangeSessionError.unsafePath(safePath)
            }
            let existed = try validateTargetPath(destination, root: canonicalRoot, createParents: false)
            prepared.append((file, destination, size, existed))
        }

        let sessionID = UUID()
        let sessionDirectory = try backupRoot().appendingPathComponent(sessionID.uuidString, isDirectory: true)
        let originalsDirectory = sessionDirectory.appendingPathComponent("originals", isDirectory: true)
        try fileManager.createDirectory(at: originalsDirectory, withIntermediateDirectories: true)

        var backupEntries: [AKIChangeBackupEntry] = []
        do {
            for item in prepared {
                let backupRelative = item.existed ? "originals/\(item.file.relativePath)" : nil
                if let backupRelative {
                    let backupURL = safeDestination(backupRelative, root: sessionDirectory)
                    try fileManager.createDirectory(at: backupURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fileManager.copyItem(at: item.destination, to: backupURL)
                }
                backupEntries.append(AKIChangeBackupEntry(
                    relativePath: item.file.relativePath,
                    backupRelativePath: backupRelative,
                    wasNewFile: !item.existed,
                    originalSize: item.existed ? fileSize(item.destination) : 0,
                    writtenSize: item.size
                ))
            }

            var committed = 0
            do {
                for item in prepared {
                    _ = try validateTargetPath(item.destination, root: canonicalRoot, createParents: true)
                    let parent = item.destination.deletingLastPathComponent()
                    let stagedTarget = parent.appendingPathComponent(".aki-\(UUID().uuidString).partial")
                    do {
                        try fileManager.copyItem(at: item.file.sourceURL, to: stagedTarget)
                        // Include the current item in rollback before removing its original.
                        committed += 1
                        if fileManager.fileExists(atPath: item.destination.path) {
                            let values = try item.destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                            guard values.isSymbolicLink != true else { throw AKIChangeSessionError.targetIsSymbolicLink(item.file.relativePath) }
                            guard values.isDirectory != true else { throw AKIChangeSessionError.targetIsDirectory(item.file.relativePath) }
                            try fileManager.removeItem(at: item.destination)
                        }
                        try fileManager.moveItem(at: stagedTarget, to: item.destination)
                    } catch {
                        try? fileManager.removeItem(at: stagedTarget)
                        throw error
                    }
                }
            } catch {
                var rollbackErrors: [String] = []
                for index in (0..<committed).reversed() {
                    let item = prepared[index]
                    do {
                        if fileManager.fileExists(atPath: item.destination.path) {
                            try fileManager.removeItem(at: item.destination)
                        }
                        if item.existed {
                            let backup = safeDestination("originals/\(item.file.relativePath)", root: sessionDirectory)
                            try fileManager.createDirectory(at: item.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try fileManager.copyItem(at: backup, to: item.destination)
                        }
                    } catch {
                        rollbackErrors.append("\(item.file.relativePath): \(error.localizedDescription)")
                    }
                }
                if rollbackErrors.isEmpty {
                    try? fileManager.removeItem(at: sessionDirectory)
                    throw error
                }
                let failedSession = AKIChangeSession(
                    id: sessionID, name: name, createdAt: Date(), targetRootPath: rootPath,
                    targetRootName: root.lastPathComponent, status: "rollback-needed", entries: backupEntries
                )
                try write(failedSession, to: sessionDirectory)
                throw AKIChangeSessionError.rollbackFailed(rollbackErrors.joined(separator: "; "))
            }

            let session = AKIChangeSession(
                id: sessionID, name: name, createdAt: Date(), targetRootPath: rootPath,
                targetRootName: root.lastPathComponent, status: "applied", entries: backupEntries
            )
            try write(session, to: sessionDirectory)
            return session
        } catch {
            if !fileManager.fileExists(atPath: sessionDirectory.appendingPathComponent("session.json").path) {
                try? fileManager.removeItem(at: sessionDirectory)
            }
            throw error
        }
    }

    func listSessions() throws -> [AKIChangeSession] {
        let root = try backupRoot()
        let directories = try fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        )
        return directories.compactMap { directory in
            guard let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let infoURL = Optional(directory.appendingPathComponent("session.json")),
                  let infoValues = try? infoURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  infoValues.isRegularFile == true, infoValues.isSymbolicLink != true,
                  let data = try? Data(contentsOf: infoURL),
                  let session = try? JSONDecoder().decode(AKIChangeSession.self, from: data),
                  directory.lastPathComponent == session.id.uuidString else { return nil }
            return session
        }.sorted { $0.createdAt > $1.createdAt }
    }

    func restore(_ session: AKIChangeSession, into root: URL) throws -> [String] {
        try validateRoot(root)
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL
        guard canonicalRoot.path == session.targetRootPath else { throw AKIChangeSessionError.wrongTargetFolder }
        let directory = try sessionDirectory(for: session.id)
        let verified = try loadSession(at: directory)
        var failures: [String] = []

        for entry in verified.entries {
            do {
                guard let path = Self.safeRelativePath(entry.relativePath), path == entry.relativePath else {
                    throw AKIChangeSessionError.unsafePath(entry.relativePath)
                }
                let destination = safeDestination(path, root: canonicalRoot)
                _ = try validateTargetPath(destination, root: canonicalRoot, createParents: true)

                var backupURL: URL?
                if !entry.wasNewFile {
                    guard let backupPath = entry.backupRelativePath,
                          let safeBackup = Self.safeRelativePath(backupPath), safeBackup == backupPath else {
                        throw AKIChangeSessionError.missingBackup(path)
                    }
                    let candidate = safeDestination(safeBackup, root: directory)
                    guard fileManager.fileExists(atPath: candidate.path) else { throw AKIChangeSessionError.missingBackup(path) }
                    let backupValues = try candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard backupValues.isRegularFile == true, backupValues.isSymbolicLink != true else {
                        throw AKIChangeSessionError.missingBackup(path)
                    }
                    backupURL = candidate
                }
                if fileManager.fileExists(atPath: destination.path) {
                    let values = try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard values.isSymbolicLink != true else { throw AKIChangeSessionError.targetIsSymbolicLink(path) }
                    guard values.isDirectory != true else { throw AKIChangeSessionError.targetIsDirectory(path) }
                }
                if let backupURL {
                    let temp = destination.deletingLastPathComponent().appendingPathComponent(".aki-restore-\(UUID().uuidString).partial")
                    try fileManager.copyItem(at: backupURL, to: temp)
                    if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
                    try fileManager.moveItem(at: temp, to: destination)
                } else if fileManager.fileExists(atPath: destination.path) {
                    try fileManager.removeItem(at: destination)
                }
            } catch {
                failures.append("\(entry.relativePath): \(error.localizedDescription)")
            }
        }

        var updated = verified
        updated.status = failures.isEmpty ? "restored" : "restore-partial"
        try write(updated, to: directory)
        return failures
    }

    func delete(_ session: AKIChangeSession) throws {
        let directory = try sessionDirectory(for: session.id)
        _ = try loadSession(at: directory)
        try fileManager.removeItem(at: directory)
    }

    static func safeRelativePath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty, !rawPath.hasPrefix("/"), !rawPath.contains("\\"), !rawPath.contains("\0"), !rawPath.contains(":") else { return nil }
        let normalized = rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(where: { $0 == ".." || $0 == "." || $0.isEmpty }),
              !rawPath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return parts.joined(separator: "/")
    }

    private func validateRoot(_ root: URL) throws {
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw AKIChangeSessionError.invalidRoot }
    }

    private func validateTargetPath(_ destination: URL, root: URL, createParents: Bool) throws -> Bool {
        let base = root.standardizedFileURL.path
        let path = destination.standardizedFileURL.path
        guard path.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { throw AKIChangeSessionError.unsafePath(path) }
        let relative = String(path.dropFirst(base.count + 1))
        guard let safe = Self.safeRelativePath(relative), safe == relative else { throw AKIChangeSessionError.unsafePath(relative) }
        let components = safe.split(separator: "/").map(String.init)
        var current = root
        for (index, component) in components.enumerated() {
            current.appendPathComponent(component)
            let isFinal = index == components.count - 1
            let values = try? current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true else { throw AKIChangeSessionError.targetIsSymbolicLink(component) }
            if fileManager.fileExists(atPath: current.path) {
                let resolved = try current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard resolved.isSymbolicLink != true else { throw AKIChangeSessionError.targetIsSymbolicLink(component) }
                if isFinal {
                    guard resolved.isDirectory != true else { throw AKIChangeSessionError.targetIsDirectory(safe) }
                } else {
                    guard resolved.isDirectory == true else { throw AKIChangeSessionError.parentIsNotDirectory(component) }
                }
            } else if !isFinal && createParents {
                try fileManager.createDirectory(at: current, withIntermediateDirectories: false)
            }
        }
        return fileManager.fileExists(atPath: destination.path)
    }

    private func safeDestination(_ relativePath: String, root: URL) -> URL {
        relativePath.split(separator: "/").reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    private func backupRoot() throws -> URL {
        let documents = try fileManager.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let root = documents.appendingPathComponent("AKI Change Backups", isDirectory: true)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func sessionDirectory(for id: UUID) throws -> URL {
        let directory = try backupRoot().appendingPathComponent(id.uuidString, isDirectory: true)
        guard fileManager.fileExists(atPath: directory.path) else { throw AKIChangeSessionError.sessionNotFound }
        return directory
    }

    private func loadSession(at directory: URL) throws -> AKIChangeSession {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw AKIChangeSessionError.sessionNotFound }
        let info = directory.appendingPathComponent("session.json")
        let infoValues = try info.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard infoValues.isRegularFile == true, infoValues.isSymbolicLink != true else { throw AKIChangeSessionError.sessionNotFound }
        let data = try Data(contentsOf: info)
        let session = try JSONDecoder().decode(AKIChangeSession.self, from: data)
        guard directory.lastPathComponent == session.id.uuidString else { throw AKIChangeSessionError.sessionNotFound }
        return session
    }

    private func write(_ session: AKIChangeSession, to directory: URL) throws {
        try JSONEncoder().encode(session).write(to: directory.appendingPathComponent("session.json"), options: .atomic)
    }

    private func fileSize(_ url: URL) -> UInt64 {
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }
}