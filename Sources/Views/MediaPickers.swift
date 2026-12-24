import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PhotoLibraryPicker: UIViewControllerRepresentable {
    var onPicked: ([PickedMediaFile]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 0 // Unlimited multi-select
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPicked: ([PickedMediaFile]) -> Void
        private static let preferredTypeIds = [
            "public.heic",
            "public.heif",
            "com.adobe.raw-image",
            "public.jpeg",
            "public.png",
            "org.webmproject.webp",
            "com.compuserve.gif",
            "public.tiff",
            UTType.image.identifier
        ]

        init(onPicked: @escaping ([PickedMediaFile]) -> Void) {
            self.onPicked = onPicked
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { return }

            let group = DispatchGroup()
            let syncQueue = DispatchQueue(label: "com.may.phpicker.collect")
            var collected: [(Int, PickedMediaFile)] = []

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                let chosenType = Self.preferredTypeIds.first(where: { provider.hasItemConformingToTypeIdentifier($0) })
                    ?? UTType.image.identifier
                guard provider.hasItemConformingToTypeIdentifier(chosenType) else { continue }

                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: chosenType) { tempURL, _ in
                    defer { group.leave() }
                    guard let tempURL else { return }

                    let ext = tempURL.pathExtension.isEmpty
                        ? MediaService.preferredExtension(for: MediaService.mimeType(for: chosenType) ?? "image/jpeg")
                        : tempURL.pathExtension.lowercased()
                    let copiedURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("may_pick_\(UUID().uuidString).\(ext)")

                    do {
                        try FileManager.default.copyItem(at: tempURL, to: copiedURL)
                    } catch {
                        return
                    }

                    let suggestedBase = provider.suggestedName ?? tempURL.deletingPathExtension().lastPathComponent
                    let fullName: String
                    if (suggestedBase as NSString).pathExtension.isEmpty {
                        fullName = "\(suggestedBase).\(ext)"
                    } else {
                        fullName = suggestedBase
                    }
                    let mime = MediaService.resolveMimeType(
                        filename: fullName,
                        fallback: MediaService.mimeType(for: chosenType)
                    ) ?? "image/jpeg"

                    let picked = PickedMediaFile(tempURL: copiedURL, suggestedName: fullName, mimeType: mime)
                    syncQueue.sync {
                        collected.append((index, picked))
                    }
                }
            }

            group.notify(queue: .main) {
                let ordered = collected.sorted { $0.0 < $1.0 }.map { $0.1 }
                self.onPicked(ordered)
            }
        }
    }
}

struct CameraCapturePicker: UIViewControllerRepresentable {
    var onCaptured: (PickedMediaFile) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCaptured: onCaptured, onError: onError)
    }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let onCaptured: (PickedMediaFile) -> Void
        private let onError: (String) -> Void

        init(onCaptured: @escaping (PickedMediaFile) -> Void, onError: @escaping (String) -> Void) {
            self.onCaptured = onCaptured
            self.onError = onError
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            picker.dismiss(animated: true)
            guard let image = info[.originalImage] as? UIImage else {
                onError("Không lấy được ảnh từ máy ảnh.")
                return
            }
            do {
                let file = try MediaService.writeCameraImage(image)
                onCaptured(file)
            } catch {
                onError(error.localizedDescription)
            }
        }
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    var onComplete: (() -> Void)? = nil

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            onComplete?()
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
