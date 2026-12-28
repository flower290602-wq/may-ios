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

/// Canonical 4-corner quadrilateral in normalized TOP-LEFT-ORIGIN coordinates (`x: 0...1`, `y: 0...1`, `y=0` is TOP).
struct DocumentQuad: Equatable, Sendable {
    var topLeft: CGPoint
    var topRight: CGPoint
    var bottomRight: CGPoint
    var bottomLeft: CGPoint

    static let fullImage = DocumentQuad(
        topLeft: CGPoint(x: 0, y: 0),
        topRight: CGPoint(x: 1, y: 0),
        bottomRight: CGPoint(x: 1, y: 1),
        bottomLeft: CGPoint(x: 0, y: 1)
    )

    static let defaultInset = DocumentQuad(
        topLeft: CGPoint(x: 0.08, y: 0.08),
        topRight: CGPoint(x: 0.92, y: 0.08),
        bottomRight: CGPoint(x: 0.92, y: 0.92),
        bottomLeft: CGPoint(x: 0.08, y: 0.92)
    )

    var isFullImage: Bool {
        let eps: CGFloat = 0.008
        return topLeft.x <= eps && topLeft.y <= eps
            && topRight.x >= 1 - eps && topRight.y <= eps
            && bottomRight.x >= 1 - eps && bottomRight.y >= 1 - eps
            && bottomLeft.x <= eps && bottomLeft.y >= 1 - eps
    }

    var points: [CGPoint] {
        [topLeft, topRight, bottomRight, bottomLeft]
    }

