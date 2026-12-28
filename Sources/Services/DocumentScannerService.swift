import CoreImage
import Foundation
import PDFKit
import UIKit
import Vision

enum ScanFilterMode: String, CaseIterable, Identifiable, Sendable {
    case magicColor
    case blackAndWhite
    case grayscale
    case original

    var id: String { rawValue }

    var label: String {
        switch self {
        case .magicColor: return "Quét rõ"
        case .blackAndWhite: return "Đen trắng"
        case .grayscale: return "Xám"
        case .original: return "Gốc"
        }
    }
}

enum PDFPageLayout: String, CaseIterable, Identifiable, Sendable {
    case a4
    case fitImage

    var id: String { rawValue }

    var label: String {
        switch self {
        case .a4: return "A4"
        case .fitImage: return "Vừa ảnh"
        }
    }
}

enum DocumentScannerService {
    private static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])

    /// Draws an image cleanly upright (.up) and caps long edge to avoid memory spikes on 12MP–48MP photos.
    static func normalizeUpright(_ image: UIImage, maxEdge: CGFloat = 2200) -> UIImage {
        let pxW = image.size.width * image.scale
        let pxH = image.size.height * image.scale
        guard pxW > 1, pxH > 1 else { return image }

        let longEdge = max(pxW, pxH)
        let ratio = longEdge > maxEdge ? (maxEdge / longEdge) : 1.0
        let targetSize = CGSize(width: max(1, floor(pxW * ratio)), height: max(1, floor(pxH * ratio)))

        if image.imageOrientation == .up && ratio >= 0.999 && image.scale == 1.0 {
            return image
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    /// Runs Apple's on-device Vision ML document segmentation (`VNDetectDocumentSegmentationRequest`)
    /// + `CIPerspectiveCorrection` to auto-detect document corners and flatten perspective like CamScanner.
    /// Returns `nil` if no clear paper/document contour was detected.
    static func autoDetectAndWarpDocument(in source: UIImage) -> UIImage? {
        autoreleasepool {
            let upright = normalizeUpright(source, maxEdge: 2200)
            guard let cgImage = upright.cgImage else { return nil }

            let request = VNDetectDocumentSegmentationRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            do {
                try handler.perform([request])
            } catch {
                return nil
            }

            guard let obs = request.results?.first, obs.confidence >= 0.45 else {
                return nil
            }

            // Sanity check: ignore tiny accidental boxes (< 8% of image area).
            let pts = [obs.topLeft, obs.topRight, obs.bottomRight, obs.bottomLeft]
            var twiceArea: CGFloat = 0
            for i in 0..<4 {
                let a = pts[i]
                let b = pts[(i + 1) % 4]
                twiceArea += (a.x * b.y - b.x * a.y)
            }
            let normalizedArea = abs(twiceArea) * 0.5
            guard normalizedArea >= 0.08 else { return nil }

            let ciImage = CIImage(cgImage: cgImage)
            let w = ciImage.extent.width
            let h = ciImage.extent.height

            let tl = CGPoint(x: obs.topLeft.x * w, y: obs.topLeft.y * h)
            let tr = CGPoint(x: obs.topRight.x * w, y: obs.topRight.y * h)
            let bl = CGPoint(x: obs.bottomLeft.x * w, y: obs.bottomLeft.y * h)
            let br = CGPoint(x: obs.bottomRight.x * w, y: obs.bottomRight.y * h)

            guard let warp = CIFilter(name: "CIPerspectiveCorrection") else { return nil }
            warp.setValue(ciImage, forKey: kCIInputImageKey)
            warp.setValue(CIVector(cgPoint: tl), forKey: "inputTopLeft")
            warp.setValue(CIVector(cgPoint: tr), forKey: "inputTopRight")
            warp.setValue(CIVector(cgPoint: bl), forKey: "inputBottomLeft")
            warp.setValue(CIVector(cgPoint: br), forKey: "inputBottomRight")

            guard let output = warp.outputImage,
                  output.extent.width > 80,
                  output.extent.height > 80,
                  let outCG = ciContext.createCGImage(output, from: output.extent) else {
                return nil
            }
            return UIImage(cgImage: outCG, scale: 1.0, orientation: .up)
        }
    }

    /// Applies 90-degree rotation + GPU-accelerated CamScanner document enhancement filter.
    static func processPage(
        _ source: UIImage,
        filter: ScanFilterMode,
        quarterTurns: Int = 0
    ) -> UIImage {
        autoreleasepool {
            let upright = normalizeUpright(source, maxEdge: 2200)
            let turns = ((quarterTurns % 4) + 4) % 4

            guard filter != .original || turns != 0 else { return upright }
            guard let cgImage = upright.cgImage else { return upright }

            var ci = CIImage(cgImage: cgImage)

            // Apply clockwise 90° quarter-turns cleanly in CIImage space.
            if turns == 1 {
                ci = ci.oriented(.right)
            } else if turns == 2 {
                ci = ci.oriented(.down)
            } else if turns == 3 {
                ci = ci.oriented(.left)
            }

            switch filter {
            case .original:
                break

            case .magicColor:
                // Brightens white paper background while keeping text razor-sharp and colored stamps vivid.
                if let exposure = CIFilter(name: "CIExposureAdjust") {
                    exposure.setValue(ci, forKey: kCIInputImageKey)
                    exposure.setValue(0.28, forKey: kCIInputEVKey)
                    if let out = exposure.outputImage { ci = out }
                }
                if let hs = CIFilter(name: "CIHighlightShadowAdjust") {
                    hs.setValue(ci, forKey: kCIInputImageKey)
                    hs.setValue(1.0, forKey: "inputHighlightAmount")
                    hs.setValue(0.25, forKey: "inputShadowAmount")
                    if let out = hs.outputImage { ci = out }
                }
                if let controls = CIFilter(name: "CIColorControls") {
                    controls.setValue(ci, forKey: kCIInputImageKey)
                    controls.setValue(1.34, forKey: kCIInputContrastKey)
                    controls.setValue(0.06, forKey: kCIInputBrightnessKey)
                    controls.setValue(1.16, forKey: kCIInputSaturationKey)
                    if let out = controls.outputImage { ci = out }
                }
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.8, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.55, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }

            case .blackAndWhite:
                // Crisp high-contrast black-and-white photocopy style for printing & contracts.
                if let exposure = CIFilter(name: "CIExposureAdjust") {
                    exposure.setValue(ci, forKey: kCIInputImageKey)
                    exposure.setValue(0.35, forKey: kCIInputEVKey)
                    if let out = exposure.outputImage { ci = out }
                }
                if let controls = CIFilter(name: "CIColorControls") {
                    controls.setValue(ci, forKey: kCIInputImageKey)
                    controls.setValue(0.0, forKey: kCIInputSaturationKey)
                    controls.setValue(1.75, forKey: kCIInputContrastKey)
                    controls.setValue(0.14, forKey: kCIInputBrightnessKey)
                    if let out = controls.outputImage { ci = out }
                }
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.6, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.65, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }

            case .grayscale:
                if let controls = CIFilter(name: "CIColorControls") {
                    controls.setValue(ci, forKey: kCIInputImageKey)
                    controls.setValue(0.0, forKey: kCIInputSaturationKey)
                    controls.setValue(1.26, forKey: kCIInputContrastKey)
                    controls.setValue(0.05, forKey: kCIInputBrightnessKey)
                    if let out = controls.outputImage { ci = out }
                }
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.5, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.40, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }
            }

            let extent = ci.extent
            guard extent.width > 1, extent.height > 1,
                  let outCG = ciContext.createCGImage(ci, from: extent) else {
                return upright
            }
            return UIImage(cgImage: outCG, scale: 1.0, orientation: .up)
        }
    }

    /// Streams rendered document pages into a crisp, print-ready, size-optimized PDF file on disk.
    static func renderPDF(
        pages: [UIImage],
        layout: PDFPageLayout,
        title: String
    ) throws -> URL {
        guard !pages.isEmpty else {
            throw MayError(.file, "Chưa có trang nào để tạo PDF.")
        }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextCreator as String: "Mây",
            kCGPDFContextTitle as String: cleanTitle.isEmpty ? "Tài liệu PDF" : cleanTitle
        ]

        let defaultBounds = CGRect(x: 0, y: 0, width: 595.2, height: 841.8) // Standard A4 in points (72 dpi)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("may_pdf_\(UUID().uuidString).pdf")

        let renderer = UIGraphicsPDFRenderer(bounds: defaultBounds, format: format)
        try renderer.writePDF(to: outURL) { context in
            for rawPage in pages {
                autoreleasepool {
                    let normalized = normalizeUpright(rawPage, maxEdge: 2000)
                    let imgW = max(1, normalized.size.width * normalized.scale)
                    let imgH = max(1, normalized.size.height * normalized.scale)

                    // Compress page cleanly to JPEG so PDF stays crisp (~220 DPI) yet compact (~300 KB/page).
                    let drawableImage: UIImage
                    if let jpeg = normalized.jpegData(compressionQuality: 0.84),
                       let recompressed = UIImage(data: jpeg) {
                        drawableImage = recompressed
                    } else {
                        drawableImage = normalized
                    }

                    switch layout {
                    case .a4:
                        let isLandscape = imgW > imgH * 1.08
                        let pageBounds = isLandscape
                            ? CGRect(x: 0, y: 0, width: 841.8, height: 595.2)
                            : CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
                        context.beginPage(withBounds: pageBounds, pageInfo: [:])

                        UIColor.white.setFill()
                        context.fill(pageBounds)

                        let margin: CGFloat = 18
                        let usable = pageBounds.insetBy(dx: margin, dy: margin)
                        let scale = min(usable.width / imgW, usable.height / imgH)
                        let drawW = imgW * scale
                        let drawH = imgH * scale
                        let drawRect = CGRect(
                            x: usable.midX - drawW / 2,
                            y: usable.midY - drawH / 2,
                            width: drawW,
                            height: drawH
                        )
                        drawableImage.draw(in: drawRect)

                    case .fitImage:
                        let targetW: CGFloat = 595.2
                        let targetH = max(120, targetW * (imgH / imgW))
                        let pageBounds = CGRect(x: 0, y: 0, width: targetW, height: targetH)
                        context.beginPage(withBounds: pageBounds, pageInfo: [:])
                        drawableImage.draw(in: pageBounds)
                    }
                }
            }
        }

        guard FileManager.default.fileExists(atPath: outURL.path) else {
            throw MayError(.file, "Không xuất được tệp PDF.")
        }
        return outURL
    }

    static func defaultPDFFileName() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd_HHmm"
        return "Scan_\(f.string(from: Date()))"
    }
}
