import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import PDFKit
import UIKit
import UniformTypeIdentifiers

struct PickedMediaFile: Sendable {
    let tempURL: URL
    let suggestedName: String
    let mimeType: String
}

enum MediaService {
    private static let allowedMimeTypes: Set<String> = [
        "image/jpeg", "image/png", "image/webp", "image/gif",
        "image/heif", "image/heic", "image/avif", "image/tiff",
        "image/bmp", "image/x-adobe-dng",
        "video/mp4", "video/quicktime", "video/x-m4v", "video/webm",
        "application/pdf"
    ]

    private static let extToMime: [String: String] = [
        "heif": "image/heif",
        "heic": "image/heic",
        "dng": "image/x-adobe-dng",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "png": "image/png",
        "webp": "image/webp",
        "gif": "image/gif",
        "avif": "image/avif",
        "tif": "image/tiff",
        "tiff": "image/tiff",
        "bmp": "image/bmp",
        "mp4": "video/mp4",
        "mov": "video/quicktime",
        "m4v": "video/x-m4v",
        "webm": "video/webm",
        "pdf": "application/pdf"
    ]

    static func isVideoMime(_ mime: String) -> Bool {
        mime.lowercased().hasPrefix("video/")
    }

    static func isPDFMime(_ mime: String) -> Bool {
        mime.lowercased() == "application/pdf"
    }

    static func formatDuration(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "" }
        let total = Int(round(seconds))
        let mins = total / 60
        let secs = total % 60
        if mins >= 60 {
            return String(format: "%d:%02d:%02d", mins / 60, mins % 60, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }

    static func sanitizeFilename(_ raw: String, fallbackExt: String = "jpg") -> String {
        let cleaned = raw.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            if scalar == "/" || scalar == "\\" || v <= 0x1F {
                return "_"
            }
            return Character(scalar)
        }
        let str = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = str.count > 170 ? String(str.suffix(170)) : str
        if trimmed.isEmpty {
            return "IMG_\(Int(Date().timeIntervalSince1970)).\(fallbackExt)"
        }
        return trimmed
    }

    static func resolveMimeType(filename: String, fallback: String?) -> String? {
        let ext = (filename as NSString).pathExtension.lowercased()
        let candidate = extToMime[ext] ?? fallback?.lowercased() ?? ""
        return allowedMimeTypes.contains(candidate) ? candidate : nil
    }

    static func mimeType(for typeIdentifier: String) -> String? {
        if let utType = UTType(typeIdentifier), let mime = utType.preferredMIMEType?.lowercased() {
            if allowedMimeTypes.contains(mime) {
                return mime
            }
        }
        switch typeIdentifier.lowercased() {
        case "public.heic": return "image/heic"
        case "public.heif": return "image/heif"
        case "com.adobe.raw-image": return "image/x-adobe-dng"
        case "public.jpeg": return "image/jpeg"
        case "public.png": return "image/png"
        case "org.webmproject.webp": return "image/webp"
        case "com.compuserve.gif": return "image/gif"
        case "public.tiff": return "image/tiff"
        case "com.microsoft.bmp": return "image/bmp"
        case "public.mpeg-4": return "video/mp4"
        case "com.apple.quicktime-movie": return "video/quicktime"
        case "com.apple.m4v-video": return "video/x-m4v"
        default: return nil
        }
    }

