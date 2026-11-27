import SwiftUI
import UniformTypeIdentifiers

struct AKIPatchView: View {
    @State private var patchName = "Patch mới"
    @State private var packageURL: URL?
    @State private var packageSummary: AKIPatchPackageSummary?
    @State private var packageLease: AoVSecurityScopedAccess?
    @State private var targetFolder: URL?
    @State private var targetLease: AoVSecurityScopedAccess?
    @State private var sessions: [AKIChangeSession] = []
    @State private var showSourcePicker = false
    @State private var showPackagePicker = false
    @State private var showTargetPicker = false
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
                Section("Tạo gói Patch AKI") {
                    TextField("Tên Patch", text: $patchName)
                    Button { showSourcePicker = true } label: {
                        Label("Tạo Patch từ ZIP file thay thế", systemImage: "plus.square.on.square")
                    }
                    .disabled(working)
                    Text("AKI đóng gói các file trong ZIP thành manifest + payload, kèm SHA-256 để kiểm tra trước khi áp dụng.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Gói Patch đã chọn") {
                    Button { showPackagePicker = true } label: {
                        Label(packageURL?.lastPathComponent ?? "Chọn gói .akipatch.zip", systemImage: "doc.zipper")
                    }
                    if let packageSummary {
                        LabeledContent("Tên", value: packageSummary.name)
                        LabeledContent("Số file", value: "\(packageSummary.fileCount)")
                        LabeledContent("Dung lượng", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: packageSummary.expandedBytes), countStyle: .file))
                        if let packageURL {
                            ShareLink(item: packageURL) { Label("Chia sẻ gói Patch", systemImage: "square.and.arrow.up") }
                        }
                    }
                }
                Section("Nơi áp dụng") {
                    Button { showTargetPicker = true } label: {
                        Label(targetFolder?.lastPathComponent ?? "Chọn thư mục đích trong Files", systemImage: "folder.badge.plus")
                    }
                    Button { showApplyConfirmation = true } label: {
                        Label(working ? "Đang xử lý…" : "Áp dụng Patch và sao lưu file gốc", systemImage: "checkmark.shield.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(working || packageURL == nil || packageSummary == nil || targetFolder == nil)
                    Text("Patch chỉ ghi vào thư mục do người dùng tự chọn. Bundle ID trong package không cấp quyền truy cập container riêng tư của game.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Lịch sử Patch") {
                    if sessions.isEmpty { Text("Chưa có Patch nào được áp dụng.").foregroundStyle(.secondary) }
                    ForEach(sessions) { session in
                        VStack(alignment: .leading, spacing: 7) {
                            Text(session.name).font(.subheadline.weight(.semibold))
                            Text("\(session.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(session.entries.count) file · \(session.targetRootName)")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Khôi phục", systemImage: "arrow.uturn.backward") {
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
                Section("Tương thích") {
                    Text("Đây là định dạng Patch riêng của AKI, schema v1. Nó không tuyên bố đọc được gói Patch riêng tư/mã hóa của Totorox. Không có thao tác kernel, sandbox escape hay ghi thẳng vào container ứng dụng khác.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Patch")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { refresh() } label: { Image(systemName: "arrow.clockwise") } } }
            .onAppear(perform: refresh)
            .fileImporter(isPresented: $showSourcePicker, allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
                switch result {
                case .failure(let error): errorMessage = error.localizedDescription
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let lease = AoVSecurityScopedAccess(urls: [url])
                    working = true
                    Task {
                        do {
                            let output = try patchFolder().appendingPathComponent("\(UUID().uuidString).akipatch.zip")
                            let created = try await Task.detached(priority: .userInitiated) {
                                defer { withExtendedLifetime(lease) { } }
                                return try AKIPatchPackageService.create(fromReplacementZIP: url, name: patchName, outputURL: output)
                            }.value
                            packageURL = output
                            packageSummary = created
                            packageLease = nil
                            message = "Đã tạo Patch \(created.name), gồm \(created.fileCount) file."
                        } catch { errorMessage = error.localizedDescription }
                        working = false
                    }
                }
            }
            .fileImporter(isPresented: $showPackagePicker, allowedContentTypes: [.zip], allowsMultipleSelection: false) { result in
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
                                return try AKIPatchPackageService.inspect(url)
                            }.value
                            packageURL = url
                            packageSummary = inspected
                            packageLease = lease
                            message = "Đã kiểm tra gói Patch: \(inspected.name)."
                        } catch { errorMessage = error.localizedDescription }
                        working = false
                    }
                }
            }
            .fileImporter(isPresented: $showTargetPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                switch result {
                case .failure(let error): errorMessage = error.localizedDescription
                case .success(let urls):
                    guard let url = urls.first else { return }
                    targetFolder = url
                    targetLease = AoVSecurityScopedAccess(urls: [url])
                }
            }
            .confirmationDialog("Áp dụng Patch?", isPresented: $showApplyConfirmation, titleVisibility: .visible) {
                Button("Áp dụng và tạo snapshot", role: .destructive) { applyPatch() }
                Button("Hủy", role: .cancel) { }
            } message: {
                Text("Các file cùng đường dẫn sẽ được sao lưu trước khi thay thế. Thư mục đích: \(targetFolder?.lastPathComponent ?? "chưa chọn").")
            }
            .confirmationDialog("Khôi phục file trước Patch?", isPresented: $showRestoreConfirmation, titleVisibility: .visible) {
                Button("Khôi phục", role: .destructive) { restoreSelected() }
                Button("Hủy", role: .cancel) { selectedRestore = nil }
            } message: {
                Text("Chọn đúng thư mục đã dùng khi áp dụng Patch. File được tạo mới sẽ bị xóa; file cũ sẽ được phục hồi từ snapshot.")
            }
            .alert("AKI Patch", isPresented: Binding(get: { message != nil || errorMessage != nil }, set: { if !$0 { message = nil; errorMessage = nil } })) {
                Button("Đóng", role: .cancel) { message = nil; errorMessage = nil }
            } message: { Text(errorMessage ?? message ?? "") }
        }
    }

    private func patchFolder() throws -> URL {
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = docs.appendingPathComponent("AKI Patches", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func applyPatch() {
        guard let packageURL, let targetFolder else { return }
        let heldPackage = packageLease
        let heldTarget = targetLease
        working = true
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    defer { withExtendedLifetime((heldPackage, heldTarget)) { } }
                    return try AKIPatchPackageService.apply(packageURL, to: targetFolder)
                }.value
                message = "Đã áp dụng Patch \(result.summary.name), \(result.session.entries.count) file. Snapshot đã lưu để khôi phục."
                refresh()
            } catch { errorMessage = error.localizedDescription }
            working = false
        }
    }

    private func restoreSelected() {
        guard let selectedRestore, let targetFolder else { errorMessage = "Hãy chọn đúng thư mục đích trước."; return }
        let heldTarget = targetLease
        working = true
        Task {
            do {
                let failures = try await Task.detached(priority: .userInitiated) {
                    defer { withExtendedLifetime(heldTarget) { } }
                    return try store.restore(selectedRestore, into: targetFolder)
                }.value
                message = failures.isEmpty ? "Đã khôi phục dữ liệu trước Patch." : "Khôi phục một phần:\n" + failures.joined(separator: "\n")
                refresh()
            } catch { errorMessage = error.localizedDescription }
            selectedRestore = nil
            working = false
        }
    }

    private func refresh() {
        do { sessions = try store.listSessions().filter { $0.name.hasPrefix("Patch ·") } }
        catch { errorMessage = error.localizedDescription }
    }

    private func removeSession(_ session: AKIChangeSession) {
        do { try store.delete(session); refresh(); message = "Đã xóa lịch sử và snapshot của Patch." }
        catch { errorMessage = error.localizedDescription }
    }
}