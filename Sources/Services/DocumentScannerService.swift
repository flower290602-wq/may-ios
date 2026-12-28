import CoreImage
import Foundation
import PDFKit
import UIKit
import Vision

enum ScanFilterMode: String, CaseIterable, Identifiable, Sendable {
    case magicColor
    case noShadow
    case lighten
    case blackAndWhite
    case original

    var id: String { rawValue }

    var label: String {
        switch self {
        case .magicColor: return "Tăng cường"
        case .noShadow: return "Không bóng"
        case .lighten: return "Làm sáng"
        case .blackAndWhite: return "Đen trắng"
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
    // CRITICAL: Explicitly force standard gamma-encoded sRGB working & output color space!
    // Apple's default CIContext working space is Extended Linear sRGB (gamma 2.2), which makes
    // CIColorClamp(0.22) clamp at RGB 128 mid-grey and makes CIDivideBlendMode square color casts!
    private static let sRGBSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    private static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
        .workingColorSpace: sRGBSpace,
        .outputColorSpace: sRGBSpace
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

    /// Strict high-confidence ML-only paper detector used automatically when importing photos
    /// (only snaps when clearly a photographed paper sheet; never false-crops normal photos!).
    static func detectHighConfidencePaperQuad(in source: UIImage) -> DocumentQuad? {
        autoreleasepool {
            let upright = normalizeUpright(source, maxEdge: 1400)
            guard let cgImage = upright.cgImage else { return nil }
            let segRequest = VNDetectDocumentSegmentationRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            guard (try? handler.perform([segRequest])) != nil,
                  let obs = segRequest.results?.first,
                  obs.confidence >= 0.72 else {
                return nil
            }
            let raw: [CGPoint] = [
                CGPoint(x: obs.topLeft.x, y: 1.0 - obs.topLeft.y),
                CGPoint(x: obs.topRight.x, y: 1.0 - obs.topRight.y),
                CGPoint(x: obs.bottomRight.x, y: 1.0 - obs.bottomRight.y),
                CGPoint(x: obs.bottomLeft.x, y: 1.0 - obs.bottomLeft.y)
            ]
            let quad = DocumentQuad.ordered(from: raw)
            let area = quad.normalizedArea
            guard quad.isStrictlyConvex,
                  area >= 0.14,
                  area <= 0.93,
                  quad.hasPlausibleAngles(minDegrees: 48, maxDegrees: 132) else {
                return nil
            }
            return quad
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

            // Pass 1: Apple ML Document Segmentation FIRST (specifically trained to find outer paper edges,
            // never confused by inner printed tables or floor tiles!).
            let segRequest = VNDetectDocumentSegmentationRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            if (try? handler.perform([segRequest])) != nil,
               let segObs = segRequest.results?.first,
               segObs.confidence >= 0.45 {
                evaluate(segObs, sourceBonus: 0.25)
                if let bestSeg = candidates.first, bestSeg.quad.normalizedArea >= 0.12 {
                    return bestSeg.quad
                }
            }

            // Pass 2 (Fallback only if ML segmentation found no paper): Geometric rectangle detector on raw image.
            let rectRequest = VNDetectRectanglesRequest()
            rectRequest.minimumConfidence = 0.60
            rectRequest.minimumAspectRatio = 0.32
            rectRequest.maximumAspectRatio = 1.0
            rectRequest.quadratureTolerance = 32
            rectRequest.minimumSize = 0.28
            rectRequest.maximumObservations = 5

            if (try? handler.perform([rectRequest])) != nil {
                for rectObs in (rectRequest.results ?? []) {
                    evaluate(rectObs, sourceBonus: 0.0)
                }
            }

            // Pass 3: Contrast-boosted edge pass for white paper on light desks if still nothing strong.
            let bestSoFar = candidates.max(by: { $0.score < $1.score })?.score ?? 0
            if bestSoFar < 0.72, let boostedCG = makeEdgeBoostedImage(from: cgImage) {
                let boostedRect = VNDetectRectanglesRequest()
                boostedRect.minimumConfidence = 0.55
                boostedRect.minimumAspectRatio = 0.32
                boostedRect.maximumAspectRatio = 1.0
                boostedRect.quadratureTolerance = 32
                boostedRect.minimumSize = 0.28
                boostedRect.maximumObservations = 5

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

            guard var output = warp.outputImage,
                  output.extent.width > 60,
                  output.extent.height > 60 else {
                return upright
            }

            // Preserve true physical document aspect ratio using max opposing edge lengths
            // (prevents CIPerspectiveCorrection from vertically squishing tilted A4 sheets!).
            let topW = hypot(tr.x - tl.x, tr.y - tl.y)
            let botW = hypot(br.x - bl.x, br.y - bl.y)
            let leftH = hypot(bl.x - tl.x, bl.y - tl.y)
            let rightH = hypot(br.x - tr.x, br.y - tr.y)
            let targetW = max(topW, botW)
            let targetH = max(leftH, rightH)

            if targetW > 60, targetH > 60 {
                let targetAspect = targetW / targetH
                let currentAspect = output.extent.width / output.extent.height
                if abs(targetAspect - currentAspect) / max(0.01, targetAspect) > 0.03 {
                    let scaleX = targetW / output.extent.width
                    let scaleY = targetH / output.extent.height
                    output = output
                        .transformed(by: CGAffineTransform(translationX: -output.extent.origin.x, y: -output.extent.origin.y))
                        .transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
                }
            }

            guard let outCG = ciContext.createCGImage(output, from: output.extent) else {
                return upright
            }

            return UIImage(cgImage: outCG, scale: 1.0, orientation: .up)
        }
    }

    /// CamScanner-grade sRGB Morphological Closing (Max -> Min) + Wide-Chroma Protection + Illumination Division:
    /// Returns `(normalizedImage, wideChromaMask)` where `wideChromaMask` is 0 on all paper/text/ink/stamps
    /// and 1 ONLY on wide saturated objects (>22px across, like fingers or ID photos) so they stay natural!
    private static func erasePaperBackground(_ ci: CIImage, radiusRatio: CGFloat = 0.011) -> (normalized: CIImage, wideChromaMask: CIImage?) {
        let extent = ci.extent
        guard extent.width > 16, extent.height > 16 else { return (ci, nil) }

        let scale: CGFloat = 0.35
        let smallExtent = CGRect(
            x: 0,
            y: 0,
            width: max(8, floor(extent.width * scale)),
            height: max(8, floor(extent.height * scale))
        )

        let smallLongEdge = max(smallExtent.width, smallExtent.height)
        let morphRadius = max(3.5, min(10.0, smallLongEdge * radiusRatio))

        var bg = ci
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: smallExtent)

        // Step A: Morphological Closing (Max -> Min) erases text while preserving exact sharp shadow edges.
        if let morphMax = CIFilter(name: "CIMorphologyMaximum") {
            morphMax.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
            morphMax.setValue(morphRadius, forKey: kCIInputRadiusKey)
            if let out = morphMax.outputImage {
                bg = out.cropped(to: smallExtent)
            }
        }
        if let morphMin = CIFilter(name: "CIMorphologyMinimum") {
            morphMin.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
            morphMin.setValue(morphRadius, forKey: kCIInputRadiusKey)
            if let out = morphMin.outputImage {
                bg = out.cropped(to: smallExtent)
            }
        }
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(1.5, forKey: kCIInputRadiusKey)
            if let out = blur.outputImage {
                bg = out.cropped(to: smallExtent)
            }
        }

        // Step B: Build wide-chroma mask from closed `bg` (thin stamps/pens are already gone in `bg`,
        // so mask = 0 on text/ink/stamps and mask = 1 ONLY on wide fingers / ID photos!).
        var fullChromaMask: CIImage? = nil
        var bgSafe = bg
        if let desat = CIFilter(name: "CIColorControls"),
           let diff = CIFilter(name: "CIDifferenceBlendMode"),
           let mat = CIFilter(name: "CIColorMatrix"),
           let blendMask = CIFilter(name: "CIBlendWithMask") {
            desat.setValue(bg, forKey: kCIInputImageKey)
            desat.setValue(0.0, forKey: kCIInputSaturationKey)
            if let bgGray = desat.outputImage {
                diff.setValue(bg, forKey: kCIInputImageKey)
                diff.setValue(bgGray, forKey: kCIInputBackgroundImageKey)
                if let absDiff = diff.outputImage {
                    let slope: CGFloat = 5.55
                    let bias: CGFloat = -0.78
                    let sumVec = CIVector(x: slope, y: slope, z: slope, w: 0)
                    mat.setValue(absDiff, forKey: kCIInputImageKey)
                    mat.setValue(sumVec, forKey: "inputRVector")
                    mat.setValue(sumVec, forKey: "inputGVector")
                    mat.setValue(sumVec, forKey: "inputBVector")
                    mat.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                    mat.setValue(CIVector(x: bias, y: bias, z: bias, w: 0), forKey: "inputBiasVector")
                    if var satMask = mat.outputImage {
                        if let clampMask = CIFilter(name: "CIColorClamp") {
                            clampMask.setValue(satMask, forKey: kCIInputImageKey)
                            clampMask.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputMinComponents")
                            clampMask.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
                            if let cm = clampMask.outputImage { satMask = cm }
                        }
                        if let maskBlur = CIFilter(name: "CIGaussianBlur") {
                            maskBlur.setValue(satMask.clampedToExtent(), forKey: kCIInputImageKey)
                            maskBlur.setValue(2.0, forKey: kCIInputRadiusKey)
                            if let mb = maskBlur.outputImage { satMask = mb.cropped(to: smallExtent) }
                        }
                        let invScaleX = extent.width / max(1, smallExtent.width)
                        let invScaleY = extent.height / max(1, smallExtent.height)
                        fullChromaMask = satMask
                            .clampedToExtent()
                            .transformed(by: CGAffineTransform(scaleX: invScaleX, y: invScaleY))
                            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
                            .cropped(to: extent)

                        let neutralRef = CIImage(color: CIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0))
                            .cropped(to: smallExtent)
                        blendMask.setValue(bg, forKey: kCIInputBackgroundImageKey)
                        blendMask.setValue(neutralRef, forKey: kCIInputImageKey)
                        blendMask.setValue(satMask.cropped(to: smallExtent), forKey: kCIInputMaskImageKey)
                        if let protectedBg = blendMask.outputImage {
                            bgSafe = protectedBg.cropped(to: smallExtent)
                        }
                    }
                }
            }
        }

        // Step C: Upscale back to full page extent & clamp floor in true sRGB (0.18 = RGB 46).
        let invScaleX = extent.width / max(1, smallExtent.width)
        let invScaleY = extent.height / max(1, smallExtent.height)
        bgSafe = bgSafe
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: invScaleX, y: invScaleY))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .cropped(to: extent)

        if let clamp = CIFilter(name: "CIColorClamp") {
            clamp.setValue(bgSafe, forKey: kCIInputImageKey)
            clamp.setValue(CIVector(x: 0.18, y: 0.18, z: 0.18, w: 1.0), forKey: "inputMinComponents")
            clamp.setValue(CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1.0), forKey: "inputMaxComponents")
            if let out = clamp.outputImage {
                bgSafe = out.cropped(to: extent)
            }
        }

        // Step D: Flat-field division (Original / PaperBackground) clamped cleanly to [0...1] sRGB.
        guard let divide = CIFilter(name: "CIDivideBlendMode") else { return (ci, fullChromaMask) }
        divide.setValue(ci, forKey: kCIInputBackgroundImageKey)
        divide.setValue(bgSafe, forKey: kCIInputImageKey)
        var divided = (divide.outputImage ?? ci).cropped(to: extent)

        if let postClamp = CIFilter(name: "CIColorClamp") {
            postClamp.setValue(divided, forKey: kCIInputImageKey)
            postClamp.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputMinComponents")
            postClamp.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
            if let out = postClamp.outputImage {
                divided = out.cropped(to: extent)
            }
        }
        return (divided, fullChromaMask)
    }

    private static func preserveWideChroma(enhanced: CIImage, original: CIImage, mask: CIImage?) -> CIImage {
        guard let mask, let blend = CIFilter(name: "CIBlendWithMask") else { return enhanced }
        blend.setValue(enhanced, forKey: kCIInputBackgroundImageKey)
        blend.setValue(original, forKey: kCIInputImageKey)
        blend.setValue(mask, forKey: kCIInputMaskImageKey)
        return (blend.outputImage ?? enhanced).cropped(to: enhanced.extent)
    }

    private static func applyToneCurve(
        _ ci: CIImage,
        p0: CGPoint,
        p1: CGPoint,
        p2: CGPoint,
        p3: CGPoint,
        p4: CGPoint
    ) -> CIImage {
        guard let curve = CIFilter(name: "CIToneCurve") else { return ci }
        curve.setValue(ci, forKey: kCIInputImageKey)
        curve.setValue(CIVector(cgPoint: p0), forKey: "inputPoint0")
        curve.setValue(CIVector(cgPoint: p1), forKey: "inputPoint1")
        curve.setValue(CIVector(cgPoint: p2), forKey: "inputPoint2")
        curve.setValue(CIVector(cgPoint: p3), forKey: "inputPoint3")
        curve.setValue(CIVector(cgPoint: p4), forKey: "inputPoint4")
        return curve.outputImage ?? ci
    }

    /// Applies 90-degree rotation + GPU-accelerated CamScanner presets (Tăng cường / Không bóng / Làm sáng / Đen trắng).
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

            let originalCI = ci
            switch filter {
            case .original:
                break

            case .magicColor:
                // CamScanner "Tăng cường": sRGB Closing shadow removal + crisp unbroken text/dots + natural fingers/photos.
                let res = erasePaperBackground(ci, radiusRatio: 0.0110)
                ci = res.normalized
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.25, y: 0.12),
                    p2: CGPoint(x: 0.58, y: 0.55),
                    p3: CGPoint(x: 0.88, y: 0.995),
                    p4: CGPoint(x: 1.00, y: 1.00)
                )
                if let controls = CIFilter(name: "CIColorControls") {
                    controls.setValue(ci, forKey: kCIInputImageKey)
                    controls.setValue(1.03, forKey: kCIInputSaturationKey)
                    controls.setValue(1.03, forKey: kCIInputContrastKey)
                    if let out = controls.outputImage { ci = out }
                }
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.2, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.68, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }
                ci = preserveWideChroma(enhanced: ci, original: originalCI, mask: res.wideChromaMask)

            case .noShadow:
                // CamScanner "Không bóng": tighter 0.85% Closing nukes even harsh phone/hand shadows & paper folds!
                let res = erasePaperBackground(ci, radiusRatio: 0.0085)
                ci = res.normalized
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.28, y: 0.11),
                    p2: CGPoint(x: 0.56, y: 0.54),
                    p3: CGPoint(x: 0.84, y: 1.00),
                    p4: CGPoint(x: 1.00, y: 1.00)
                )
                if let controls = CIFilter(name: "CIColorControls") {
                    controls.setValue(ci, forKey: kCIInputImageKey)
                    controls.setValue(1.02, forKey: kCIInputSaturationKey)
                    controls.setValue(1.05, forKey: kCIInputContrastKey)
                    if let out = controls.outputImage { ci = out }
                }
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.3, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.72, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }
                ci = preserveWideChroma(enhanced: ci, original: originalCI, mask: res.wideChromaMask)

            case .lighten:
                // CamScanner "Làm sáng": 65% blend of background-erased image over original for soft natural brightness.
                let res = erasePaperBackground(ci, radiusRatio: 0.0110)
                if let blend = CIFilter(name: "CIDissolveTransition") {
                    blend.setValue(ci, forKey: kCIInputImageKey)
                    blend.setValue(res.normalized, forKey: kCIInputTargetImageKey)
                    blend.setValue(0.65, forKey: kCIInputTimeKey)
                    if let out = blend.outputImage {
                        ci = out.cropped(to: ci.extent)
                    }
                } else {
                    ci = res.normalized
                }
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.24, y: 0.18),
                    p2: CGPoint(x: 0.54, y: 0.58),
                    p3: CGPoint(x: 0.88, y: 0.99),
                    p4: CGPoint(x: 1.00, y: 1.00)
                )
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.2, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.45, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }
                ci = preserveWideChroma(enhanced: ci, original: originalCI, mask: res.wideChromaMask)

            case .blackAndWhite:
                // CamScanner "Đen trắng": tight shadow erasure -> clean monochrome -> razor-sharp print B&W.
                let res = erasePaperBackground(ci, radiusRatio: 0.0080)
                ci = res.normalized
                if let desat = CIFilter(name: "CIColorControls") {
                    desat.setValue(ci, forKey: kCIInputImageKey)
                    desat.setValue(0.0, forKey: kCIInputSaturationKey)
                    if let out = desat.outputImage { ci = out }
                }
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.36, y: 0.05),
                    p2: CGPoint(x: 0.60, y: 0.38),
                    p3: CGPoint(x: 0.79, y: 1.00),
                    p4: CGPoint(x: 1.00, y: 1.00)
                )
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.3, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.75, forKey: kCIInputIntensityKey)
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
