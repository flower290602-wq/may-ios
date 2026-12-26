import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum PickedLibraryItem: Sendable {
    /// Zero-copy direct reference to a video inside iPhone Photos (0 bytes copied at pick time!).
    case directVideoAsset(
        assetId: String,
        suggestedName: String,
        mimeType: String,
        fileSize: Int64,
        duration: Double?,
        thumbData: Data?
    )
    /// Materialized temporary file (photos or NSItemProvider fallback).
    case pickedFile(
        file: PickedMediaFile,
        assetId: String?,
        thumbData: Data?,
        duration: Double?
    )
}

private final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
    }
}

struct PhotoLibraryPicker: UIViewControllerRepresentable {
    var onProgress: ((String) -> Void)? = nil
    var onItemReady: (PickedLibraryItem) -> Void
    var onBatchDone: ((Int, Int) -> Void)? = nil

    /// Requests Photo Library access once so PHPicker returns `assetIdentifier` for zero-copy instant video import.
    static func ensurePhotoAccessIfNeeded() async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onProgress: onProgress, onItemReady: onItemReady, onBatchDone: onBatchDone)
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

    final class Coordinator: NSObject, PHPickerViewControllerDelegate, @unchecked Sendable {
        private let onProgress: ((String) -> Void)?
        private let onItemReady: (PickedLibraryItem) -> Void
        private let onBatchDone: ((Int, Int) -> Void)?

        private static let knownVideoTypes = [
            "com.apple.quicktime-movie",
            "public.mpeg-4",
            "com.apple.m4v-video",
            UTType.movie.identifier
        ]
        private static let knownImageTypes = [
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

        init(
            onProgress: ((String) -> Void)?,
            onItemReady: @escaping (PickedLibraryItem) -> Void,
            onBatchDone: ((Int, Int) -> Void)?
        ) {
            self.onProgress = onProgress
            self.onItemReady = onItemReady
            self.onBatchDone = onBatchDone
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { return }

            let total = results.count
            let coordinator = self // keep alive until entire streaming batch completes

            // Batch-fetch all PHAssets upfront in 1 fast SQLite query (~2ms!).
            let assetIds = results.compactMap { $0.assetIdentifier }
            var assetsById: [String: PHAsset] = [:]
            if !assetIds.isEmpty {
                let fetched = PHAsset.fetchAssets(withLocalIdentifiers: assetIds, options: nil)
                fetched.enumerateObjects { asset, _, _ in
                    assetsById[asset.localIdentifier] = asset
                }
            }
            let assetLookup = assetsById

            Task.detached(priority: .userInitiated) {
                var readyCount = 0
                var failedCount = 0

                for (index, result) in results.enumerated() {
                    let asset = result.assetIdentifier.flatMap { assetLookup[$0] }

                    // 1. ZERO-COPY INSTANT PATH for videos with PHAsset access (< 30ms, 0 bytes copied!).
                    if let asset, asset.mediaType == .video {
                        if let direct = await Self.buildDirectVideoItem(for: asset) {
                            readyCount += 1
                            await MainActor.run {
                                coordinator.onItemReady(direct)
                            }
                            continue
                        }
                    }

                    // 2. DIRECT PHAssetResource PATH for photos (~10ms local, live iCloud % if remote!).
                    if let asset, asset.mediaType == .image {
                        if total > 1 {
                            await MainActor.run {
                                coordinator.onProgress?("Đang nhận \(index + 1) / \(total)…")
                            }
                        }
                        if let photoItem = await Self.extractPhotoAsset(asset, onProgress: { pct, isCloud in
                            Task { @MainActor in
                                if isCloud {
                                    coordinator.onProgress?("Đang tải từ iCloud · \(pct)%")
                                } else if pct > 0 && pct < 100 {
                                    coordinator.onProgress?("Đang nhận ảnh · \(pct)%")
                                }
                            }
                        }) {
                            readyCount += 1
                            await MainActor.run {
                                coordinator.onItemReady(photoItem)
                            }
                            continue
                        }
                    }

                    // 3. FALLBACK NSItemProvider path (when Photos permission is Limited/Denied).
                    await MainActor.run {
                        coordinator.onProgress?(total == 1 ? "Đang lấy từ Thư viện…" : "Đang lấy \(index + 1) / \(total)…")
                    }
                    if let fallback = await Self.loadViaItemProvider(
                        result.itemProvider,
                        assetId: result.assetIdentifier,
                        onPercent: { pct in
                            Task { @MainActor in
                                if pct > 0 && pct < 100 {
                                    coordinator.onProgress?("Đang lấy từ Thư viện · \(pct)%")
                                }
                            }
                        }
                    ) {
                        readyCount += 1
                        await MainActor.run {
                            coordinator.onItemReady(fallback)
                        }
                    } else {
                        failedCount += 1
                    }
                }

                let finalReady = readyCount
                let finalFailed = failedCount
                await MainActor.run {
                    coordinator.onProgress?("")
                    coordinator.onBatchDone?(finalReady, finalFailed)
                }
            }
        }

        // MARK: - Zero-Copy Direct Video PHAsset (< 30ms!)

        private static func buildDirectVideoItem(for asset: PHAsset) async -> PickedLibraryItem? {
            let resources = PHAssetResource.assetResources(for: asset)
            let primaryRes = resources.first(where: { $0.type == .fullSizeVideo })
                ?? resources.first(where: { $0.type == .video })
                ?? resources.first

            let rawName = primaryRes?.originalFilename ?? ""
            let uti = primaryRes?.uniformTypeIdentifier ?? "com.apple.quicktime-movie"
            let fallbackMime = MediaService.mimeType(for: uti) ?? "video/quicktime"
            let ext = MediaService.preferredExtension(for: fallbackMime)
            let suggestedName: String
            if rawName.isEmpty {
                suggestedName = "VID_\(Int(Date().timeIntervalSince1970)).\(ext)"
            } else {
                suggestedName = rawName
            }
            let mime = MediaService.resolveMimeType(filename: suggestedName, fallback: fallbackMime) ?? fallbackMime
            let fileSize: Int64
            if let res = primaryRes,
               res.responds(to: NSSelectorFromString("fileSize")),
               let num = res.value(forKey: "fileSize") as? NSNumber {
                fileSize = num.int64Value
            } else {
                fileSize = 0
            }
            let duration: Double? = asset.duration > 0 ? asset.duration : nil

            // Grab pre-cached thumbnail from Photos in ~10ms (no AVAssetImageGenerator!).
            let thumbData = await fetchQuickThumbnail(for: asset)

            return .directVideoAsset(
                assetId: asset.localIdentifier,
                suggestedName: suggestedName,
                mimeType: mime,
                fileSize: fileSize,
                duration: duration,
                thumbData: thumbData
            )
        }

        static func fetchQuickThumbnail(for asset: PHAsset) async -> Data? {
            await withCheckedContinuation { cont in
                let gate = OnceGate()
                let opts = PHImageRequestOptions()
                opts.deliveryMode = .highQualityFormat
                opts.resizeMode = .fast
                opts.isNetworkAccessAllowed = true
                opts.isSynchronous = false

                PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: CGSize(width: 420, height: 420),
                    contentMode: .aspectFill,
                    options: opts
                ) { image, info in
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    if degraded { return }
                    guard gate.claim() else { return }
                    let data = image?.jpegData(compressionQuality: 0.78)
                    cont.resume(returning: data)
                }
            }
        }

        // MARK: - Direct PHAssetResource Photo Extraction (~10ms local!)

        private static func extractPhotoAsset(
            _ asset: PHAsset,
            onProgress: @escaping @Sendable (Int, Bool) -> Void
        ) async -> PickedLibraryItem? {
            let resources = PHAssetResource.assetResources(for: asset)
            guard let resource = resources.first(where: { $0.type == .fullSizePhoto })
                ?? resources.first(where: { $0.type == .photo }) else {
                return nil
            }

            let uti = resource.uniformTypeIdentifier
            let fallbackMime = MediaService.mimeType(for: uti) ?? "image/jpeg"
            let rawName = resource.originalFilename
            let extFromName = (rawName as NSString).pathExtension.lowercased()
            let ext = extFromName.isEmpty ? MediaService.preferredExtension(for: fallbackMime) : extFromName
            let suggestedName = rawName.isEmpty ? "IMG_\(Int(Date().timeIntervalSince1970)).\(ext)" : rawName
            let mime = MediaService.resolveMimeType(filename: suggestedName, fallback: fallbackMime) ?? fallbackMime

            let destURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("may_pick_\(UUID().uuidString).\(ext)")

            let opts = PHAssetResourceRequestOptions()
            opts.isNetworkAccessAllowed = true
            opts.progressHandler = { progress in
                let pct = Int(round(max(0, min(1, progress)) * 100))
                onProgress(pct, true)
            }

            let ok: Bool = await withCheckedContinuation { cont in
                let gate = OnceGate()
                PHAssetResourceManager.default().writeData(for: resource, toFile: destURL, options: opts) { error in
                    guard gate.claim() else { return }
                    cont.resume(returning: error == nil)
                }
            }

            guard ok, FileManager.default.fileExists(atPath: destURL.path) else {
                try? FileManager.default.removeItem(at: destURL)
                return nil
            }

            let file = PickedMediaFile(tempURL: destURL, suggestedName: suggestedName, mimeType: mime)
            return .pickedFile(file: file, assetId: asset.localIdentifier, thumbData: nil, duration: nil)
        }

        // MARK: - Native-UTI Streaming NSItemProvider Fallback

        private static func pickNativeTypeIdentifier(for provider: NSItemProvider, isVideo: Bool) -> String? {
            // Check the item's OWN registered UTIs first so iOS never transcodes .mp4 <-> .mov or .heic -> .jpg!
            for reg in provider.registeredTypeIdentifiers {
                if let ut = UTType(reg) {
                    if isVideo && ut.conforms(to: .movie) {
                        return reg
                    }
                    if !isVideo && ut.conforms(to: .image) {
                        return reg
                    }
                }
            }
            let list = isVideo ? knownVideoTypes : knownImageTypes
            return list.first(where: { provider.hasItemConformingToTypeIdentifier($0) })
        }

        private static func loadViaItemProvider(
            _ provider: NSItemProvider,
            assetId: String?,
            onPercent: @escaping @Sendable (Int) -> Void
        ) async -> PickedLibraryItem? {
            let isVideo = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
                || provider.hasItemConformingToTypeIdentifier("com.apple.quicktime-movie")
                || provider.hasItemConformingToTypeIdentifier("public.mpeg-4")

            guard let primaryType = pickNativeTypeIdentifier(for: provider, isVideo: isVideo) else {
                return nil
            }

            if let file = await loadSingleRepresentation(provider: provider, typeId: primaryType, isVideo: isVideo, onPercent: onPercent) {
                return .pickedFile(file: file, assetId: assetId, thumbData: nil, duration: nil)
            }

            let fallbackType = isVideo ? UTType.movie.identifier : UTType.image.identifier
            if fallbackType != primaryType && provider.hasItemConformingToTypeIdentifier(fallbackType) {
                if let file = await loadSingleRepresentation(provider: provider, typeId: fallbackType, isVideo: isVideo, onPercent: onPercent) {
                    return .pickedFile(file: file, assetId: assetId, thumbData: nil, duration: nil)
                }
            }
            return nil
        }

        private static func loadSingleRepresentation(
            provider: NSItemProvider,
            typeId: String,
            isVideo: Bool,
            onPercent: @escaping @Sendable (Int) -> Void
        ) async -> PickedMediaFile? {
            final class ObservationBox: @unchecked Sendable {
                var observation: NSKeyValueObservation?
                func invalidate() {
                    observation?.invalidate()
                    observation = nil
                }
            }

            return await withCheckedContinuation { cont in
                let gate = OnceGate()
                let box = ObservationBox()
                let progress = provider.loadFileRepresentation(forTypeIdentifier: typeId) { tempURL, _ in
                    box.invalidate()
                    guard gate.claim() else { return }
                    guard let tempURL else {
                        cont.resume(returning: nil)
                        return
                    }
                    let copied = Self.captureTempFile(tempURL: tempURL, provider: provider, typeId: typeId, isVideo: isVideo)
                    cont.resume(returning: copied)
                }

                box.observation = progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
                    let pct = Int(round(max(0, min(1, p.fractionCompleted)) * 100))
                    onPercent(pct)
                }
            }
        }

        private static func captureTempFile(
            tempURL: URL,
            provider: NSItemProvider,
            typeId: String,
            isVideo: Bool
        ) -> PickedMediaFile? {
            let fallbackMime = MediaService.mimeType(for: typeId) ?? (isVideo ? "video/quicktime" : "image/jpeg")
            let ext = tempURL.pathExtension.isEmpty
                ? MediaService.preferredExtension(for: fallbackMime)
                : tempURL.pathExtension.lowercased()
            let destURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("may_pick_\(UUID().uuidString).\(ext)")

            // Try 0ms APFS move first; fall back to copy only if sandbox rejects moving the inbox file.
            do {
                try FileManager.default.moveItem(at: tempURL, to: destURL)
            } catch {
                do {
                    try FileManager.default.copyItem(at: tempURL, to: destURL)
                } catch {
                    return nil
                }
            }

            let suggestedBase = provider.suggestedName ?? tempURL.deletingPathExtension().lastPathComponent
            let fullName: String
            if (suggestedBase as NSString).pathExtension.isEmpty {
                fullName = "\(suggestedBase).\(ext)"
            } else {
                fullName = suggestedBase
            }
            let mime = MediaService.resolveMimeType(filename: fullName, fallback: fallbackMime) ?? fallbackMime
            return PickedMediaFile(tempURL: destURL, suggestedName: fullName, mimeType: mime)
        }
    }
}

