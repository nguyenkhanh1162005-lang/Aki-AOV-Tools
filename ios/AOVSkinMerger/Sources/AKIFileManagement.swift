import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import ZIPFoundation

struct AKIFileItem: Identifiable, Hashable {
    let url: URL
    let isDirectory: Bool
    let isSymbolicLink: Bool
    let size: Int64
    let modifiedAt: Date?
    var id: String { url.path }
    var name: String { url.lastPathComponent }

    init(url: URL) {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        isSymbolicLink = values?.isSymbolicLink ?? false
        isDirectory = !isSymbolicLink && (values?.isDirectory ?? false)
        size = Int64(values?.fileSize ?? 0)
        modifiedAt = values?.contentModificationDate
        self.url = url
    }
}

@MainActor
final class AKIFileWorkspace: ObservableObject {
    @Published private(set) var rootURL: URL?
    @Published private(set) var currentURL: URL?
    @Published private(set) var items: [AKIFileItem] = []
    @Published var statusMessage: String?
    @Published var errorMessage: String?
    @Published private(set) var clipboardLabel: String?

    private var scopeURL: URL?
    private var scopeStarted = false
    private var clipboardURL: URL?
    private var clipboardIsCut = false
    private let fm = FileManager.default

    deinit {
        if scopeStarted { scopeURL?.stopAccessingSecurityScopedResource() }
    }

    func selectFolder(_ url: URL) {
        closeFolder()
        scopeStarted = url.startAccessingSecurityScopedResource()
        scopeURL = url
        rootURL = url.standardizedFileURL
        currentURL = url.standardizedFileURL
        refresh()
    }

    func closeFolder() {
        if scopeStarted { scopeURL?.stopAccessingSecurityScopedResource() }
        scopeStarted = false
        scopeURL = nil
        rootURL = nil
        currentURL = nil
        items = []
    }

    var canNavigateUp: Bool {
        guard let rootURL, let currentURL else { return false }
        return currentURL.standardizedFileURL.path != rootURL.standardizedFileURL.path
    }

