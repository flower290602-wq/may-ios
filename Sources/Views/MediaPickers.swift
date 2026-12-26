import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct PhotoLibraryPicker: UIViewControllerRepresentable {
    var onProgress: ((String) -> Void)? = nil
    var onPicked: ([PickedMediaFile], Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onProgress: onProgress, onPicked: onPicked)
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
        private let onProgress: ((String) -> Void)?
        private let onPicked: ([PickedMediaFile], Int) -> Void

        // Prefer iPhone's native QuickTime (.mov) / generic movie BEFORE mp4 to avoid slow iOS transcoding!
        private static let preferredVideoTypeIds = [
            "com.apple.quicktime-movie",
            UTType.movie.identifier,
            "public.mpeg-4",
            "com.apple.m4v-video"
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

        init(onProgress: ((String) -> Void)?, onPicked: @escaping ([PickedMediaFile], Int) -> Void) {
            self.onProgress = onProgress
            self.onPicked = onPicked
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { return }

            let total = results.count
            DispatchQueue.main.async {
                self.onProgress?(total == 1 ? "Đang lấy từ Thư viện…" : "Đang lấy \(total) mục từ Thư viện…")
            }

            let group = DispatchGroup()
            let syncQueue = DispatchQueue(label: "com.may.phpicker.collect")
            var collected: [(Int, PickedMediaFile)] = []
            var failedCount = 0
            var progresses: [Progress] = []

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                let isVideoItem = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                    || provider.hasItemConformingToTypeIdentifier("com.apple.quicktime-movie")
                    || provider.hasItemConformingToTypeIdentifier("public.mpeg-4")

                let chosenType: String?
                if isVideoItem {
                    chosenType = Self.preferredVideoTypeIds.first(where: { provider.hasItemConformingToTypeIdentifier($0) })
                        ?? UTType.movie.identifier
                } else {
                    chosenType = Self.preferredImageTypeIds.first(where: { provider.hasItemConformingToTypeIdentifier($0) })
                }

                guard let primaryType = chosenType else {
                    syncQueue.sync { failedCount += 1 }
                    continue
                }

                group.enter()
                let prog = loadItem(
                    provider: provider,
                    primaryType: primaryType,
                    isVideo: isVideoItem
                ) { picked in
                    syncQueue.sync {
                        if let picked {
                            collected.append((index, picked))
                        } else {
                            failedCount += 1
                        }
                    }
                    group.leave()
                }
                if let prog {
                    syncQueue.sync { progresses.append(prog) }
                }
            }

            // Poll NSProgress smoothly on main run loop to display real extraction/iCloud download percentage.
            let progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self else { return }
                let (avgFraction, doneCount) = syncQueue.sync { () -> (Double, Int) in
                    let done = collected.count + failedCount
                    guard !progresses.isEmpty else { return (0, done) }
                    let sum = progresses.reduce(0.0) { $0 + max(0, min(1, $1.fractionCompleted)) }
                    return (sum / Double(progresses.count), done)
                }
                let pct = Int(round(avgFraction * 100))
                if pct > 0 && pct < 100 {
                    self.onProgress?("Đang lấy từ Thư viện · \(pct)%")
                } else if total > 1 {
                    self.onProgress?("Đang lấy \(min(total, doneCount + 1)) / \(total)…")
                } else {
                    self.onProgress?("Đang lấy từ Thư viện…")
                }
            }

            group.notify(queue: .main) {
                progressTimer.invalidate()
                self.onProgress?("")
                let (ordered, failed) = syncQueue.sync {
                    (collected.sorted { $0.0 < $1.0 }.map { $0.1 }, failedCount)
                }
                self.onPicked(ordered, failed)
            }
        }

        private func loadItem(
            provider: NSItemProvider,
            primaryType: String,
            isVideo: Bool,
            completion: @escaping (PickedMediaFile?) -> Void
        ) -> Progress? {
            provider.loadFileRepresentation(forTypeIdentifier: primaryType) { tempURL, _ in
                if let tempURL, let copied = Self.copyPickedFile(tempURL: tempURL, provider: provider, typeId: primaryType, isVideo: isVideo) {
                    completion(copied)
                    return
                }
                // Fallback to generic UTType.movie / UTType.image if specific UTI failed.
                let fallbackType = isVideo ? UTType.movie.identifier : UTType.image.identifier
                if fallbackType != primaryType && provider.hasItemConformingToTypeIdentifier(fallbackType) {
                    _ = provider.loadFileRepresentation(forTypeIdentifier: fallbackType) { fallbackURL, _ in
                        if let fallbackURL, let copied = Self.copyPickedFile(tempURL: fallbackURL, provider: provider, typeId: fallbackType, isVideo: isVideo) {
                            completion(copied)
                        } else {
                            completion(nil)
                        }
                    }
                } else {
                    completion(nil)
                }
            }
        }

        private static func copyPickedFile(
            tempURL: URL,
            provider: NSItemProvider,
            typeId: String,
            isVideo: Bool
        ) -> PickedMediaFile? {
            let fallbackMime = MediaService.mimeType(for: typeId) ?? (isVideo ? "video/quicktime" : "image/jpeg")
            let ext = tempURL.pathExtension.isEmpty
                ? MediaService.preferredExtension(for: fallbackMime)
                : tempURL.pathExtension.lowercased()
            let copiedURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("may_pick_\(UUID().uuidString).\(ext)")

            do {
                try FileManager.default.copyItem(at: tempURL, to: copiedURL)
            } catch {
                return nil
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

            return PickedMediaFile(tempURL: copiedURL, suggestedName: fullName, mimeType: mime)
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