// MARK: - Direct Zero-Copy PHAsset Video Resolver (Used During Upload & Preview)

enum PhotoAssetResolver {
    enum ResolvedVideoSource {
        /// Zero-copy direct URL inside iPhone Photos; keep `retainedAsset` alive while reading!
        case directURL(url: URL, retainedAsset: AVURLAsset)
        /// Single-pass extracted file inside pending directory (used for Slow-Mo AVComposition / fallback).
        case extractedFile(url: URL)
    }

    static func resolveVideo(
        assetId: String,
        fallbackDestURL: URL,
        onProgress: @escaping @Sendable (Int, Bool) -> Void
    ) async throws -> ResolvedVideoSource {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = fetched.firstObject else {
            throw MayError(.file, "Video không còn trong Thư viện Ảnh. Hãy chọn lại.")
        }

        // 1. Try zero-copy AVURLAsset first (instant ~20ms for local videos, downloads cleanly if in iCloud!).
        let avAsset: AVAsset? = await withCheckedContinuation { cont in
            let gate = OnceGate()
            let opts = PHVideoRequestOptions()
            opts.version = .current
            opts.deliveryMode = .highQualityFormat
            opts.isNetworkAccessAllowed = true
            opts.progressHandler = { progress, _, _, _ in
                let pct = Int(round(max(0, min(1, progress)) * 100))
                onProgress(pct, true)
            }

            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { avAsset, _, _ in
                guard gate.claim() else { return }
                cont.resume(returning: avAsset)
            }
        }

        if let urlAsset = avAsset as? AVURLAsset, urlAsset.url.isFileURL {
            // Verify our process can actually open & read the file bytes directly (0 bytes copied!).
            if let testHandle = try? FileHandle(forReadingFrom: urlAsset.url) {
                try? testHandle.close()
                return .directURL(url: urlAsset.url, retainedAsset: urlAsset)
            }
        }

        // 2. Fallback for Slow-Mo (AVComposition) or non-direct URL: 1-pass PHAssetResourceManager export straight to pendingURL.
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .fullSizeVideo })
            ?? resources.first(where: { $0.type == .video })
            ?? resources.first else {
            throw MayError(.file, "Không đọc được dữ liệu video từ Thư viện Ảnh.")
        }

        if FileManager.default.fileExists(atPath: fallbackDestURL.path) {
            try? FileManager.default.removeItem(at: fallbackDestURL)
        }

        let resOpts = PHAssetResourceRequestOptions()
        resOpts.isNetworkAccessAllowed = true
        resOpts.progressHandler = { progress in
            let pct = Int(round(max(0, min(1, progress)) * 100))
            onProgress(pct, true)
        }

        let writeError: Error? = await withCheckedContinuation { cont in
            let gate = OnceGate()
            PHAssetResourceManager.default().writeData(for: resource, toFile: fallbackDestURL, options: resOpts) { error in
                guard gate.claim() else { return }
                cont.resume(returning: error)
            }
        }

        if let writeError {
            try? FileManager.default.removeItem(at: fallbackDestURL)
            throw MayError(.file, "Không xuất được video: \(writeError.localizedDescription)")
        }

        guard FileManager.default.fileExists(atPath: fallbackDestURL.path) else {
            throw MayError(.file, "Không đọc được video từ Thư viện Ảnh.")
        }
        return .extractedFile(url: fallbackDestURL)
    }

    static func resolveAVAssetForPlayback(assetId: String) async -> AVAsset? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil)
        guard let asset = fetched.firstObject else { return nil }
        return await withCheckedContinuation { cont in
            let gate = OnceGate()
            let opts = PHVideoRequestOptions()
            opts.version = .current
            opts.deliveryMode = .automatic
            opts.isNetworkAccessAllowed = true
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { avAsset, _, _ in
                guard gate.claim() else { return }
                cont.resume(returning: avAsset)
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
