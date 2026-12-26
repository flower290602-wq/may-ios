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
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPicked: ([PickedMediaFile]) -> Void
        private static let preferredVideoTypeIds = [
            "public.mpeg-4",
            "com.apple.quicktime-movie",
            "com.apple.m4v-video",
            UTType.movie.identifier
        ]
        private static let preferredImageTypeIds = [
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
                let chosenType: String?
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    chosenType = Self.preferredVideoTypeIds.first(where: { provider.hasItemConformingToTypeIdentifier($0) })
                        ?? UTType.movie.identifier
                } else {
                    chosenType = Self.preferredImageTypeIds.first(where: { provider.hasItemConformingToTypeIdentifier($0) })
                }
                guard let chosenType, provider.hasItemConformingToTypeIdentifier(chosenType) else { continue }
                let isVideoType = (chosenType == UTType.movie.identifier || Self.preferredVideoTypeIds.contains(chosenType))

                group.enter()
                provider.loadFileRepresentation(forTypeIdentifier: chosenType) { tempURL, _ in
                    defer { group.leave() }
                    guard let tempURL else { return }

                    let fallbackMime = MediaService.mimeType(for: chosenType) ?? (isVideoType ? "video/mp4" : "image/jpeg")
                    let ext = tempURL.pathExtension.isEmpty
                        ? MediaService.preferredExtension(for: fallbackMime)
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
                        fallback: fallbackMime
                    ) ?? fallbackMime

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