    func refresh() {
        guard let currentURL else { items = []; return }
        do {
            let urls = try fm.contentsOfDirectory(at: currentURL, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles])
            items = urls.map(AKIFileItem.init).sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func navigateInto(_ item: AKIFileItem) {
        guard item.isDirectory, !item.isSymbolicLink, let currentURL else { return }
        let next = item.url.standardizedFileURL
        guard isInsideRoot(next), !isSymbolicLink(next) else { errorMessage = "Đường dẫn thư mục không an toàn."; return }
        self.currentURL = next
        refresh()
    }

    func navigateUp() {
        guard canNavigateUp, let currentURL, let rootURL else { return }
        let parent = currentURL.deletingLastPathComponent().standardizedFileURL
        guard parent.path == rootURL.path || parent.path.hasPrefix(rootURL.path + "/") else { return }
        self.currentURL = parent
        refresh()
    }

    func createFolder(_ name: String) {
        guard let currentURL, let safe = safeName(name) else { errorMessage = "Tên thư mục không hợp lệ."; return }
        let url = currentURL.appendingPathComponent(safe, isDirectory: true)
        do {
            guard !fm.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
            try fm.createDirectory(at: url, withIntermediateDirectories: false)
            refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    func rename(_ item: AKIFileItem, to name: String) {
        guard let safe = safeName(name), isInsideRoot(item.url), !item.isSymbolicLink else {
            errorMessage = "Tên hoặc đường dẫn không hợp lệ."
            return
        }
        do {
            try validateTree(item.url)
            let destination = item.url.deletingLastPathComponent().appendingPathComponent(safe)
            guard !fm.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
            try fm.moveItem(at: item.url, to: destination)
            refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    func delete(_ item: AKIFileItem) {
        do {
            try validateTree(item.url)
            guard isInsideRoot(item.url) else { throw CocoaError(.fileReadNoPermission) }
            try fm.removeItem(at: item.url)
            refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    func copy(_ item: AKIFileItem, cut: Bool) {
        guard isInsideRoot(item.url), !item.isSymbolicLink else {
            errorMessage = "Không thể đưa symbolic link vào clipboard."
            return
        }
        do { try validateTree(item.url) }
        catch { errorMessage = error.localizedDescription; return }
        clipboardURL = item.url
        clipboardIsCut = cut
        clipboardLabel = (cut ? "Di chuyển: " : "Sao chép: ") + item.name
    }

    func paste() {
        guard let source = clipboardURL, let currentURL else { return }
        do {
            try validateTree(source)
            if source.hasDirectoryPath && currentURL.standardizedFileURL.path.hasPrefix(source.standardizedFileURL.path + "/") {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            let destination = currentURL.appendingPathComponent(source.lastPathComponent)
            guard !fm.fileExists(atPath: destination.path), isInsideRoot(currentURL) else { throw CocoaError(.fileWriteFileExists) }
            if clipboardIsCut { try fm.moveItem(at: source, to: destination) }
            else { try fm.copyItem(at: source, to: destination) }
            clipboardURL = nil
            clipboardLabel = nil
            refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    func duplicate(_ item: AKIFileItem) {
        do {
            try validateTree(item.url)
            let ext = item.url.pathExtension
            let base = item.url.deletingPathExtension().lastPathComponent
            var index = 1
            var destination: URL
            repeat {
                let suffix = index == 1 ? " copy" : " copy \(index)"
                let name = ext.isEmpty ? base + suffix : base + suffix + "." + ext
                destination = item.url.deletingLastPathComponent().appendingPathComponent(name)
                index += 1
            } while fm.fileExists(atPath: destination.path)
            try fm.copyItem(at: item.url, to: destination)
            refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    func importItems(_ urls: [URL]) {
        guard let currentURL else { return }
        let lease = AoVSecurityScopedAccess(urls: urls)
        var copied = 0
        var failures: [String] = []
        for source in urls {
            do {
                let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                try validateTree(source)
                var destination = currentURL.appendingPathComponent(source.lastPathComponent)
                if fm.fileExists(atPath: destination.path) {
                    destination = currentURL.appendingPathComponent("\(UUID().uuidString)-\(source.lastPathComponent)")
                }
                try fm.copyItem(at: source, to: destination)
                copied += 1
            } catch { failures.append("\(source.lastPathComponent): \(error.localizedDescription)") }
        }
        withExtendedLifetime(lease) { }
        refresh()
        statusMessage = "Đã nhập \(copied) mục." + (failures.isEmpty ? "" : "\n" + failures.joined(separator: "\n"))
    }

    func extractZIP(_ item: AKIFileItem) {
        guard item.url.pathExtension.lowercased() == "zip", let currentURL else { return }
        do {
            _ = try AKIOverlayArchiveService.inspect(item.url)
            let archive = try Archive(url: item.url, accessMode: .read)
            let name = item.url.deletingPathExtension().lastPathComponent
            let destination = currentURL.appendingPathComponent(name, isDirectory: true)
            guard !fm.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
            let staging = currentURL.appendingPathComponent(".aki-extract-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: staging) }
            for entry in archive where entry.type == .file {
                guard let path = AKIChangeSessionStore.safeRelativePath(entry.path), path == entry.path else {
                    throw AKIChangeSessionError.unsafePath(entry.path)
                }
                let output = staging.appendingPathComponent(path)
                try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try archive.extract(entry, to: output, bufferSize: 64 * 1024)
            }
            try fm.moveItem(at: staging, to: destination)
            refresh()
        } catch { errorMessage = error.localizedDescription }
    }

    func backup(_ item: AKIFileItem) {
        do {
            let record = try AKIManualBackupStore().backup(item.url)
            statusMessage = "Đã sao lưu \(record.originalName)."
        } catch { errorMessage = error.localizedDescription }
    }

    private func safeName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return name
    }

    private func isInsideRoot(_ url: URL) -> Bool {
        guard let rootURL else { return false }
        let root = rootURL.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    private func validateTree(_ url: URL) throws {
        guard !isSymbolicLink(url) else { throw AKIChangeSessionError.targetIsSymbolicLink(url.path) }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw AKIChangeSessionError.targetIsSymbolicLink(url.path) }
        if values.isDirectory == true {
            let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [], errorHandler: { _, _ in false })
            while let child = enumerator?.nextObject() as? URL {
                if isSymbolicLink(child) { throw AKIChangeSessionError.targetIsSymbolicLink(child.path) }
            }
        }
    }
}

struct AKIManualBackupRecord: Codable, Identifiable, Hashable {
    let id: UUID
    let createdAt: Date
    let originalName: String
    let backupRelativePath: String
    let isDirectory: Bool
}

struct AKIManualBackupStore {
    private let fm = FileManager.default

    private func root() throws -> URL {
        let docs = try fm.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let url = docs.appendingPathComponent("AKI Manual Backups", isDirectory: true)
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func backup(_ source: URL) throws -> AKIManualBackupRecord {
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true || values.isDirectory == true else {
            throw AKIChangeSessionError.sourceNotRegular(source.lastPathComponent)
        }
        let id = UUID()
        let session = try root().appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.createDirectory(at: session, withIntermediateDirectories: false)
        let dest = session.appendingPathComponent(source.lastPathComponent)
        try fm.copyItem(at: source, to: dest)
        let record = AKIManualBackupRecord(id: id, createdAt: Date(), originalName: source.lastPathComponent,
                                           backupRelativePath: source.lastPathComponent, isDirectory: values.isDirectory == true)
        try JSONEncoder().encode(record).write(to: session.appendingPathComponent("record.json"), options: .atomic)
        return record
    }

    func list() throws -> [AKIManualBackupRecord] {
        let dirs = try fm.contentsOfDirectory(at: root(), includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
        return dirs.compactMap { dir in
            guard let values = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let metadataURL = Optional(dir.appendingPathComponent("record.json")),
                  let metadataValues = try? metadataURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  metadataValues.isRegularFile == true, metadataValues.isSymbolicLink != true,
                  let data = try? Data(contentsOf: metadataURL),
                  let record = try? JSONDecoder().decode(AKIManualBackupRecord.self, from: data),
                  record.id.uuidString == dir.lastPathComponent else { return nil }
            return record
        }.sorted { $0.createdAt > $1.createdAt }
    }

    func restore(_ record: AKIManualBackupRecord, into folder: URL) throws {
        let folderValues = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard folderValues.isDirectory == true, folderValues.isSymbolicLink != true else { throw AKIChangeSessionError.invalidRoot }
        let session = try root().appendingPathComponent(record.id.uuidString, isDirectory: true)
        guard let safe = AKIChangeSessionStore.safeRelativePath(record.backupRelativePath), safe == record.backupRelativePath else {
            throw AKIChangeSessionError.unsafePath(record.backupRelativePath)
        }
        let source = safe.split(separator: "/").reduce(session) { $0.appendingPathComponent(String($1)) }
        let sourceValues = try source.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard sourceValues.isSymbolicLink != true, sourceValues.isRegularFile == true || sourceValues.isDirectory == true else {
            throw AKIChangeSessionError.missingBackup(record.originalName)
        }
        let destination = folder.appendingPathComponent(record.originalName)
        guard !fm.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        try fm.copyItem(at: source, to: destination)
    }

    func delete(_ record: AKIManualBackupRecord) throws {
        let session = try root().appendingPathComponent(record.id.uuidString, isDirectory: true)
        guard fm.fileExists(atPath: session.path) else { throw AKIChangeSessionError.sessionNotFound }
        try fm.removeItem(at: session)
    }
}

struct AKIAccessView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("Truy cập thông thường") {
                    Label("Thư mục do người dùng chọn trong Files", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("AKI dùng security-scoped URL do iOS cấp và chỉ thao tác trong phạm vi đã được chọn.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Quyền đặc quyền") {
                    Label("Kernel read/write: không khả dụng", systemImage: "lock.fill")
                    Label("Container riêng của ứng dụng khác: không khả dụng", systemImage: "lock.fill")
                    Text("Ứng dụng iOS thông thường không có API công khai để tự mở sandbox riêng của game hoặc ghi kernel. AKI không giả lập thành công và không chứa exploit.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Thiết bị") {
                    LabeledContent("Model", value: UIDevice.current.model)
                    LabeledContent("iOS", value: UIDevice.current.systemVersion)
                }
            }
            .navigationTitle("Quyền truy cập")
        }
    }
}

struct AKIBackupView: View {
    @State private var records: [AKIManualBackupRecord] = []
    @State private var showFolderPicker = false
    @State private var selectedRecord: AKIManualBackupRecord?
    @State private var alertText: String?
    private let store = AKIManualBackupStore()

    var body: some View {
        NavigationStack {
            List {
                if records.isEmpty { Text("Chưa có bản sao lưu.").foregroundStyle(.secondary) }
                ForEach(records) { record in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(record.originalName).font(.subheadline.weight(.semibold))
                        Text("\(record.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(record.isDirectory ? "Thư mục" : "File")")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button { selectedRecord = record; showFolderPicker = true } label: {
                                Label("Khôi phục", systemImage: "arrow.uturn.backward")
                            }
                            .buttonStyle(.bordered)
                            Spacer()
                            Button(role: .destructive) { remove(record) } label: { Image(systemName: "trash") }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Sao lưu & khôi phục")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { refresh() } label: { Image(systemName: "arrow.clockwise") } } }
            .onAppear(perform: refresh)
            .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                switch result {
                case .failure(let error): alertText = error.localizedDescription
                case .success(let urls):
                    guard let folder = urls.first, let selectedRecord else { return }
                    let lease = AoVSecurityScopedAccess(urls: [folder])
                    do {
                        try store.restore(selectedRecord, into: folder)
                        alertText = "Đã phục hồi \(selectedRecord.originalName)."
                    } catch { alertText = error.localizedDescription }
                    withExtendedLifetime(lease) { }
                }
            }
            .alert("Sao lưu", isPresented: Binding(get: { alertText != nil }, set: { if !$0 { alertText = nil } })) {
                Button("Đóng", role: .cancel) { alertText = nil }
            } message: { Text(alertText ?? "") }
        }
    }

    private func refresh() { records = (try? store.list()) ?? [] }
    private func remove(_ record: AKIManualBackupRecord) {
        do { try store.delete(record); refresh() }
        catch { alertText = error.localizedDescription }
    }
}

struct AKIFileWorkspaceView: View {
    @StateObject private var workspace = AKIFileWorkspace()
    @State private var showFolderPicker = false
    @State private var showImportPicker = false
    @State private var showNewFolder = false
    @State private var folderName = ""
    @State private var renameItem: AKIFileItem?
    @State private var renameValue = ""
    @State private var deleteItem: AKIFileItem?
    @State private var showBackups = false
    @State private var showAccess = false

    var body: some View {
        NavigationStack {
            Group {
                if workspace.currentURL == nil {
                    VStack(spacing: 14) {
                        Image(systemName: "folder.badge.questionmark").font(.system(size: 48)).foregroundStyle(.purple)
                        Text("Chưa chọn thư mục").font(.headline)
                        Text("Chọn thư mục trong Files. AKI chỉ thao tác trong phạm vi iOS cấp quyền.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button { showFolderPicker = true } label: { Label("Chọn thư mục", systemImage: "folder.badge.plus") }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                } else {
                    List {
                        if let clipboardLabel = workspace.clipboardLabel {
                            HStack {
                                Image(systemName: "clipboard")
                                Text(clipboardLabel).font(.caption).lineLimit(1)
                                Spacer()
                                Button("Dán") { workspace.paste() }.buttonStyle(.borderedProminent)
                            }
                        }
                        Section(workspace.currentURL?.lastPathComponent ?? "Thư mục") {
                            ForEach(workspace.items) { item in
                                HStack(spacing: 10) {
                                    Image(systemName: item.isDirectory ? "folder.fill" : "doc")
                                        .foregroundStyle(item.isDirectory ? .purple : .secondary)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name).lineLimit(1)
                                        Text(item.isDirectory ? "Thư mục" : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if item.isSymbolicLink { Image(systemName: "link.badge.plus").foregroundStyle(.orange) }
                                    else if item.isDirectory { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary) }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { if item.isDirectory { workspace.navigateInto(item) } }
                                .contextMenu {
                                    Button("Sao chép", systemImage: "doc.on.doc") { workspace.copy(item, cut: false) }
                                    Button("Di chuyển", systemImage: "scissors") { workspace.copy(item, cut: true) }
                                    Button("Nhân bản", systemImage: "plus.square.on.square") { workspace.duplicate(item) }
                                    Button("Sao lưu", systemImage: "externaldrive") { workspace.backup(item) }
                                    if !item.isDirectory && item.url.pathExtension.lowercased() == "zip" {
                                        Button("Giải nén", systemImage: "archivebox") { workspace.extractZIP(item) }
                                    }
                                    Button("Đổi tên", systemImage: "pencil") { renameItem = item; renameValue = item.name }
                                    Button("Xóa", systemImage: "trash", role: .destructive) { deleteItem = item }
                                }
                            }
                        }
                    }
                    .refreshable { workspace.refresh() }
                }
            }
            .navigationTitle("Thư mục")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack {
                        Button { showFolderPicker = true } label: { Image(systemName: "folder.badge.plus") }
                        if workspace.canNavigateUp { Button { workspace.navigateUp() } label: { Image(systemName: "arrow.up") } }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Nhập file", systemImage: "square.and.arrow.down") { showImportPicker = true }.disabled(workspace.currentURL == nil)
                        Button("Tạo thư mục", systemImage: "folder.badge.plus") { showNewFolder = true }.disabled(workspace.currentURL == nil)
                        Button("Dán", systemImage: "doc.on.clipboard") { workspace.paste() }.disabled(workspace.currentURL == nil)
                        Divider()
                        Button("Sao lưu & khôi phục", systemImage: "externaldrive.badge.timemachine") { showBackups = true }
                        Button("Quyền truy cập", systemImage: "lock.shield") { showAccess = true }
                        Button("Đóng thư mục", systemImage: "xmark.circle") { workspace.closeFolder() }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let url = urls.first { workspace.selectFolder(url) }
                if case .failure(let error) = result { workspace.errorMessage = error.localizedDescription }
            }
            .fileImporter(isPresented: $showImportPicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { workspace.importItems(urls) }
                if case .failure(let error) = result { workspace.errorMessage = error.localizedDescription }
            }
            .alert("Tạo thư mục", isPresented: $showNewFolder) {
                TextField("Tên thư mục", text: $folderName)
                Button("Hủy", role: .cancel) { folderName = "" }
                Button("Tạo") { workspace.createFolder(folderName); folderName = "" }
            }
            .alert("Đổi tên", isPresented: Binding(get: { renameItem != nil }, set: { if !$0 { renameItem = nil } })) {
                TextField("Tên mới", text: $renameValue)
                Button("Hủy", role: .cancel) { renameItem = nil }
                Button("Lưu") { if let item = renameItem { workspace.rename(item, to: renameValue) }; renameItem = nil }
            }
            .confirmationDialog("Xóa mục này?", isPresented: Binding(get: { deleteItem != nil }, set: { if !$0 { deleteItem = nil } }), titleVisibility: .visible) {
                Button("Xóa", role: .destructive) { if let item = deleteItem { workspace.delete(item) }; deleteItem = nil }
                Button("Hủy", role: .cancel) { deleteItem = nil }
            }
            .sheet(isPresented: $showBackups) { AKIBackupView() }
            .sheet(isPresented: $showAccess) { AKIAccessView() }
            .alert("Thông báo", isPresented: Binding(get: { workspace.errorMessage != nil || workspace.statusMessage != nil }, set: { if !$0 { workspace.errorMessage = nil; workspace.statusMessage = nil } })) {
                Button("Đóng", role: .cancel) { workspace.errorMessage = nil; workspace.statusMessage = nil }
            } message: { Text(workspace.errorMessage ?? workspace.statusMessage ?? "") }
        }
    }
}