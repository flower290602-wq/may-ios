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

    /// Generates a lightweight JPEG thumbnail directly from a file URL using ImageIO (low RAM, EXIF-aware).
    static func makeThumbnailData(from fileURL: URL, maxPixelSize: Int = 360) -> Data? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.78)
    }

    static func makeThumbnailData(from data: Data, maxPixelSize: Int = 360) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.78)
    }

    /// Generates a crisp Retina display-size JPEG (up to 1600px long edge) for instant full-screen viewing.
    static func makeDisplayData(from fileURL: URL, maxPixelSize: Int = 1600) -> Data? {
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.88)
    }

    static func makeDisplayData(from data: Data, maxPixelSize: Int = 1600) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return makeResizedJPEG(from: source, maxPixelSize: maxPixelSize, quality: 0.88)
    }

    /// Decodes a UIImage off the main thread via preparingForDisplay() for zero-hitch 120fps swiping.
    static func decodeForDisplay(data: Data) -> UIImage? {
        guard let image = UIImage(data: data) else { return nil }
        return image.preparingForDisplay() ?? image
    }

    static func decodeForDisplay(fileURL: URL, maxPixelSize: Int = 2048) -> UIImage? {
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

    static func writeCameraImage(_ image: UIImage) throws -> PickedMediaFile {
        guard let jpegData = image.jpegData(compressionQuality: 0.92) else {
            throw MayError(.file, "Không thể lưu ảnh vừa chụp.")
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let name = "IMG_\(formatter.string(from: Date())).jpg"
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try jpegData.write(to: tempURL, options: .atomic)
        return PickedMediaFile(tempURL: tempURL, suggestedName: name, mimeType: "image/jpeg")
    }
}
