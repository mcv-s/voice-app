import PhotosUI
import SwiftUI

struct PhotosImportPicker: UIViewControllerRepresentable {
    var receive: ([NSItemProvider]) -> Void
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .videos
        configuration.selectionLimit = 0
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(receive: receive) }
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var receive: ([NSItemProvider]) -> Void
        init(receive: @escaping ([NSItemProvider]) -> Void) { self.receive = receive }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            receive(results.map(\.itemProvider))
        }
    }
}
