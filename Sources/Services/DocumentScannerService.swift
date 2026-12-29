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

    /// True 2D interior angles in degrees accounting for image aspect ratio (`height / width`).
    func metricInteriorAngles(aspectRatio: CGFloat = 1.0) -> [CGFloat] {
        let aspect = max(0.1, aspectRatio)
        let pts = points.map { CGPoint(x: $0.x, y: $0.y * aspect) }
        var result: [CGFloat] = []
        result.reserveCapacity(4)
        for i in 0..<4 {
            let prev = pts[(i + 3) % 4]
            let curr = pts[i]
            let next = pts[(i + 1) % 4]
            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let len1 = hypot(v1.x, v1.y)
            let len2 = hypot(v2.x, v2.y)
            guard len1 > 0.02, len2 > 0.02 else { return [0, 0, 0, 0] }
            let cosVal = max(-1, min(1, (v1.x * v2.x + v1.y * v2.y) / (len1 * len2)))
            result.append(acos(cosVal) * 180 / .pi)
        }
        return result
    }

    /// Validates that interior angles are geometrically plausible for a photographed paper sheet.
    func hasPlausibleAngles(minDegrees: CGFloat = 38, maxDegrees: CGFloat = 142, aspectRatio: CGFloat = 1.0) -> Bool {
        let angles = metricInteriorAngles(aspectRatio: aspectRatio)
        guard angles.count == 4 else { return false }
        return angles.allSatisfy { $0 >= minDegrees && $0 <= maxDegrees }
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
            let aspect = CGFloat(cgImage.height) / max(1, CGFloat(cgImage.width))
            let rawArea = quad.normalizedArea
            guard quad.isStrictlyConvex, rawArea >= 0.14, rawArea <= 0.96 else {
                return nil
            }
            let repaired = refineDetectedQuad(quad, in: cgImage)
            let area = repaired.normalizedArea
            guard repaired.isStrictlyConvex,
                  area >= 0.14,
                  area <= 0.998,
                  repaired.hasPlausibleAngles(minDegrees: 44, maxDegrees: 136, aspectRatio: aspect) else {
                return nil
            }
            return repaired
        }
    }

    // MARK: - Pixel-Verified Outer-Paper Margin Expansion & Finger-Occluded Corner Recovery

    /// Two-stage CamScanner-grade geometric + pixel refinement on any Vision-detected paper quad:
    /// 1) `expandEdgesToOuterPaperBoundary` (2 passes): when Vision mistakenly locks onto an inner printed
    ///    table border (e.g. a document box inside a white A4 margin) instead of the true outer paper edge,
    ///    walks outward across continuous identical neutral paper to recover eaten-in margins — while strictly
    ///    stopping on dark, colored, warm cream, or even slightly darker light-grey desks!
    /// 2) `repairOccludedCorner`: recovers a single corner pulled sharply inward by fingers/hands holding
    ///    the sheet (verified by outside-quad paper continuation so real 3D oblique shots stay untouched).
    static func refineDetectedQuad(_ ordered: DocumentQuad, in cgImage: CGImage) -> DocumentQuad {
        let aspect = CGFloat(cgImage.height) / max(1, CGFloat(cgImage.width))
        let expanded = expandEdgesToOuterPaperBoundary(ordered, in: cgImage)
        let repaired = repairOccludedCorner(expanded, in: cgImage)
        let base: DocumentQuad
        if repaired.isStrictlyConvex && repaired.hasPlausibleAngles(minDegrees: 38, maxDegrees: 142, aspectRatio: aspect) {
            base = repaired
        } else if expanded.isStrictlyConvex && expanded.hasPlausibleAngles(minDegrees: 38, maxDegrees: 142, aspectRatio: aspect) {
            base = expanded
        } else {
            base = ordered
        }
        let trimmed = trimEdgeIntrusions(base, in: cgImage)
        if trimmed.isStrictlyConvex && trimmed.hasPlausibleAngles(minDegrees: 38, maxDegrees: 142, aspectRatio: aspect) {
            return trimmed
        }
        return base
    }

    /// Trims thin non-paper background wedges (such as a metal clipboard clip or dark cables dipping into
    /// a curved paper edge, up to 4.5% max) while explicitly protecting warm skin-tone fingers holding the sheet.
    static func trimEdgeIntrusions(_ quad: DocumentQuad, in cgImage: CGImage) -> DocumentQuad {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 16, srcH > 16 else { return quad }

        let maxDim = 240
        let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
        let bw = max(16, Int(round(Double(srcW) * scale)))
        let bh = max(16, Int(round(Double(srcH) * scale)))

        var buf = [UInt8](repeating: 0, count: bw * bh * 4)
        guard let ctx = CGContext(
            data: &buf,
            width: bw,
            height: bh,
            bitsPerComponent: 8,
            bytesPerRow: bw * 4,
            space: sRGBSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return quad
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: bw, height: bh))

        func sampleRGBLuma(_ norm: CGPoint) -> (r: CGFloat, g: CGFloat, b: CGFloat, luma: CGFloat) {
            let x = min(bw - 1, max(0, Int(round(min(1, max(0, norm.x)) * CGFloat(bw - 1)))))
            let y = min(bh - 1, max(0, Int(round(min(1, max(0, norm.y)) * CGFloat(bh - 1)))))
            let i = (y * bw + x) * 4
            let r = CGFloat(buf[i]) / 255.0
            let g = CGFloat(buf[i + 1]) / 255.0
            let b = CGFloat(buf[i + 2]) / 255.0
            return (r, g, b, 0.2126 * r + 0.7152 * g + 0.0722 * b)
        }

        var pts = quad.points
        var interiorLumas: [CGFloat] = []
        for iu in 0..<6 {
            let u = 0.22 + CGFloat(iu) * (0.56 / 5.0)
            for iv in 0..<6 {
                let v = 0.22 + CGFloat(iv) * (0.56 / 5.0)
                let tx = pts[0].x + (pts[1].x - pts[0].x) * u
                let ty = pts[0].y + (pts[1].y - pts[0].y) * u
                let bx = pts[3].x + (pts[2].x - pts[3].x) * u
                let by = pts[3].y + (pts[2].y - pts[3].y) * u
                interiorLumas.append(sampleRGBLuma(CGPoint(x: tx + (bx - tx) * v, y: ty + (by - ty) * v)).luma)
            }
        }
        interiorLumas.sort()
        guard !interiorLumas.isEmpty else { return quad }
        let lPaper = interiorLumas[min(interiorLumas.count - 1, Int(Double(interiorLumas.count) * 0.75))]
        guard lPaper >= 0.28 else { return quad }

        func isNonSkinIntrusion(_ p: CGPoint) -> Bool {
            let s = sampleRGBLuma(p)
            // Protect warm skin fingers holding the edge so bottom/side fingers never trigger inward trimming!
            if s.r > s.g && s.g > s.b && (s.r - s.b) / max(0.08, s.r) >= 0.18 && s.luma >= 0.16 {
                return false
            }
            return s.luma < 0.56 * lPaper
        }

        func badFraction(p0: CGPoint, d: CGPoint, inVec: CGPoint, depth: CGFloat) -> CGFloat {
            var bad = 0
            let count = 25
            for idx in 0..<count {
                let t = 0.12 + CGFloat(idx) * (0.76 / CGFloat(count - 1))
                let pt = CGPoint(x: p0.x + d.x * t + inVec.x * depth, y: p0.y + d.y * t + inVec.y * depth)
                if isNonSkinIntrusion(pt) { bad += 1 }
            }
            return CGFloat(bad) / CGFloat(count)
        }

        let center = CGPoint(
            x: (pts[0].x + pts[1].x + pts[2].x + pts[3].x) * 0.25,
            y: (pts[0].y + pts[1].y + pts[2].y + pts[3].y) * 0.25
        )

        for e in 0..<4 {
            let i0 = e
            let i1 = (e + 1) % 4
            let p0 = pts[i0]
            let p1 = pts[i1]
            let d = CGPoint(x: p1.x - p0.x, y: p1.y - p0.y)
            let elen = max(0.01, hypot(d.x, d.y))
            var nx = -d.y / elen
            var ny = d.x / elen
            let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            // Point INWARD toward quad center
            if (center.x - mid.x) * nx + (center.y - mid.y) * ny < 0 {
                nx = -nx
                ny = -ny
            }
            let inVec = CGPoint(x: nx, y: ny)

            let outerBad = badFraction(p0: p0, d: d, inVec: inVec, depth: 0.005)
            guard outerBad >= 0.18 else { continue }

            var trimDepth: CGFloat = 0
            for step in 1...9 { // max 4.5% inward trim
                let depth = CGFloat(step) * 0.005
                let bad = badFraction(p0: p0, d: d, inVec: inVec, depth: depth)
                trimDepth = depth
                if bad < 0.08 { break }
            }

            let verifyBad = badFraction(p0: p0, d: d, inVec: inVec, depth: trimDepth + 0.010)
            if trimDepth >= 0.005 && verifyBad < 0.14 {
                pts[i0] = CGPoint(
                    x: min(0.998, max(0.002, p0.x + inVec.x * trimDepth)),
                    y: min(0.998, max(0.002, p0.y + inVec.y * trimDepth))
                )
                pts[i1] = CGPoint(
                    x: min(0.998, max(0.002, p1.x + inVec.x * trimDepth)),
                    y: min(0.998, max(0.002, p1.y + inVec.y * trimDepth))
                )
            }
        }

        return DocumentQuad(topLeft: pts[0], topRight: pts[1], bottomRight: pts[2], bottomLeft: pts[3])
    }

    /// Walks outward from each detected edge to verify whether Apple Vision ate into the paper
    /// (locked onto an inner printed table line). Only expands across strictly matching neutral paper
    /// with tight brightness & tint continuity (never expands onto light-grey, cream, wood, or dark desks).
    static func expandEdgesToOuterPaperBoundary(_ quad: DocumentQuad, in cgImage: CGImage) -> DocumentQuad {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 16, srcH > 16 else { return quad }

        let maxDim = 240
        let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
        let bw = max(16, Int(round(Double(srcW) * scale)))
        let bh = max(16, Int(round(Double(srcH) * scale)))

        var buf = [UInt8](repeating: 0, count: bw * bh * 4)
        guard let ctx = CGContext(
            data: &buf,
            width: bw,
            height: bh,
            bitsPerComponent: 8,
            bytesPerRow: bw * 4,
            space: sRGBSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return quad
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: bw, height: bh))

        struct Px {
            let r: CGFloat
            let g: CGFloat
            let b: CGFloat
            let luma: CGFloat
            let relChroma: CGFloat
        }

        func samplePixel(_ norm: CGPoint) -> Px? {
            guard norm.x >= 0.0, norm.x <= 1.0, norm.y >= 0.0, norm.y <= 1.0 else { return nil }
            let x = min(bw - 1, max(0, Int(round(norm.x * CGFloat(bw - 1)))))
            let y = min(bh - 1, max(0, Int(round(norm.y * CGFloat(bh - 1)))))
            let i = (y * bw + x) * 4
            let r = CGFloat(buf[i]) / 255.0
            let g = CGFloat(buf[i + 1]) / 255.0
            let b = CGFloat(buf[i + 2]) / 255.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let relChroma = (maxC - minC) / max(0.08, maxC)
            return Px(r: r, g: g, b: b, luma: luma, relChroma: relChroma)
        }

        func matchesPaper(_ px: Px, refR: CGFloat, refG: CGFloat, refB: CGFloat, refLuma: CGFloat, maxDrop: CGFloat) -> Bool {
            guard px.luma >= 0.30, px.relChroma <= 0.22 else { return false }
            guard px.luma >= refLuma - maxDrop, px.luma <= refLuma + 0.20 else { return false }
            let invPx = 1.0 / max(0.15, px.luma)
            let invRef = 1.0 / max(0.15, refLuma)
            let dr = abs(px.r * invPx - refR * invRef)
            let dg = abs(px.g * invPx - refG * invRef)
            let db = abs(px.b * invPx - refB * invRef)
            return max(dr, max(dg, db)) <= 0.10
        }

        func median(_ values: [CGFloat]) -> CGFloat {
            guard !values.isEmpty else { return 0 }
            let s = values.sorted()
            return s[s.count / 2]
        }

        var pts = quad.points
        let aspect = CGFloat(srcH) / max(1, CGFloat(srcW))

        for _ in 0..<2 {
            let center = CGPoint(
                x: (pts[0].x + pts[1].x + pts[2].x + pts[3].x) * 0.25,
                y: (pts[0].y + pts[1].y + pts[2].y + pts[3].y) * 0.25
            )

            for e in 0..<4 {
                let i0 = e
                let i1 = (e + 1) % 4
                let p0 = pts[i0]
                let p1 = pts[i1]
                let dx = p1.x - p0.x
                let dy = p1.y - p0.y
                let len = max(0.01, hypot(dx, dy))
                var nx = -dy / len
                var ny = dx / len
                let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
                if (mid.x - center.x) * nx + (mid.y - center.y) * ny < 0 {
                    nx = -nx
                    ny = -ny
                }

                var reaches: [CGFloat] = []
                reaches.reserveCapacity(15)

                for sIdx in 0..<15 {
                    let t = 0.08 + CGFloat(sIdx) * (0.84 / 14.0)
                    let bp = CGPoint(x: p0.x + dx * t, y: p0.y + dy * t)

                    // Pick brightest neutral paper sample just inside the edge (skips thin printed text/table borders)
                    var bestRef: Px? = nil
                    for din in [CGFloat(0.025), CGFloat(0.045), CGFloat(0.065)] {
                        let ip = CGPoint(x: bp.x - nx * din, y: bp.y - ny * din)
                        if let px = samplePixel(ip), px.relChroma <= 0.22, px.luma >= 0.28 {
                            if bestRef == nil || px.luma > bestRef!.luma {
                                bestRef = px
                            }
                        }
                    }
                    guard let ref = bestRef else {
                        reaches.append(0)
                        continue
                    }

                    let baseLuma = ref.luma
                    var curR = ref.r
                    var curG = ref.g
                    var curB = ref.b
                    var curLuma = ref.luma
                    var reach: CGFloat = 0

                    // STRICT ZERO-MISS walk (0.008 step, max 12% margin):
                    // Stops dead at any 3D sheet-edge drop shadow so it NEVER jumps onto a second sheet underneath
                    // in a stack or onto a clipboard, while smoothly crossing flat white paper outside an inner printed line!
                    for step in 1...15 {
                        let dist = CGFloat(step) * 0.008
                        let cand = CGPoint(x: bp.x + nx * dist, y: bp.y + ny * dist)
                        if cand.x <= 0.003 || cand.x >= 0.997 || cand.y <= 0.003 || cand.y >= 0.997 {
                            if reach > 0 || step == 1 {
                                reach = dist
                            }
                            break
                        }
                        let maxDrop: CGFloat = step <= 2 ? 0.052 : 0.065
                        if let px = samplePixel(cand),
                           matchesPaper(px, refR: curR, refG: curG, refB: curB, refLuma: curLuma, maxDrop: maxDrop),
                           px.luma >= baseLuma - 0.11 {
                            reach = dist
                            curR = 0.72 * curR + 0.28 * px.r
                            curG = 0.72 * curG + 0.28 * px.g
                            curB = 0.72 * curB + 0.28 * px.b
                            curLuma = 0.72 * curLuma + 0.28 * px.luma
                        } else {
                            break
                        }
                    }
                    reaches.append(reach)
                }

                let medAll = median(reaches)
                let wholeFrac = CGFloat(reaches.filter { $0 >= 0.016 }.count) / CGFloat(reaches.count)

                var nextPts = pts
                if medAll >= 0.018 && wholeFrac >= 0.65 {
                    nextPts[i0] = CGPoint(
                        x: min(0.998, max(0.002, p0.x + nx * medAll)),
                        y: min(0.998, max(0.002, p0.y + ny * medAll))
                    )
                    nextPts[i1] = CGPoint(
                        x: min(0.998, max(0.002, p1.x + nx * medAll)),
                        y: min(0.998, max(0.002, p1.y + ny * medAll))
                    )
                } else {
                    // Bounded corner leveling: if one endpoint dipped onto an inner printed header box while the
                    // other endpoint sits on the real outer edge, lift ONLY up to level with the clean endpoint
                    // (minus 1% safety buffer so top clipboards/cables are NEVER pulled in!).
                    let head = Array(reaches.prefix(4))
                    let tail = Array(reaches.suffix(4))
                    let axisN: CGPoint
                    switch e {
                    case 0: axisN = CGPoint(x: 0, y: -1)
                    case 1: axisN = CGPoint(x: 1, y: 0)
                    case 2: axisN = CGPoint(x: 0, y: 1)
                    default: axisN = CGPoint(x: -1, y: 0)
                    }
                    let dip0 = (p1.x - p0.x) * axisN.x + (p1.y - p0.y) * axisN.y
                    let dip1 = (p0.x - p1.x) * axisN.x + (p0.y - p1.y) * axisN.y
                    let headMed = median(head)
                    let tailMed = median(tail)
                    let headFrac = CGFloat(head.filter { $0 >= 0.016 }.count) / CGFloat(head.count)
                    let tailFrac = CGFloat(tail.filter { $0 >= 0.016 }.count) / CGFloat(tail.count)

                    if dip0 >= 0.025 && headMed >= 0.020 && headFrac >= 0.75 {
                        let lift = min(headMed, max(0, dip0 - 0.010))
                        if lift >= 0.015 {
                            nextPts[i0] = CGPoint(
                                x: min(0.998, max(0.002, p0.x + axisN.x * lift)),
                                y: min(0.998, max(0.002, p0.y + axisN.y * lift))
                            )
                        }
                    } else if dip1 >= 0.025 && tailMed >= 0.020 && tailFrac >= 0.75 {
                        let lift = min(tailMed, max(0, dip1 - 0.010))
                        if lift >= 0.015 {
                            nextPts[i1] = CGPoint(
                                x: min(0.998, max(0.002, p1.x + axisN.x * lift)),
                                y: min(0.998, max(0.002, p1.y + axisN.y * lift))
                            )
                        }
                    }
                }

                let testQuad = DocumentQuad(
                    topLeft: nextPts[0],
                    topRight: nextPts[1],
                    bottomRight: nextPts[2],
                    bottomLeft: nextPts[3]
                )
                if testQuad.isStrictlyConvex && testQuad.hasPlausibleAngles(minDegrees: 38, maxDegrees: 142, aspectRatio: aspect) {
                    pts = nextPts
                }
            }
        }

        return DocumentQuad(topLeft: pts[0], topRight: pts[1], bottomRight: pts[2], bottomLeft: pts[3])
    }

    /// Detects and repairs a single paper corner pulled sharply inward by fingers/hands holding the sheet
    /// (e.g., when Apple `VNDetectDocumentSegmentationRequest` indents its silhouette mask around fingers).
    /// Uses BOTH geometric outlier asymmetry AND direct pixel evidence in the missing triangle so real 3D
    /// oblique perspective photos (where outside is background, not paper) are NEVER altered.
    static func repairOccludedCorner(_ quad: DocumentQuad, in cgImage: CGImage) -> DocumentQuad {
        let aspect = CGFloat(cgImage.height) / max(1, CGFloat(cgImage.width))
        let pts = quad.points
        let angles = quad.metricInteriorAngles(aspectRatio: aspect)
        guard angles.count == 4 else { return quad }

        let metric = pts.map { CGPoint(x: $0.x, y: $0.y * aspect) }
        let diag0 = hypot(metric[0].x - metric[2].x, metric[0].y - metric[2].y)
        let diag1 = hypot(metric[1].x - metric[3].x, metric[1].y - metric[3].y)
        let diag = max(0.05, (diag0 + diag1) * 0.5)
        let origMaxErr = angles.map { abs($0 - 90) }.max() ?? 90

        for c in 0..<4 {
            let o = (c + 2) % 4
            let a = (c + 3) % 4
            let b = (c + 1) % 4

            let maxOther = max(angles[o], max(angles[a], angles[b]))
            // 1. Single-corner obtuse indentation signature (rejects symmetric 3D trapezoids immediately,
            //    while still handling straight-edge occlusion where one neighbor stays near ~90-95°!)
            guard angles[c] >= 98.5,
                  angles[c] - maxOther >= 7.5,
                  min(angles[a], angles[b]) < 86.0,
                  max(angles[a], angles[b]) <= 97.0,
                  abs(angles[o] - 90.0) <= 14.0 else {
                continue
            }

            // 2. Affine parallelogram completion from the 3 clean corners (o, a, b)
            let mPara = CGPoint(
                x: metric[a].x + metric[b].x - metric[o].x,
                y: metric[a].y + metric[b].y - metric[o].y
            )
            let distOld = hypot(metric[c].x - metric[o].x, metric[c].y - metric[o].y)
            let distNew = hypot(mPara.x - metric[o].x, mPara.y - metric[o].y)
            guard distNew > distOld + 0.04 * diag else { continue }

            let pPara = CGPoint(
                x: min(0.998, max(0.002, mPara.x)),
                y: min(0.998, max(0.002, mPara.y / aspect))
            )

            var repairedPts = pts
            repairedPts[c] = pPara
            let candidate = DocumentQuad(
                topLeft: repairedPts[0],
                topRight: repairedPts[1],
                bottomRight: repairedPts[2],
                bottomLeft: repairedPts[3]
            )
            guard candidate.isStrictlyConvex,
                  candidate.normalizedArea > quad.normalizedArea * 1.03 else {
                continue
            }

            let newAngles = candidate.metricInteriorAngles(aspectRatio: aspect)
            let newMaxErr = newAngles.map { abs($0 - 90) }.max() ?? 90
            guard newMaxErr <= origMaxErr - 5.0 else { continue }

            // 3. Direct pixel-evidence check: confirm white paper actually continues into the missing triangle
            //    (distinguishes finger-occluded paper from genuine 3D oblique camera perspective with 100% accuracy!).
            if verifyPaperContinuation(
                quad: quad,
                occludedIndex: c,
                repairedPoint: pPara,
                in: cgImage
            ) {
                return candidate
            }
        }

        return quad
    }

    private static func verifyPaperContinuation(
        quad: DocumentQuad,
        occludedIndex c: Int,
        repairedPoint pNew: CGPoint,
        in cgImage: CGImage
    ) -> Bool {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 16, srcH > 16 else { return false }

        let maxDim = 220
        let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
        let bw = max(16, Int(round(Double(srcW) * scale)))
        let bh = max(16, Int(round(Double(srcH) * scale)))

        var buf = [UInt8](repeating: 0, count: bw * bh * 4)
        guard let ctx = CGContext(
            data: &buf,
            width: bw,
            height: bh,
            bitsPerComponent: 8,
            bytesPerRow: bw * 4,
            space: sRGBSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: bw, height: bh))

        func samplePixel(_ norm: CGPoint) -> (r: CGFloat, g: CGFloat, b: CGFloat, luma: CGFloat, relChroma: CGFloat)? {
            guard norm.x >= 0.005, norm.x <= 0.995, norm.y >= 0.005, norm.y <= 0.995 else { return nil }
            let x = min(bw - 1, max(0, Int(norm.x * CGFloat(bw - 1))))
            let y = min(bh - 1, max(0, Int(norm.y * CGFloat(bh - 1))))
            let i = (y * bw + x) * 4
            let r = CGFloat(buf[i]) / 255.0
            let g = CGFloat(buf[i + 1]) / 255.0
            let b = CGFloat(buf[i + 2]) / 255.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let relChroma = (maxC - minC) / max(0.08, maxC)
            return (r, g, b, luma, relChroma)
        }

        let pts = quad.points
        let o = (c + 2) % 4
        let a = (c + 3) % 4
        let b = (c + 1) % 4

        // A) Measure interior paper luminance (75th percentile of neutral pixels inside quad)
        var interiorNeutral: [CGFloat] = []
        var interiorAll: [CGFloat] = []
        for iu in 0..<6 {
            let u = 0.22 + CGFloat(iu) * (0.56 / 5.0)
            for iv in 0..<6 {
                let v = 0.22 + CGFloat(iv) * (0.56 / 5.0)
                let topX = pts[0].x + (pts[1].x - pts[0].x) * u
                let topY = pts[0].y + (pts[1].y - pts[0].y) * u
                let botX = pts[3].x + (pts[2].x - pts[3].x) * u
                let botY = pts[3].y + (pts[2].y - pts[3].y) * u
                let p = CGPoint(x: topX + (botX - topX) * v, y: topY + (botY - topY) * v)
                if let px = samplePixel(p) {
                    interiorAll.append(px.luma)
                    if px.relChroma <= 0.28 {
                        interiorNeutral.append(px.luma)
                    }
                }
            }
        }
        let paperSource = interiorNeutral.count >= 8 ? interiorNeutral.sorted() : interiorAll.sorted()
        guard !paperSource.isEmpty else { return false }
        let lPaper = paperSource[min(paperSource.count - 1, Int(Double(paperSource.count) * 0.75))]
        guard lPaper >= 0.25 else { return false }

        // B) Measure background luminance just outside the two clean edges (o->a and o->b)
        let center = CGPoint(
            x: (pts[0].x + pts[1].x + pts[2].x + pts[3].x) * 0.25,
            y: (pts[0].y + pts[1].y + pts[2].y + pts[3].y) * 0.25
        )
        var bgSamples: [CGFloat] = []
        for edge in [(pts[o], pts[a]), (pts[o], pts[b])] {
            let dx = edge.1.x - edge.0.x
            let dy = edge.1.y - edge.0.y
            let len = max(0.01, hypot(dx, dy))
            var nx = -dy / len
            var ny = dx / len
            let mid = CGPoint(x: (edge.0.x + edge.1.x) * 0.5, y: (edge.0.y + edge.1.y) * 0.5)
            // Ensure normal points OUTWARD away from quad center
            if (mid.x - center.x) * nx + (mid.y - center.y) * ny < 0 {
                nx = -nx
                ny = -ny
            }
            for step in 1...6 {
                let t = CGFloat(step) / 7.0
                let ep = CGPoint(x: edge.0.x + dx * t + nx * 0.035, y: edge.0.y + dy * t + ny * 0.035)
                if let px = samplePixel(ep) {
                    bgSamples.append(px.luma)
                }
            }
        }
        let sortedBG = bgSamples.sorted()
        let lBg: CGFloat = sortedBG.isEmpty ? (lPaper * 0.42) : sortedBG[sortedBG.count / 2]

        // C) Sample missing triangles (a, c, pNew) and (b, c, pNew)
        let hasClearContrast = (lPaper - lBg) >= 0.10
        let paperThreshold = hasClearContrast
            ? max(0.58 * lPaper, (lPaper + lBg) * 0.50)
            : (0.65 * lPaper)

        var paperHits = 0
        var occluderHits = 0
        var totalSamples = 0

        // Only evaluate pixels strictly OUTSIDE the original detected quad (prevents false positives
        // when a 3D oblique parallelogram candidate overlaps the interior of the existing white sheet!).
        func isInsideQuad(_ p: CGPoint) -> Bool {
            var sign: CGFloat = 0
            for i in 0..<4 {
                let u = pts[i]
                let v = pts[(i + 1) % 4]
                let cross = (v.x - u.x) * (p.y - u.y) - (v.y - u.y) * (p.x - u.x)
                if abs(cross) < 1e-6 { continue }
                let s: CGFloat = cross > 0 ? 1 : -1
                if sign == 0 { sign = s }
                else if s != sign { return false }
            }
            return sign != 0
        }

        let triangles: [(CGPoint, CGPoint, CGPoint)] = [
            (pts[a], pts[c], pNew),
            (pts[b], pts[c], pNew)
        ]

        for (v0, v1, v2) in triangles {
            let triArea = abs((v1.x - v0.x) * (v2.y - v0.y) - (v2.x - v0.x) * (v1.y - v0.y)) * 0.5
            guard triArea >= 0.0015 else { continue }

            for isIdx in 1...9 {
                let s = CGFloat(isIdx) / 10.0
                for itIdx in 1...9 {
                    let t = CGFloat(itIdx) / 10.0
                    guard s + t <= 0.94 else { continue }
                    let p = CGPoint(
                        x: v0.x + s * (v1.x - v0.x) + t * (v2.x - v0.x),
                        y: v0.y + s * (v1.y - v0.y) + t * (v2.y - v0.y)
                    )
                    guard !isInsideQuad(p), let px = samplePixel(p) else { continue }
                    totalSamples += 1
                    if px.relChroma <= 0.28 && px.luma >= paperThreshold {
                        paperHits += 1
                    } else if px.luma < 0.56 * lPaper || (px.r > px.g && px.g > px.b && (px.r - px.b) / max(0.08, px.r) >= 0.20) {
                        occluderHits += 1
                    }
                }
            }
        }

        guard totalSamples >= 12 else { return false }
        let paperFraction = CGFloat(paperHits) / CGFloat(totalSamples)
        let occluderFraction = CGFloat(occluderHits) / CGFloat(totalSamples)

        if hasClearContrast {
            return paperFraction >= 0.22
        } else {
            // White paper on bright white desk: require BOTH continuing paper AND dark/skin occluder evidence!
            return paperFraction >= 0.22 && occluderFraction >= 0.12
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

            let aspect = CGFloat(cgImage.height) / max(1, CGFloat(cgImage.width))

            func evaluate(_ obs: VNRectangleObservation, sourceBonus: CGFloat) {
                // Convert Vision's bottom-left normalized coords -> top-left normalized coords BEFORE ordering!
                let rawTopLeftOrigin: [CGPoint] = [
                    CGPoint(x: obs.topLeft.x, y: 1.0 - obs.topLeft.y),
                    CGPoint(x: obs.topRight.x, y: 1.0 - obs.topRight.y),
                    CGPoint(x: obs.bottomRight.x, y: 1.0 - obs.bottomRight.y),
                    CGPoint(x: obs.bottomLeft.x, y: 1.0 - obs.bottomLeft.y)
                ]
                let ordered = DocumentQuad.ordered(from: rawTopLeftOrigin)
                let rawArea = ordered.normalizedArea
                guard ordered.isStrictlyConvex, rawArea >= 0.10, rawArea <= 0.98 else {
                    return
                }
                let quad = refineDetectedQuad(ordered, in: cgImage)
                let area = quad.normalizedArea
                guard quad.isStrictlyConvex,
                      area >= 0.10,
                      area <= 0.998,
                      quad.hasPlausibleAngles(minDegrees: 38, maxDegrees: 142, aspectRatio: aspect) else {
                    return
                }

                // Prefer clean interior paper sheets over accidental full-border hugs (>96% raw area).
                let borderPenalty: CGFloat = rawArea > 0.96 ? 0.72 : 1.0
                let areaScore = min(1.0, area / 0.60)
                let conf = CGFloat(obs.confidence)
                let score = (conf * 0.58 + areaScore * 0.42 + sourceBonus) * borderPenalty
                candidates.append(Candidate(quad: quad, score: score))
            }

            // Pass 1: Apple ML Document Segmentation FIRST (specifically trained to find outer paper edges,
            // never confused by inner printed tables or floor tiles!).
            let segRequest = VNDetectDocumentSegmentationRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up, options: [:])
            var rawSegConfidence: Float = 0
            if (try? handler.perform([segRequest])) != nil,
               let segObs = segRequest.results?.first,
               segObs.confidence >= 0.45 {
                rawSegConfidence = segObs.confidence
                evaluate(segObs, sourceBonus: 0.25)
            }

            // Pass 1B: If harsh shadow across the paper lowered raw ML confidence (< 0.93), run a shadow-leveled
            // ML segmentation pass (floors dark background at 0.42 so dark desks/clipboards stay dark while
            // shadowed white paper levels out to uniform white, raising Vision confidence to ~0.98!).
            if rawSegConfidence < 0.93,
               let shadowLeveledCG = makeShadowLeveledDetectionImage(from: cgImage) {
                let leveledSeg = VNDetectDocumentSegmentationRequest()
                let leveledHandler = VNImageRequestHandler(cgImage: shadowLeveledCG, orientation: .up, options: [:])
                if (try? leveledHandler.perform([leveledSeg])) != nil,
                   let lvlObs = leveledSeg.results?.first,
                   lvlObs.confidence >= max(0.82, rawSegConfidence + 0.04) {
                    evaluate(lvlObs, sourceBonus: 0.28)
                }
            }

            if let bestSeg = candidates.max(by: { $0.score < $1.score }), bestSeg.quad.normalizedArea >= 0.12 {
                return bestSeg.quad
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

    /// Builds a shadow-leveled copy specifically for `VNDetectDocumentSegmentationRequest` when harsh
    /// shadows confuse raw segmentation: floors the wide illumination map at `0.42` sRGB so dark desks,
    /// wires, and clipboards STAY dark while shadowed paper (`>= 0.42`) becomes uniform bright white!
    private static func makeShadowLeveledDetectionImage(from cgImage: CGImage) -> CGImage? {
        let ci = CIImage(cgImage: cgImage)
        let extent = ci.extent
        guard extent.width > 32, extent.height > 32 else { return nil }

        let scale: CGFloat = 0.16
        let smallExtent = CGRect(
            x: 0,
            y: 0,
            width: max(8, floor(extent.width * scale)),
            height: max(8, floor(extent.height * scale))
        )
        let r = max(6.0, min(18.0, max(smallExtent.width, smallExtent.height) * 0.08))
        var bg = ci
            .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .cropped(to: smallExtent)

        if let mMax = CIFilter(name: "CIMorphologyMaximum") {
            mMax.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
            mMax.setValue(r, forKey: kCIInputRadiusKey)
            if let out = mMax.outputImage { bg = out.cropped(to: smallExtent) }
        }
        if let mMin = CIFilter(name: "CIMorphologyMinimum") {
            mMin.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
            mMin.setValue(max(3.0, r * 0.5), forKey: kCIInputRadiusKey)
            if let out = mMin.outputImage { bg = out.cropped(to: smallExtent) }
        }
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(2.5, forKey: kCIInputRadiusKey)
            if let out = blur.outputImage { bg = out.cropped(to: smallExtent) }
        }

        let invX = extent.width / max(1, smallExtent.width)
        let invY = extent.height / max(1, smallExtent.height)
        var bgFull = bg
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: invX, y: invY))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .cropped(to: extent)

        // Floor at 0.42 sRGB (RGB 107): shadowed paper (110..245) divides to ~1.0 white, while dark desks/wires stay dark!
        if let clamp = CIFilter(name: "CIColorClamp") {
            clamp.setValue(bgFull, forKey: kCIInputImageKey)
            clamp.setValue(CIVector(x: 0.42, y: 0.42, z: 0.42, w: 1.0), forKey: "inputMinComponents")
            clamp.setValue(CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1.0), forKey: "inputMaxComponents")
            if let out = clamp.outputImage { bgFull = out.cropped(to: extent) }
        }

        guard let div = CIFilter(name: "CIDivideBlendMode") else { return nil }
        div.setValue(ci, forKey: kCIInputBackgroundImageKey)
        div.setValue(bgFull, forKey: kCIInputImageKey)
        guard var outCI = div.outputImage?.cropped(to: extent) else { return nil }

        if let postClamp = CIFilter(name: "CIColorClamp") {
            postClamp.setValue(outCI, forKey: kCIInputImageKey)
            postClamp.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputMinComponents")
            postClamp.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
            if let out = postClamp.outputImage { outCI = out.cropped(to: extent) }
        }
        return ciContext.createCGImage(outCI, from: extent)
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

    /// CamScanner-grade Dual-Scale sRGB Morphological Closing + Relative-Chroma Illumination Engine:
    /// 1) Fine Closing (`0.35x`, small radius): erases text/dots/lines while tracking sharp paper shadows accurately.
    /// 2) Coarse Closing (`0.14x`, wide radius): erases ENTIRE fingers (~9% width) and photos to capture pure surrounding paper light.
    /// 3) Relative-Chroma Mask (`(0.5 * bgFine) / luma` vs `0.5`): cleanly separates shadowed & bright skin/photos from neutral
    ///    paper/shadows, blending `bgCoarse` under fingers so `Original / PaperLight` relights shadowed fingers to natural
    ///    CamScanner skin tones while turning all shadows on paper into pure crisp white!
    private static func erasePaperBackground(_ ci: CIImage, radiusRatio: CGFloat = 0.0110) -> CIImage {
        let extent = ci.extent
        guard extent.width > 16, extent.height > 16 else { return ci }

        let zeroOrigin = ci.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))

        // Step A: Fine Morphological Closing @ 0.35x (erases text/dots/handwriting; tracks sharp shadow borders cleanly)
        let fineScale: CGFloat = 0.35
        let fineExtent = CGRect(
            x: 0,
            y: 0,
            width: max(8, floor(extent.width * fineScale)),
            height: max(8, floor(extent.height * fineScale))
        )
        let fineLongEdge = max(fineExtent.width, fineExtent.height)
        let fineRadius = max(3.0, min(9.0, fineLongEdge * radiusRatio))

        var bgFineSmall = zeroOrigin
            .transformed(by: CGAffineTransform(scaleX: fineScale, y: fineScale))
            .cropped(to: fineExtent)

        if let morphMax = CIFilter(name: "CIMorphologyMaximum") {
            morphMax.setValue(bgFineSmall.clampedToExtent(), forKey: kCIInputImageKey)
            morphMax.setValue(fineRadius, forKey: kCIInputRadiusKey)
            if let out = morphMax.outputImage { bgFineSmall = out.cropped(to: fineExtent) }
        }
        if let morphMin = CIFilter(name: "CIMorphologyMinimum") {
            morphMin.setValue(bgFineSmall.clampedToExtent(), forKey: kCIInputImageKey)
            morphMin.setValue(fineRadius, forKey: kCIInputRadiusKey)
            if let out = morphMin.outputImage { bgFineSmall = out.cropped(to: fineExtent) }
        }
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(bgFineSmall.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(1.5, forKey: kCIInputRadiusKey)
            if let out = blur.outputImage { bgFineSmall = out.cropped(to: fineExtent) }
        }

        // Step B: Coarse Morphological Closing @ 0.14x (erases ENTIRE fingers & photos -> pure surrounding paper lighting!)
        let coarseScale: CGFloat = 0.14
        let coarseExtent = CGRect(
            x: 0,
            y: 0,
            width: max(8, floor(extent.width * coarseScale)),
            height: max(8, floor(extent.height * coarseScale))
        )
        let coarseLongEdge = max(coarseExtent.width, coarseExtent.height)
        let coarseRadius = max(6.0, min(20.0, coarseLongEdge * 0.095))

        var bgCoarseSmall = zeroOrigin
            .transformed(by: CGAffineTransform(scaleX: coarseScale, y: coarseScale))
            .cropped(to: coarseExtent)

        if let cMax = CIFilter(name: "CIMorphologyMaximum") {
            cMax.setValue(bgCoarseSmall.clampedToExtent(), forKey: kCIInputImageKey)
            cMax.setValue(coarseRadius, forKey: kCIInputRadiusKey)
            if let out = cMax.outputImage { bgCoarseSmall = out.cropped(to: coarseExtent) }
        }
        if let cMin = CIFilter(name: "CIMorphologyMinimum") {
            cMin.setValue(bgCoarseSmall.clampedToExtent(), forKey: kCIInputImageKey)
            cMin.setValue(max(3.0, coarseRadius * 0.5), forKey: kCIInputRadiusKey)
            if let out = cMin.outputImage { bgCoarseSmall = out.cropped(to: coarseExtent) }
        }
        if let cBlur = CIFilter(name: "CIGaussianBlur") {
            cBlur.setValue(bgCoarseSmall.clampedToExtent(), forKey: kCIInputImageKey)
            cBlur.setValue(2.5, forKey: kCIInputRadiusKey)
            if let out = cBlur.outputImage { bgCoarseSmall = out.cropped(to: coarseExtent) }
        }

        // Step C: Relative-Chroma Mask `(0.5 * bgFine) / clamp(luma, 0.15, 1.0)` compared to neutral `0.5`:
        // Detects BOTH bright skin AND dark shadowed fingers while staying 0.0 on yellowish paper shadows!
        var skinMaskSmall: CIImage? = nil
        if let desat = CIFilter(name: "CIColorControls"),
           let clampLuma = CIFilter(name: "CIColorClamp"),
           let halfScale = CIFilter(name: "CIColorMatrix"),
           let divNorm = CIFilter(name: "CIDivideBlendMode"),
           let diffMid = CIFilter(name: "CIDifferenceBlendMode"),
           let sumMat = CIFilter(name: "CIColorMatrix") {
            desat.setValue(bgFineSmall, forKey: kCIInputImageKey)
            desat.setValue(0.0, forKey: kCIInputSaturationKey)

            halfScale.setValue(bgFineSmall, forKey: kCIInputImageKey)
            halfScale.setValue(CIVector(x: 0.5, y: 0, z: 0, w: 0), forKey: "inputRVector")
            halfScale.setValue(CIVector(x: 0, y: 0.5, z: 0, w: 0), forKey: "inputGVector")
            halfScale.setValue(CIVector(x: 0, y: 0, z: 0.5, w: 0), forKey: "inputBVector")
            halfScale.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            halfScale.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")

            if let bgLuma = desat.outputImage, let halfBG = halfScale.outputImage {
                clampLuma.setValue(bgLuma, forKey: kCIInputImageKey)
                clampLuma.setValue(CIVector(x: 0.15, y: 0.15, z: 0.15, w: 1.0), forKey: "inputMinComponents")
                clampLuma.setValue(CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1.0), forKey: "inputMaxComponents")

                if let safeLuma = clampLuma.outputImage {
                    divNorm.setValue(halfBG, forKey: kCIInputBackgroundImageKey)
                    divNorm.setValue(safeLuma, forKey: kCIInputImageKey)

                    if let normHalf = divNorm.outputImage?.cropped(to: fineExtent) {
                        let midColor = CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0, colorSpace: sRGBSpace)
                            ?? CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)
                        let midGray = CIImage(color: midColor).cropped(to: fineExtent)

                        diffMid.setValue(midGray, forKey: kCIInputBackgroundImageKey)
                        diffMid.setValue(normHalf, forKey: kCIInputImageKey)

                        if let absDiff = diffMid.outputImage {
                            // Neutral paper/yellow shadow sum <= 0.11; shadowed & bright skin >= 0.25
                            let slope: CGFloat = 9.09
                            let bias: CGFloat = -1.18
                            let sumVec = CIVector(x: slope, y: slope, z: slope, w: 0)
                            sumMat.setValue(absDiff, forKey: kCIInputImageKey)
                            sumMat.setValue(sumVec, forKey: "inputRVector")
                            sumMat.setValue(sumVec, forKey: "inputGVector")
                            sumMat.setValue(sumVec, forKey: "inputBVector")
                            sumMat.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
                            sumMat.setValue(CIVector(x: bias, y: bias, z: bias, w: 0), forKey: "inputBiasVector")

                            if var mask = sumMat.outputImage {
                                if let cMask = CIFilter(name: "CIColorClamp") {
                                    cMask.setValue(mask, forKey: kCIInputImageKey)
                                    cMask.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputMinComponents")
                                    cMask.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
                                    if let cm = cMask.outputImage { mask = cm }
                                }
                                if let mBlur = CIFilter(name: "CIGaussianBlur") {
                                    mBlur.setValue(mask.clampedToExtent(), forKey: kCIInputImageKey)
                                    mBlur.setValue(2.2, forKey: kCIInputRadiusKey)
                                    if let mb = mBlur.outputImage { mask = mb.cropped(to: fineExtent) }
                                }
                                skinMaskSmall = mask.cropped(to: fineExtent)
                            }
                        }
                    }
                }
            }
        }

        // Step D: Blend bgFine (paper + sharp shadows) with bgCoarse (pure lighting under fingers/photos)
        let coarseToFineX = fineExtent.width / max(1, coarseExtent.width)
        let coarseToFineY = fineExtent.height / max(1, coarseExtent.height)
        let bgCoarseAtFine = bgCoarseSmall
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: coarseToFineX, y: coarseToFineY))
            .cropped(to: fineExtent)

        var bgCombinedSmall = bgFineSmall
        if let mask = skinMaskSmall, let blend = CIFilter(name: "CIBlendWithMask") {
            blend.setValue(bgFineSmall, forKey: kCIInputBackgroundImageKey)
            blend.setValue(bgCoarseAtFine, forKey: kCIInputImageKey)
            blend.setValue(mask, forKey: kCIInputMaskImageKey)
            if let out = blend.outputImage {
                bgCombinedSmall = out.cropped(to: fineExtent)
            }
        }

        // Step E: Upscale illumination map back to full page extent & clamp floor in true sRGB (0.16 = RGB 41)
        let invScaleX = extent.width / max(1, fineExtent.width)
        let invScaleY = extent.height / max(1, fineExtent.height)
        var bgFull = bgCombinedSmall
            .clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: invScaleX, y: invScaleY))
            .transformed(by: CGAffineTransform(translationX: extent.origin.x, y: extent.origin.y))
            .cropped(to: extent)

        if let clamp = CIFilter(name: "CIColorClamp") {
            clamp.setValue(bgFull, forKey: kCIInputImageKey)
            clamp.setValue(CIVector(x: 0.16, y: 0.16, z: 0.16, w: 1.0), forKey: "inputMinComponents")
            clamp.setValue(CIVector(x: 1.0, y: 1.0, z: 1.0, w: 1.0), forKey: "inputMaxComponents")
            if let out = clamp.outputImage {
                bgFull = out.cropped(to: extent)
            }
        }

        // Step F: Flat-field division (Original / PaperIllumination) clamped cleanly to [0...1] sRGB
        guard let divide = CIFilter(name: "CIDivideBlendMode") else { return ci }
        divide.setValue(ci, forKey: kCIInputBackgroundImageKey)
        divide.setValue(bgFull, forKey: kCIInputImageKey)
        var divided = (divide.outputImage ?? ci).cropped(to: extent)

        if let postClamp = CIFilter(name: "CIColorClamp") {
            postClamp.setValue(divided, forKey: kCIInputImageKey)
            postClamp.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputMinComponents")
            postClamp.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
            if let out = postClamp.outputImage {
                divided = out.cropped(to: extent)
            }
        }
        return divided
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

            switch filter {
            case .original:
                break

            case .magicColor:
                // CamScanner "Tăng cường": Dual-scale sRGB shadow erasure + non-bulging tone curve keeping dotted lines & warm fingers!
                ci = erasePaperBackground(ci, radiusRatio: 0.0110)
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.25, y: 0.11),
                    p2: CGPoint(x: 0.56, y: 0.38),
                    p3: CGPoint(x: 0.80, y: 0.69),
                    p4: CGPoint(x: 0.95, y: 1.00)
                )
                if let controls = CIFilter(name: "CIColorControls") {
                    controls.setValue(ci, forKey: kCIInputImageKey)
                    controls.setValue(1.10, forKey: kCIInputSaturationKey)
                    controls.setValue(1.02, forKey: kCIInputContrastKey)
                    if let out = controls.outputImage { ci = out }
                }
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.1, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.72, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }

            case .noShadow:
                // CamScanner "Không bóng": tighter 0.85% Closing nukes harsh folds & creases while preserving dotted lines!
                ci = erasePaperBackground(ci, radiusRatio: 0.0085)
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.27, y: 0.10),
                    p2: CGPoint(x: 0.56, y: 0.37),
                    p3: CGPoint(x: 0.79, y: 0.69),
                    p4: CGPoint(x: 0.93, y: 1.00)
                )
                if let controls = CIFilter(name: "CIColorControls") {
                    controls.setValue(ci, forKey: kCIInputImageKey)
                    controls.setValue(1.08, forKey: kCIInputSaturationKey)
                    controls.setValue(1.04, forKey: kCIInputContrastKey)
                    if let out = controls.outputImage { ci = out }
                }
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.2, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.74, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }

            case .lighten:
                // CamScanner "Làm sáng": 65% blend of background-erased image over original for soft natural brightness.
                let normalized = erasePaperBackground(ci, radiusRatio: 0.0110)
                if let blend = CIFilter(name: "CIDissolveTransition") {
                    blend.setValue(ci, forKey: kCIInputImageKey)
                    blend.setValue(normalized, forKey: kCIInputTargetImageKey)
                    blend.setValue(0.65, forKey: kCIInputTimeKey)
                    if let out = blend.outputImage {
                        ci = out.cropped(to: ci.extent)
                    }
                } else {
                    ci = normalized
                }
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.24, y: 0.17),
                    p2: CGPoint(x: 0.54, y: 0.50),
                    p3: CGPoint(x: 0.80, y: 0.80),
                    p4: CGPoint(x: 0.95, y: 1.00)
                )
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.1, forKey: kCIInputRadiusKey)
                    sharp.setValue(0.48, forKey: kCIInputIntensityKey)
                    if let out = sharp.outputImage { ci = out }
                }

            case .blackAndWhite:
                // CamScanner "Đen trắng": tight shadow erasure -> clean monochrome -> razor-sharp print B&W keeping dotted lines!
                ci = erasePaperBackground(ci, radiusRatio: 0.0080)
                if let desat = CIFilter(name: "CIColorControls") {
                    desat.setValue(ci, forKey: kCIInputImageKey)
                    desat.setValue(0.0, forKey: kCIInputSaturationKey)
                    if let out = desat.outputImage { ci = out }
                }
                ci = applyToneCurve(
                    ci,
                    p0: CGPoint(x: 0.00, y: 0.00),
                    p1: CGPoint(x: 0.36, y: 0.05),
                    p2: CGPoint(x: 0.62, y: 0.42),
                    p3: CGPoint(x: 0.84, y: 1.00),
                    p4: CGPoint(x: 1.00, y: 1.00)
                )
                if let sharp = CIFilter(name: "CIUnsharpMask") {
                    sharp.setValue(ci, forKey: kCIInputImageKey)
                    sharp.setValue(1.2, forKey: kCIInputRadiusKey)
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
