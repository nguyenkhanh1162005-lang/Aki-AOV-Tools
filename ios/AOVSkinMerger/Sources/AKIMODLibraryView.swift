import SwiftUI
import UniformTypeIdentifiers

private struct AKIMODLibraryItem: Identifiable, Hashable {
    let url: URL
    let size: Int64
    let modifiedAt: Date?
    var id: String { url.path }
}

struct AKIMODLibraryView: View {
    let onSendToMerge: ([URL]) -> Void

    @State private var items: [AKIMODLibraryItem] = []
    @State private var selectedPaths = Set<String>()
    @State private var isImporting = false
    @State private var showImporter = false
    @State private var alertText: String?
    @State private var deleteURL: URL?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "shippingbox.fill").font(.title2).foregroundStyle(.purple)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Thư viện MOD trên iPhone").font(.headline)
                            Text("Lưu cục bộ. Chọn nhiều ZIP rồi gửi sang tab Gộp MOD.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 5)
                    HStack {
                        Button { showImporter = true } label: {
                            Label(isImporting ? "Đang nhập…" : "Nhập ZIP", systemImage: "plus.circle.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isImporting)
                        Spacer()
                        Button {
                            let urls = items.filter { selectedPaths.contains($0.id) }.map(\.url)
                            guard !urls.isEmpty else { return }
                            onSendToMerge(urls)
                        } label: {
                            Label("Gửi sang Gộp (\(selectedPaths.count))", systemImage: "arrowshape.turn.up.right")
                        }
                        .buttonStyle(.bordered)
                        .disabled(selectedPaths.isEmpty)
                    }
                }

                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "shippingbox").font(.system(size: 38)).foregroundStyle(.secondary)
                        Text("Thư viện đang trống").font(.headline)
                        Text("Nhập các gói MOD dạng ZIP để lưu và quản lý tại đây.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
                } else {
                    Section("Đã lưu · \(items.count) ZIP") {
                        ForEach(items) { item in
                            HStack(spacing: 10) {
                                Button {
                                    if selectedPaths.contains(item.id) { selectedPaths.remove(item.id) }
                                    else { selectedPaths.insert(item.id) }
                                } label: {
                                    Image(systemName: selectedPaths.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .font(.title3).foregroundStyle(selectedPaths.contains(item.id) ? .purple : .secondary)
                                }
                                .buttonStyle(.plain)
                                Image(systemName: "doc.zipper").foregroundStyle(.purple)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.url.lastPathComponent).font(.subheadline.weight(.semibold)).lineLimit(1)
                                    Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                ShareLink(item: item.url) { Image(systemName: "square.and.arrow.up") }
                                    .buttonStyle(.plain)
                            }
                            .contextMenu {
                                Button("Chọn để gộp", systemImage: "checkmark.circle") { selectedPaths.insert(item.id) }
                                Button("Xóa khỏi thư viện", systemImage: "trash", role: .destructive) { deleteURL = item.url }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Thư viện MOD")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { refresh() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
            .onAppear(perform: refresh)
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.zip], allowsMultipleSelection: true) { result in
                importFiles(result)
            }
            .confirmationDialog("Xóa ZIP khỏi thư viện?", isPresented: Binding(get: { deleteURL != nil }, set: { if !$0 { deleteURL = nil } }), titleVisibility: .visible) {
                Button("Xóa", role: .destructive) {
                    if let url = deleteURL {
                        try? FileManager.default.removeItem(at: url)
                        selectedPaths.remove(url.path)
                        refresh()
                    }
                    deleteURL = nil
                }
                Button("Hủy", role: .cancel) { deleteURL = nil }
            }
            .alert("Thư viện MOD", isPresented: Binding(get: { alertText != nil }, set: { if !$0 { alertText = nil } })) {
                Button("Đóng", role: .cancel) { alertText = nil }
            } message: { Text(alertText ?? "") }
        }
    }

    private func libraryFolder() throws -> URL {
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = documents.appendingPathComponent("MODLibrary", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func refresh() {
        do {
            let folder = try libraryFolder()
            let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles])
            items = urls.compactMap { url in
                guard url.pathExtension.lowercased() == "zip",
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
                return AKIMODLibraryItem(url: url, size: Int64(values.fileSize ?? 0), modifiedAt: values.contentModificationDate)
            }.sorted { ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast) }
            selectedPaths.formIntersection(Set(items.map(\.id)))
        } catch { alertText = error.localizedDescription }
    }

    private func importFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error): alertText = error.localizedDescription
        case .success(let urls):
            guard !urls.isEmpty else { return }
            let lease = AoVSecurityScopedAccess(urls: urls)
            isImporting = true
            Task {
                do {
                    let folder = try libraryFolder()
                    let report = try await Task.detached(priority: .userInitiated) {
                        try AoVSourceFileImporter.copy(urls, into: folder, securityScopeLease: lease)
                    }.value
                    refresh()
                    isImporting = false
                    alertText = report.errors.isEmpty
                        ? "Đã lưu \(report.importedURLs.count) ZIP vào thư viện trên iPhone."
                        : "Đã nhập \(report.importedURLs.count)/\(urls.count) file. " + report.errors.joined(separator: "\n")
                } catch {
                    isImporting = false
                    alertText = error.localizedDescription
                }
            }
        }
    }
}