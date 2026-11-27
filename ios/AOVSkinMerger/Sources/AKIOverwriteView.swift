import SwiftUI
import UniformTypeIdentifiers

struct AKIOverwriteView: View {
    @State private var archiveURL: URL?
    @State private var archiveLease: AoVSecurityScopedAccess?
    @State private var summary: AKIOverlayArchiveSummary?
    @State private var targetFolder: URL?
    @State private var targetLease: AoVSecurityScopedAccess?
    @State private var sessions: [AKIChangeSession] = []
    @State private var showArchivePicker = false
    @State private var showFolderPicker = false
    @State private var selectedRestore: AKIChangeSession?
    @State private var showApplyConfirmation = false
    @State private var showRestoreConfirmation = false
    @State private var working = false
    @State private var message: String?
    @State private var errorMessage: String?
    private let store = AKIChangeSessionStore()

    var body: some View {
        NavigationStack {
            List {
                Section("Nguồn và thư mục đích") {
                    Button { showArchivePicker = true } label: {
                        Label(archiveURL?.lastPathComponent ?? "Chọn ZIP cần ghi đè", systemImage: "doc.zipper")
                    }
                    Button { showFolderPicker = true } label: {
                        Label(targetFolder?.lastPathComponent ?? "Chọn thư mục đích trong Files", systemImage: "folder.badge.plus")
                    }
                    if let summary {
                        LabeledContent("Số file", value: "\(summary.fileCount)")
                        LabeledContent("Dung lượng giải nén", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: summary.expandedBytes), countStyle: .file))
                    }
                    Button { showApplyConfirmation = true } label: {
                        Label(working ? "Đang xử lý…" : "Sao lưu gốc rồi ghi đè", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(working || archiveURL == nil || summary == nil || targetFolder == nil)
                }
                Section("An toàn") {
                    Text("AKI kiểm tra ZIP và đường dẫn trước khi ghi. File gốc được snapshot vào AKI Change Backups. Nếu commit lỗi, app cố gắng rollback các file đã thay đổi.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Text("Chỉ ghi vào thư mục do người dùng tự chọn trong Files. App không tự mở container riêng tư của game trên iOS stock.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Lịch sử Overwrite") {
                    if sessions.isEmpty { Text("Chưa có phiên ghi đè.").foregroundStyle(.secondary) }
                    ForEach(sessions) { session in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(session.name).font(.subheadline.weight(.semibold))
                            Text("\(session.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(session.entries.count) file · \(session.targetRootName)")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Khôi phục bản gốc", systemImage: "arrow.uturn.backward") {
                                    selectedRestore = session; showRestoreConfirmation = true
                                }
                                .buttonStyle(.bordered)
                                .disabled(session.status == "restored")
                                Spacer()
                                Button(role: .destructive) { removeSession(session) } label: { Image(systemName: "trash") }
                                    .buttonStyle(.bordered)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("Ghi đè tệp")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { refresh() } label: { Image(systemName: "arrow.clockwise") } } }
            .onAppear(perform: refresh)
            .fileImporter(isPresented: $showArchivePicker, allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
                switch result {
                case .failure(let error): errorMessage = error.localizedDescription
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let lease = AoVSecurityScopedAccess(urls: [url])
                    working = true
                    Task {
                        do {
                            let inspected = try await Task.detached(priority: .userInitiated) {
                                defer { withExtendedLifetime(lease) { } }
                                return try AKIOverlayArchiveService.inspect(url)
                            }.value
                            archiveURL = url
                            archiveLease = lease
                            summary = inspected
                            message = "Đã kiểm tra ZIP: \(inspected.fileCount) file."
                        } catch { errorMessage = error.localizedDescription }
                        working = false
                    }
                }
            }
            .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                switch result {
                case .failure(let error): errorMessage = error.localizedDescription
                case .success(let urls):
                    guard let url = urls.first else { return }
                    targetLease = AoVSecurityScopedAccess(urls: [url])
                    targetFolder = url
                }
            }
            .confirmationDialog("Ghi đè các file trong thư mục đã chọn?", isPresented: $showApplyConfirmation, titleVisibility: .visible) {
                Button("Sao lưu rồi ghi đè", role: .destructive) { applyArchive() }
                Button("Hủy", role: .cancel) { }
            } message: {
                Text("AKI sẽ giữ snapshot cho file cũ và ghi các file trong ZIP vào \(targetFolder?.lastPathComponent ?? "thư mục đích").")
            }
            .confirmationDialog("Khôi phục bản gốc?", isPresented: $showRestoreConfirmation, titleVisibility: .visible) {
                Button("Khôi phục", role: .destructive) { restoreSelected() }
                Button("Hủy", role: .cancel) { selectedRestore = nil }
            } message: {
                Text("Cần chọn đúng thư mục đích đã dùng khi tạo phiên. File mới được tạo bởi lần ghi đè sẽ bị xóa.")
            }
            .alert("AKI Overwrite", isPresented: Binding(get: { message != nil || errorMessage != nil }, set: { if !$0 { message = nil; errorMessage = nil } })) {
                Button("Đóng", role: .cancel) { message = nil; errorMessage = nil }
            } message: { Text(errorMessage ?? message ?? "") }
        }
    }

    private func applyArchive() {
        guard let archiveURL, let targetFolder else { return }
        let heldArchive = archiveLease
        let heldTarget = targetLease
        working = true
        Task {
            do {
                let session = try await Task.detached(priority: .userInitiated) {
                    defer { withExtendedLifetime((heldArchive, heldTarget)) { } }
                    return try AKIOverlayArchiveService.apply(archiveURL, to: targetFolder,
                        name: "Overwrite · \(archiveURL.deletingPathExtension().lastPathComponent)")
                }.value
                message = "Đã ghi \(session.entries.count) file. Snapshot gốc đã lưu để khôi phục."
                refresh()
            } catch { errorMessage = error.localizedDescription }
            working = false
        }
    }

    private func restoreSelected() {
        guard let selectedRestore, let targetFolder else { errorMessage = "Hãy chọn thư mục đích trước."; return }
        let heldTarget = targetLease
        working = true
        Task {
            do {
                let failures = try await Task.detached(priority: .userInitiated) {
                    defer { withExtendedLifetime(heldTarget) { } }
                    return try store.restore(selectedRestore, into: targetFolder)
                }.value
                message = failures.isEmpty ? "Đã khôi phục bản gốc." : "Khôi phục một phần:\n" + failures.joined(separator: "\n")
                refresh()
            } catch { errorMessage = error.localizedDescription }
            selectedRestore = nil
            working = false
        }
    }

    private func refresh() {
        do { sessions = try store.listSessions().filter { $0.name.hasPrefix("Overwrite ·") } }
        catch { errorMessage = error.localizedDescription }
    }

    private func removeSession(_ session: AKIChangeSession) {
        do { try store.delete(session); refresh(); message = "Đã xóa phiên và snapshot." }
        catch { errorMessage = error.localizedDescription }
    }
}