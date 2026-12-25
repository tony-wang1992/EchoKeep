import SwiftUI
import UIKit

/// 支持一次导出单个或多个文件（如超过 50 MB 自动拆分的 Part1..N）到「文件」App 或 iCloud 云盘。
struct DocumentExportSheet: UIViewControllerRepresentable {
    let urls: [URL]
    var onCompletion: (([URL]) -> Void)? = nil
    var onCancel: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(onCompletion: onCompletion, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        controller.shouldShowFileExtensions = true
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onCompletion: (([URL]) -> Void)?
        let onCancel: (() -> Void)?

        init(onCompletion: (([URL]) -> Void)?, onCancel: (() -> Void)?) {
            self.onCompletion = onCompletion
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onCompletion?(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel?()
        }
    }
}