    /// Deterministically orders any 4 corners in strict clockwise top-left-origin order
    /// (fixes Apple Vision's infamous rotated/swapped corner labeling bug!).
    static func ordered(from rawPoints: [CGPoint]) -> DocumentQuad {
        guard rawPoints.count == 4 else { return .defaultInset }

        let clamped = rawPoints.map {
            CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y)))
        }

        let cx = clamped.reduce(0) { $0 + $1.x } / 4
        let cy = clamped.reduce(0) { $0 + $1.y } / 4

        // Sort strictly clockwise in top-left-origin screen space (-pi -> +pi).
        let cyclic = clamped.sorted { a, b in
            atan2(a.y - cy, a.x - cx) < atan2(b.y - cy, b.x - cx)
        }

        // Top-left vertex minimizes (x + y) — closest to origin (0, 0).
        var tlIdx = 0
        var bestScore = CGFloat.greatestFiniteMagnitude
        for i in 0..<4 {
            let score = cyclic[i].x + cyclic[i].y
            if score < bestScore {
                bestScore = score
                tlIdx = i
            }
        }

        return DocumentQuad(
            topLeft: cyclic[tlIdx],
            topRight: cyclic[(tlIdx + 1) % 4],
            bottomRight: cyclic[(tlIdx + 2) % 4],
            bottomLeft: cyclic[(tlIdx + 3) % 4]
        )
    }

    /// Polygon area in normalized image coordinates (0...1).
    var normalizedArea: CGFloat {
        let pts = points
        var twice: CGFloat = 0
        for i in 0..<4 {
            let a = pts[i]
            let b = pts[(i + 1) % 4]
            twice += (a.x * b.y - b.x * a.y)
        }
        return abs(twice) * 0.5
    }

    /// True if all 4 vertices form a strictly convex polygon (no bow-tie / self-intersection).
    var isStrictlyConvex: Bool {
        let pts = points
        var sign: CGFloat = 0
        for i in 0..<4 {
            let a = pts[i]
            let b = pts[(i + 1) % 4]
            let c = pts[(i + 2) % 4]
            let cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            if abs(cross) < 1e-5 { return false }
            if sign == 0 {
                sign = cross > 0 ? 1 : -1
            } else if (cross > 0 ? 1 : -1) != sign {
                return false
            }
        }
        return true
    }

    /// Validates that interior angles are geometrically plausible for a photographed paper sheet.
    func hasPlausibleAngles(minDegrees: CGFloat = 38, maxDegrees: CGFloat = 142) -> Bool {
        let pts = points
        for i in 0..<4 {
            let prev = pts[(i + 3) % 4]
            let curr = pts[i]
            let next = pts[(i + 1) % 4]
            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            guard len1 > 0.03, len2 > 0.03 else { return false }
            let cosVal = max(-1, min(1, (v1.x * v2.x + v1.y * v2.y) / (len1 * len2)))
            let deg = acos(cosVal) * 180 / .pi
            if deg < minDegrees || deg > maxDegrees {
                return false
            }
        }
        return true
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

    // MARK: - Dual-Engine Apple Vision Document Detector

    /// Detects the best document quadrilateral in normalized TOP-LEFT-ORIGIN coordinates using:
    /// 1) Apple ML `VNDetectDocumentSegmentationRequest`
    /// 2) Geometric edge `VNDetectRectanglesRequest` on raw image
    /// 3) Contrast-boosted edge pass (catches white paper on light desks/tiles!)
    static func detectDocumentQuad(in source: UIImage) -> DocumentQuad? {
        autoreleasepool {
            let upright = normalizeUpright(source, maxEdge: 1600)
            guard let cgImage = upright.cgImage else { return nil }

            struct Candidate {
                let quad: DocumentQuad
                let score: CGFloat
            }

            var candidates: [Candidate] = []

            func evaluate(_ obs: VNRectangleObservation, sourceBonus: CGFloat) {
                // Convert Vision's bottom-left normalized coords -> top-left normalized coords BEFORE ordering!
                let rawTopLeftOrigin: [CGPoint] = [
                    CGPoint(x: obs.topLeft.x, y: 1.0 - obs.topLeft.y),
                    CGPoint(x: obs.topRight.x, y: 1.0 - obs.topRight.y),
                    CGPoint(x: obs.bottomRight.x, y: 1.0 - obs.bottomRight.y),
                    CGPoint(x: obs.bottomLeft.x, y: 1.0 - obs.bottomLeft.y)
                ]
                let quad = DocumentQuad.ordered(from: rawTopLeftOrigin)
                let area = quad.normalizedArea
                guard quad.isStrictlyConvex,
                      area >= 0.10,
                      area <= 0.975,
                      quad.hasPlausibleAngles(minDegrees: 38, maxDegrees: 142) else {
                    return
                }

                // Prefer clean interior paper sheets over accidental full-border hugs (>94% area).
                let borderPenalty: CGFloat = area > 0.94 ? 0.72 : 1.0
                let areaScore = min(1.0, area / 0.60)
                let conf = CGFloat(obs.confidence)
                let score = (conf * 0.58 + areaScore * 0.42 + sourceBonus) * borderPenalty
                candidates.append(Candidate(quad: quad, score: score))
            }

            // Pass 1 + Pass 2 on original upright image in a single Vision handler invocation.
            let segRequest = VNDetectDocumentSegmentationRequest()

            let rectRequest = VNDetectRectanglesRequest()
            rectRequest.minimumConfidence = 0.55
            rectRequest.minimumAspectRatio = 0.30
            rectRequest.maximumAspectRatio = 1.0
            rectRequest.quadratureTolerance = 35
            rectRequest.minimumSize = 0.22
            rectRequest.maximumObservations = 6

            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            do {
                try handler.perform([segRequest, rectRequest])
                if let segObs = segRequest.results?.first, segObs.confidence >= 0.42 {
                    evaluate(segObs, sourceBonus: 0.08)
                }
                for rectObs in (rectRequest.results ?? []) {
                    evaluate(rectObs, sourceBonus: 0.0)
                }
            } catch {
                // Continue to contrast-boosted pass below.
            }

            // Pass 3: If no strong candidate found yet (e.g., white paper on light gray desk),
            // boost local contrast & gently smooth surface noise before running rectangle detection.
            let bestSoFar = candidates.max(by: { $0.score < $1.score })?.score ?? 0
            if bestSoFar < 0.72, let boostedCG = makeEdgeBoostedImage(from: cgImage) {
                let boostedRect = VNDetectRectanglesRequest()
                boostedRect.minimumConfidence = 0.50
                boostedRect.minimumAspectRatio = 0.30
                boostedRect.maximumAspectRatio = 1.0
                boostedRect.quadratureTolerance = 35
                boostedRect.minimumSize = 0.22
                boostedRect.maximumObservations = 6

                let boostedHandler = VNImageRequestHandler(cgImage: boostedCG, orientation: .up, options: [:])
                if (try? boostedHandler.perform([boostedRect])) != nil {
                    for rectObs in (boostedRect.results ?? []) {
                        evaluate(rectObs, sourceBonus: -0.04)
                    }
                }
            }

            return candidates.max(by: { $0.score < $1.score })?.quad
        }
    }

    private static func makeEdgeBoostedImage(from cgImage: CGImage) -> CGImage? {
        var ci = CIImage(cgImage: cgImage)
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(ci, forKey: kCIInputImageKey)
            controls.setValue(0.0, forKey: kCIInputSaturationKey)
            controls.setValue(1.70, forKey: kCIInputContrastKey)
            controls.setValue(0.02, forKey: kCIInputBrightnessKey)
            if let out = controls.outputImage { ci = out }
        }
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(1.4, forKey: kCIInputRadiusKey)
            if let out = blur.outputImage {
                ci = out.cropped(to: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
            }
        }
        return ciContext.createCGImage(ci, from: CGRect(x: 0, y: 0, width: cgImage.width, height: cgImage.height))
    }

    /// Warps and straightens an upright image using a canonical TOP-LEFT-ORIGIN `DocumentQuad`.
    static func warpDocument(_ source: UIImage, quad: DocumentQuad) -> UIImage {
        autoreleasepool {
            let upright = normalizeUpright(source, maxEdge: 2200)
            guard !quad.isFullImage else { return upright }

            let ordered = DocumentQuad.ordered(from: quad.points)
            guard ordered.isStrictlyConvex, let cgImage = upright.cgImage else {
                return upright
            }

            let ciImage = CIImage(cgImage: cgImage)
            let w = ciImage.extent.width
            let h = ciImage.extent.height

            // Convert canonical TOP-LEFT-ORIGIN -> CoreImage BOTTOM-LEFT-ORIGIN.
            let tl = CGPoint(x: ordered.topLeft.x * w, y: (1.0 - ordered.topLeft.y) * h)
            let tr = CGPoint(x: ordered.topRight.x * w, y: (1.0 - ordered.topRight.y) * h)
            let br = CGPoint(x: ordered.bottomRight.x * w, y: (1.0 - ordered.bottomRight.y) * h)
            let bl = CGPoint(x: ordered.bottomLeft.x * w, y: (1.0 - ordered.bottomLeft.y) * h)

            guard let warp = CIFilter(name: "CIPerspectiveCorrection") else { return upright }
            warp.setValue(ciImage, forKey: kCIInputImageKey)
            warp.setValue(CIVector(cgPoint: tl), forKey: "inputTopLeft")
            warp.setValue(CIVector(cgPoint: tr), forKey: "inputTopRight")
            warp.setValue(CIVector(cgPoint: bl), forKey: "inputBottomLeft")
            warp.setValue(CIVector(cgPoint: br), forKey: "inputBottomRight")

            guard let output = warp.outputImage,
                  output.extent.width > 60,
                  output.extent.height > 60,
                  let outCG = ciContext.createCGImage(output, from: output.extent) else {
                return upright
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

        let defaultBounds = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("may_pdf_\(UUID().uuidString).pdf")

        let renderer = UIGraphicsPDFRenderer(bounds: defaultBounds, format: format)
        try renderer.writePDF(to: outURL) { context in
            for rawPage in pages {
                autoreleasepool {
                    let normalized = normalizeUpright(rawPage, maxEdge: 2000)
                    let imgW = max(1, normalized.size.width * normalized.scale)
                    let imgH = max(1, normalized.size.height * normalized.scale)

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