    static func preferredExtension(for mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "image/heic": return "heic"
        case "image/heif": return "heif"
        case "image/x-adobe-dng": return "dng"
        case "image/png": return "png"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        case "image/tiff": return "tiff"
        case "image/avif": return "avif"
        case "image/bmp": return "bmp"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        case "video/webm": return "webm"
        case "application/pdf": return "pdf"
        default: return "jpg"
        }
    }

    /// Streams file in 1 MB chunks to compute SHA-256 and byte size without loading large photos into RAM.
    static func hashAndSize(of fileURL: URL) throws -> (hash: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalSize: Int64 = 0
        let chunkSize = 4_194_304

        while true {
            let chunk: Data = try autoreleasepool {
                try handle.read(upToCount: chunkSize) ?? Data()
            }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            totalSize += Int64(chunk.count)
        }

        let digest = hasher.finalize()
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return (hex, totalSize)
    }

    /// Lightweight JPEG thumbnail from file URL via ImageIO (low RAM, EXIF-aware).
    static func makeThumbnailData(from fileURL: URL, maxPixelSize: Int = 340) -> Data? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.76)
    }

    static func makeThumbnailData(from data: Data, maxPixelSize: Int = 340) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.76)
    }

    /// Crisp Retina display-size JPEG (up to 1600px long edge) for instant full-screen viewing.
    static func makeDisplayData(from fileURL: URL, maxPixelSize: Int = 1600) -> Data? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.86)
    }

    static func makeDisplayData(from data: Data, maxPixelSize: Int = 1600) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.86)
    }

    /// Decodes a UIImage off the main thread with ImageIO Retina downsampling + preparingForDisplay()
    /// so each display bitmap uses ~8-10 MB instead of ~48 MB (eliminates swipe GPU hitches & RAM eviction).
    static func decodeForDisplay(data: Data, maxPixelSize: Int = 1800) -> UIImage? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                let img = UIImage(cgImage: cgImage)
                return img.preparingForDisplay() ?? img
            }
        }
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }

    static func decodeForDisplay(fileURL: URL, maxPixelSize: Int = 1800) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let img = UIImage(cgImage: cgImage)
        return img.preparingForDisplay() ?? img
    }

    static func imageByteCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        return Int(image.size.width * image.size.height * image.scale * image.scale * 4)
    }

    private static func makeResizedJPEG(from source: CGImageSource, maxPixelSize: Int, quality: CGFloat) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let uiImage = UIImage(cgImage: cgImage)
        return uiImage.jpegData(compressionQuality: quality)
    }

    /// Renders a crisp page-1 JPEG thumbnail from a local PDF file using PDFKit.
    static func makePDFThumbnailData(from fileURL: URL, maxPixelSize: CGFloat = 420) -> Data? {
        guard let doc = PDFDocument(url: fileURL) else { return nil }
        return makePDFThumbnailData(from: doc, maxPixelSize: maxPixelSize)
    }

    static func makePDFThumbnailData(from data: Data, maxPixelSize: CGFloat = 420) -> Data? {
        guard let doc = PDFDocument(data: data) else { return nil }
        return makePDFThumbnailData(from: doc, maxPixelSize: maxPixelSize)
    }

    private static func makePDFThumbnailData(from doc: PDFDocument, maxPixelSize: CGFloat) -> Data? {
        guard let page = doc.page(at: 0) else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let scale = min(maxPixelSize / bounds.width, maxPixelSize / bounds.height)
        let size = CGSize(width: max(80, floor(bounds.width * scale)), height: max(80, floor(bounds.height * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let img = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let cg = ctx.cgContext
            cg.translateBy(x: 0, y: size.height)
            cg.scaleBy(x: size.width / bounds.width, y: -(size.height / bounds.height))
            cg.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
            page.draw(with: .mediaBox, to: cg)
        }
        return img.jpegData(compressionQuality: 0.80)
    }

    /// Extracts a lightweight JPEG thumbnail and duration from a local video file.
    static func makeVideoThumbnailAndDuration(from fileURL: URL) -> (thumbData: Data?, duration: Double?) {
        let asset = AVURLAsset(url: fileURL)
        let seconds = CMTimeGetSeconds(asset.duration)
        let duration: Double? = (seconds.isFinite && seconds > 0) ? seconds : nil

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 480, height: 480)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        let targetTime = CMTime(seconds: min(0.2, max(0, (duration ?? 0) * 0.1)), preferredTimescale: 600)
        if let cgImage = try? generator.copyCGImage(at: targetTime, actualTime: nil) {
            let data = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.78)
            return (data, duration)
        }
        return (nil, duration)
    }

    /// Burns a crisp transparent Timemark overlay image into a recorded video using hardware-accelerated AVAssetExportSession.
    static func finalizeRecordedVideo(inputURL: URL, timemark: TimemarkStamp?) async -> PickedMediaFile {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let baseName = "VID_\(formatter.string(from: Date()))"

        guard let timemark, timemark.hasVisibleContent else {
            return PickedMediaFile(tempURL: inputURL, suggestedName: "\(baseName).mov", mimeType: "video/quicktime")
        }

        if let stampedURL = await exportVideoWithTimemark(inputURL: inputURL, stamp: timemark) {
            try? FileManager.default.removeItem(at: inputURL)
            return PickedMediaFile(tempURL: stampedURL, suggestedName: "\(baseName).mp4", mimeType: "video/mp4")
        }

        return PickedMediaFile(tempURL: inputURL, suggestedName: "\(baseName).mov", mimeType: "video/quicktime")
    }

    private static func exportVideoWithTimemark(inputURL: URL, stamp: TimemarkStamp) async -> URL? {
        let asset = AVURLAsset(url: inputURL)
        guard let videoTrack = asset.tracks(withMediaType: .video).first else { return nil }

        let composition = AVMutableComposition()
        let timeRange = CMTimeRange(start: .zero, duration: asset.duration)
        guard timeRange.duration.seconds > 0.05 else { return nil }

        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        do {
            try compVideo.insertTimeRange(timeRange, of: videoTrack, at: .zero)
        } catch {
            return nil
        }

        if let audioTrack = asset.tracks(withMediaType: .audio).first,
           let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try? compAudio.insertTimeRange(timeRange, of: audioTrack, at: .zero)
        }

        let naturalSize = videoTrack.naturalSize
        let preferred = videoTrack.preferredTransform
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferred)
        let renderSize = CGSize(width: abs(transformedRect.width), height: abs(transformedRect.height))
        guard renderSize.width > 100, renderSize.height > 100 else { return nil }

        // Normalize transform so the video always starts cleanly at (0, 0) upright.
        let fixTransform = preferred.concatenating(
            CGAffineTransform(translationX: -transformedRect.minX, y: -transformedRect.minY)
        )

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
        layerInstruction.setTransform(fixTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = timeRange
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = [instruction]
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)

        // Render our crisp Timemark overlay once onto a transparent bitmap matching renderSize.
        guard let overlayCG = renderTransparentTimemarkOverlay(size: renderSize, stamp: stamp)?.cgImage else {
            return nil
        }

        let parentLayer = CALayer()
        parentLayer.frame = CGRect(origin: .zero, size: renderSize)

        let videoLayer = CALayer()
        videoLayer.frame = CGRect(origin: .zero, size: renderSize)

        let overlayLayer = CALayer()
        overlayLayer.frame = CGRect(origin: .zero, size: renderSize)
        overlayLayer.contents = overlayCG
        overlayLayer.contentsGravity = .resize

        parentLayer.addSublayer(videoLayer)
        parentLayer.addSublayer(overlayLayer)

        videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
            postProcessingAsVideoLayer: videoLayer,
            in: parentLayer
        )

        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("may_vid_\(UUID().uuidString).mp4")
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHEVC1920x1080)
            ?? AVAssetExportSession(asset: composition, presetName: AVAssetExportPreset1920x1080)
            ?? AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            return nil
        }
        exporter.outputURL = outURL
        exporter.outputFileType = .mp4
        exporter.videoComposition = videoComposition
        exporter.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously {
                cont.resume()
            }
        }

        if exporter.status == .completed && FileManager.default.fileExists(atPath: outURL.path) {
            return outURL
        }
        try? FileManager.default.removeItem(at: outURL)
        return nil
    }

    /// Renders only the transparent bottom-left Timemark stamp (used by CoreAnimation video export).
    private static func renderTransparentTimemarkOverlay(size: CGSize, stamp: TimemarkStamp) -> UIImage? {
        guard size.width > 100, size.height > 100, stamp.hasVisibleContent else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            drawTimemarkContent(in: ctx.cgContext, pixelSize: size, stamp: stamp)
        }
    }

    /// Writes raw JPEG data from AVCapturePhotoOutput, burning in Timemark off-thread only when enabled.
    static func writeCameraJPEGData(_ rawData: Data, timemark: TimemarkStamp?) throws -> PickedMediaFile {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let name = "IMG_\(formatter.string(from: Date())).jpg"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")

        if let timemark, timemark.hasVisibleContent {
            let stampedData: Data? = autoreleasepool {
                guard let image = UIImage(data: rawData) else { return nil }
                let stamped = renderTimemark(onto: image, stamp: timemark)
                return stamped.jpegData(compressionQuality: 0.90)
            }
            guard let finalData = stampedData else {
                throw MayError(.file, "Không thể lưu ảnh vừa chụp.")
            }
            try finalData.write(to: tempURL, options: .atomic)
        } else {
            try rawData.write(to: tempURL, options: .atomic)
        }

        return PickedMediaFile(tempURL: tempURL, suggestedName: name, mimeType: "image/jpeg")
    }

    /// Writes a captured UIImage to a temporary JPEG file, optionally burning in a crisp Timemark stamp.
    static func writeCameraImage(_ image: UIImage, timemark: TimemarkStamp?) throws -> PickedMediaFile {
        let jpegData: Data? = autoreleasepool {
            let finalImage: UIImage
            if let timemark, timemark.hasVisibleContent {
                finalImage = renderTimemark(onto: image, stamp: timemark)
            } else {
                finalImage = image
            }
            return finalImage.jpegData(compressionQuality: 0.90)
        }

        guard let jpegData else {
            throw MayError(.file, "Không thể lưu ảnh vừa chụp.")
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let name = "IMG_\(formatter.string(from: Date())).jpg"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try jpegData.write(to: tempURL, options: .atomic)
        return PickedMediaFile(tempURL: tempURL, suggestedName: name, mimeType: "image/jpeg")
    }

    /// Renders a crisp, clean Timemark-style overlay (time + date + construction floor badge + location) into bottom-left.
    static func renderTimemark(onto image: UIImage, stamp: TimemarkStamp) -> UIImage {
        let pixelSize = CGSize(
            width: image.size.width * image.scale,
            height: image.size.height * image.scale
        )
        guard pixelSize.width > 100, pixelSize.height > 100, stamp.hasVisibleContent else { return image }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: pixelSize, format: format)
        return renderer.image { ctx in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
            drawTimemarkContent(in: ctx.cgContext, pixelSize: pixelSize, stamp: stamp)
        }
    }

    private static func drawTimemarkContent(in cg: CGContext, pixelSize: CGSize, stamp: TimemarkStamp) {
        let shortEdge = min(pixelSize.width, pixelSize.height)
        let margin = shortEdge * 0.045
        let maxTextWidth = pixelSize.width - margin * 2
        let accentYellow = UIColor(red: 1.0, green: 204 / 255, blue: 0, alpha: 1.0)

        // Subtle bottom gradient scrim for clean readability on bright backgrounds.
        let badgeText = stamp.locationBadgeText
        let hasBadge = (badgeText != nil)
        let scrimHeight = shortEdge * (hasBadge ? 0.34 : 0.28)
        let scrimRect = CGRect(x: 0, y: pixelSize.height - scrimHeight, width: pixelSize.width, height: scrimHeight)
        if let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [UIColor.black.withAlphaComponent(0.0).cgColor, UIColor.black.withAlphaComponent(0.60).cgColor] as CFArray,
            locations: [0.0, 1.0]
        ) {
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: 0, y: scrimRect.minY),
                end: CGPoint(x: 0, y: scrimRect.maxY),
                options: []
            )
        }

        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.75)
        shadow.shadowOffset = CGSize(width: 0, height: max(1, shortEdge * 0.002))
        shadow.shadowBlurRadius = max(2, shortEdge * 0.006)

        let locFont = UIFont.systemFont(ofSize: shortEdge * 0.025, weight: .medium)
        let locParagraph = NSMutableParagraphStyle()
        locParagraph.lineBreakMode = .byWordWrapping
        locParagraph.lineSpacing = shortEdge * 0.005
        let locAttrs: [NSAttributedString.Key: Any] = [
            .font: locFont,
            .foregroundColor: UIColor.white.withAlphaComponent(0.95),
            .shadow: shadow,
            .paragraphStyle: locParagraph
        ]

        let locationLine: String? = {
            if let addr = stamp.address, !addr.isEmpty { return addr }
            if let coord = stamp.coordinateText, !coord.isEmpty { return coord }
            return nil
        }()

        var bottomY = pixelSize.height - margin

        // 1. Draw location line at the very bottom (if enabled & available).
        if let locationLine {
            let pinSize = shortEdge * 0.027
            let pinGap = shortEdge * 0.010
            let textMaxW = max(100, maxTextWidth - pinSize - pinGap)
            let locRect = (locationLine as NSString).boundingRect(
                with: CGSize(width: textMaxW, height: locFont.lineHeight * 2.4),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: locAttrs,
                context: nil
            )
            let locHeight = ceil(locRect.height)
            let locY = bottomY - locHeight

            if let pin = UIImage(systemName: "mappin.and.ellipse")?
                .withTintColor(accentYellow, renderingMode: .alwaysOriginal) {
                let pinY = locY + max(0, (locFont.lineHeight - pinSize) / 2)
                pin.draw(in: CGRect(x: margin, y: pinY, width: pinSize, height: pinSize))
            }

            (locationLine as NSString).draw(
                in: CGRect(x: margin + pinSize + pinGap, y: locY, width: textMaxW, height: locHeight + 4),
                withAttributes: locAttrs
            )
            bottomY = locY - shortEdge * 0.014
        }

        // 2. Draw construction floor & optional unit badge (e.g. "Tầng 5", "Tầng 5 · Căn 05", "Căn 1205") cleanly above address.
        if let badgeText {
            let floorFont = UIFont.systemFont(ofSize: shortEdge * 0.027, weight: .bold)
            let floorAttrs: [NSAttributedString.Key: Any] = [
                .font: floorFont,
                .foregroundColor: UIColor.white,
                .shadow: shadow
            ]
            let iconSize = shortEdge * 0.025
            let iconGap = shortEdge * 0.010
            let padH = shortEdge * 0.016
            let padV = shortEdge * 0.008
            let maxFloorTextW = max(80, maxTextWidth - padH * 2 - iconSize - iconGap)
            let textSize = (badgeText as NSString).boundingRect(
                with: CGSize(width: maxFloorTextW, height: floorFont.lineHeight * 1.4),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: floorAttrs,
                context: nil
            ).size

            let badgeW = min(maxTextWidth, ceil(textSize.width) + iconSize + iconGap + padH * 2)
            let badgeH = ceil(max(textSize.height, iconSize)) + padV * 2
            let badgeY = bottomY - badgeH
            let badgeRect = CGRect(x: margin, y: badgeY, width: badgeW, height: badgeH)

            let bgPath = UIBezierPath(roundedRect: badgeRect, cornerRadius: badgeH * 0.28)
            UIColor.black.withAlphaComponent(0.45).setFill()
            bgPath.fill()
            accentYellow.withAlphaComponent(0.85).setStroke()
            bgPath.lineWidth = max(1.5, shortEdge * 0.0022)
            bgPath.stroke()

            let iconName = (stamp.floor?.isEmpty == false) ? "building.2.fill" : "house.fill"
            if let icon = UIImage(systemName: iconName)?
                .withTintColor(accentYellow, renderingMode: .alwaysOriginal) {
                let iconY = badgeY + (badgeH - iconSize) / 2
                icon.draw(in: CGRect(x: margin + padH, y: iconY, width: iconSize, height: iconSize))
            }

            let textX = margin + padH + iconSize + iconGap
            let textY = badgeY + (badgeH - ceil(textSize.height)) / 2
            (badgeText as NSString).draw(
                in: CGRect(x: textX, y: textY, width: badgeW - (textX - margin) - padH + 2, height: ceil(textSize.height) + 2),
                withAttributes: floorAttrs
            )

            bottomY = badgeY - shortEdge * 0.014
        }

        // 3. Draw Timemark time/date row: [Time] | [Date / Weekday]
        if stamp.showDateTime {
            let timeFormatter = DateFormatter()
            timeFormatter.locale = Locale(identifier: "vi_VN")
            timeFormatter.dateFormat = "HH:mm"
            let timeStr = timeFormatter.string(from: stamp.date)

            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "vi_VN")
            dateFormatter.dateFormat = "dd/MM/yyyy"
            let dateStr = dateFormatter.string(from: stamp.date)

            let weekdayFormatter = DateFormatter()
            weekdayFormatter.locale = Locale(identifier: "vi_VN")
            weekdayFormatter.dateFormat = "EEEE"
            let weekdayStr = weekdayFormatter.string(from: stamp.date).capitalized

            let timeFont = UIFont.monospacedDigitSystemFont(ofSize: shortEdge * 0.068, weight: .bold)
            let dateFont = UIFont.systemFont(ofSize: shortEdge * 0.026, weight: .semibold)
            let subFont = UIFont.systemFont(ofSize: shortEdge * 0.023, weight: .medium)

            let timeAttrs: [NSAttributedString.Key: Any] = [
                .font: timeFont,
                .foregroundColor: UIColor.white,
                .shadow: shadow
            ]
            let dateAttrs: [NSAttributedString.Key: Any] = [
                .font: dateFont,
                .foregroundColor: UIColor.white,
                .shadow: shadow
            ]
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: subFont,
                .foregroundColor: UIColor.white.withAlphaComponent(0.9),
                .shadow: shadow
            ]

            let timeSize = (timeStr as NSString).size(withAttributes: timeAttrs)
            let dateSize = (dateStr as NSString).size(withAttributes: dateAttrs)
            let weekdaySize = (weekdayStr as NSString).size(withAttributes: subAttrs)
            let rowHeight = max(timeSize.height, dateSize.height + weekdaySize.height)
            let rowY = bottomY - rowHeight

            (timeStr as NSString).draw(at: CGPoint(x: margin, y: rowY + (rowHeight - timeSize.height) / 2), withAttributes: timeAttrs)

            let barX = margin + timeSize.width + shortEdge * 0.018
            let barW = max(3, shortEdge * 0.0055)
            let barH = rowHeight * 0.78
            let barY = rowY + (rowHeight - barH) / 2
            let barPath = UIBezierPath(roundedRect: CGRect(x: barX, y: barY, width: barW, height: barH), cornerRadius: barW / 2)
            accentYellow.setFill()
            barPath.fill()

            let rightX = barX + barW + shortEdge * 0.018
            let stackH = dateSize.height + weekdaySize.height + shortEdge * 0.003
            let stackY = rowY + (rowHeight - stackH) / 2
            (dateStr as NSString).draw(at: CGPoint(x: rightX, y: stackY), withAttributes: dateAttrs)
            (weekdayStr as NSString).draw(at: CGPoint(x: rightX, y: stackY + dateSize.height + shortEdge * 0.003), withAttributes: subAttrs)
        }
    }
}
