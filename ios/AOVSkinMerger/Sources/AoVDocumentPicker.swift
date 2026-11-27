import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// A direct UIDocumentPicker bridge used instead of SwiftUI's fileImporter wrapper.
/// Keeping the delegate callback explicit makes selection, cancellation and errors
/// observable by the app while preserving the existing security-scoped copy engine.
struct AoVDocumentPicker: UIViewControllerRepresentable {
    let allowedContentTypes: [UTType]
    let allowsMultipleSelection: Bool
    let onPick: (Result<[URL], Error>) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: allowedContentTypes,
            asCopy: false
        )
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(
        _ uiViewController: UIDocumentPickerViewController,
        context: Context
    ) {
        // Refresh the coordinator callbacks if SwiftUI recreates the representable.
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        var onPick: (Result<[URL], Error>) -> Void
        var onCancel: () -> Void

        init(
            onPick: @escaping (Result<[URL], Error>) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard !urls.isEmpty else {
                onPick(.failure(PickerError.noSelection))
                return
            }
            onPick(.success(urls))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }

    enum PickerError: LocalizedError {
        case noSelection

        var errorDescription: String? {
            "iOS không trả về file nào từ ứng dụng Tệp. Hãy thử chọn lại."
        }
    }
}
