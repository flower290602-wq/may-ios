import CryptoKit
import Foundation
import ImageIO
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
        "image/bmp", "image/x-adobe-dng"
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
        "bmp": "image/bmp"
    ]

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
        default: return "jpg"
        }
    }

    /// Streams file in 1 MB chunks to compute SHA-256 and byte size without loading large photos into RAM.
    static func hashAndSize(of fileURL: URL) throws -> (hash: String, size: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalSize: Int64 = 0
        let chunkSize = 1_048_576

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

    /// Decodes a UIImage off the main thread via preparingForDisplay() for zero-hitch scrolling and swiping.
    static func decodeForDisplay(data: Data) -> UIImage? {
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

            let shortEdge = min(pixelSize.width, pixelSize.height)
            let margin = shortEdge * 0.045
            let maxTextWidth = pixelSize.width - margin * 2
            let accentYellow = UIColor(red: 1.0, green: 204 / 255, blue: 0, alpha: 1.0)

            // Subtle bottom gradient scrim for clean readability on bright backgrounds.
            let hasFloor = (stamp.floor?.isEmpty == false)
            let scrimHeight = shortEdge * (hasFloor ? 0.34 : 0.28)
            let scrimRect = CGRect(x: 0, y: pixelSize.height - scrimHeight, width: pixelSize.width, height: scrimHeight)
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: [UIColor.black.withAlphaComponent(0.0).cgColor, UIColor.black.withAlphaComponent(0.60).cgColor] as CFArray,
                locations: [0.0, 1.0]
            ) {
                ctx.cgContext.drawLinearGradient(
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

            // 2. Draw construction floor badge (e.g. "Tầng 5", "Hầm B1") cleanly above address.
            if let floor = stamp.floor, !floor.isEmpty {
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
                let textSize = (floor as NSString).boundingRect(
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

                if let bldg = UIImage(systemName: "building.2.fill")?
                    .withTintColor(accentYellow, renderingMode: .alwaysOriginal) {
                    let iconY = badgeY + (badgeH - iconSize) / 2
                    bldg.draw(in: CGRect(x: margin + padH, y: iconY, width: iconSize, height: iconSize))
                }

                let textX = margin + padH + iconSize + iconGap
                let textY = badgeY + (badgeH - ceil(textSize.height)) / 2
                (floor as NSString).draw(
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
}
