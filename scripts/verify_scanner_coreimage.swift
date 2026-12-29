#!/usr/bin/env swift
import CoreGraphics
import CoreImage
import Foundation
import Vision

let sRGBSpace = CGColorSpace(name: CGColorSpace.sRGB)!
let ciContext = CIContext(options: [
    .useSoftwareRenderer: false,
    .cacheIntermediates: false,
    .workingColorSpace: sRGBSpace,
    .outputColorSpace: sRGBSpace
])

// MARK: - Part 1: Dual-Scale sRGB CamScanner Filter Verification (9 Pixel Assertions)

func makeTestDocumentCGImage(width: Int, height: Int) -> CGImage {
    var pixels = [UInt8](repeating: 255, count: width * height * 4)
    func fill(x0: Int, y0: Int, x1: Int, y1: Int, r: UInt8, g: UInt8, b: UInt8) {
        for y in max(0, y0)..<min(height, y1) {
            for x in max(0, x0)..<min(width, x1) {
                let i = (y * width + x) * 4
                pixels[i] = r
                pixels[i + 1] = g
                pixels[i + 2] = b
                pixels[i + 3] = 255
            }
        }
    }

    // Left half: hard yellowish shadow [115, 108, 95]; Right half: bright paper [242, 240, 238]
    fill(x0: 0, y0: 0, x1: width / 2, y1: height, r: 115, g: 108, b: 95)
    fill(x0: width / 2, y0: 0, x1: width, y1: height, r: 242, g: 240, b: 238)

    // 8px black printed text inside shadow
    fill(x0: 240, y0: 200, x1: 248, y1: 600, r: 25, g: 25, b: 25)
    // 4px faint printed dotted line inside shadow (~76% of shadow paper brightness!)
    fill(x0: 298, y0: 200, x1: 302, y1: 600, r: 87, g: 82, b: 73)
    // 6px blue ballpoint pen inside shadow
    fill(x0: 360, y0: 200, x1: 366, y1: 600, r: 28, g: 46, b: 105)
    // 10px red construction stamp inside shadow
    fill(x0: 480, y0: 300, x1: 490, y1: 500, r: 115, g: 28, b: 25)
    // 140px wide DARK SHADOWED finger (exact Coteccons finger lighting!) inside left shadow
    fill(x0: 180, y0: 860, x1: 320, y1: height, r: 95, g: 72, b: 58)
    // 140px wide BRIGHT finger inside right bright paper
    fill(x0: 1120, y0: 860, x1: 1260, y1: height, r: 190, g: 125, b: 92)

    let data = Data(pixels)
    let provider = CGDataProvider(data: data as CFData)!
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: sRGBSpace,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )!
}

func runCamScannerEnhance(cgImage: CGImage) -> CGImage {
    var ci = CIImage(cgImage: cgImage)
    let extent = ci.extent
    let zeroOrigin = ci.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))

    // Step A: Fine Morphological Closing @ 0.35x
    let fineScale: CGFloat = 0.35
    let fineExtent = CGRect(
        x: 0,
        y: 0,
        width: max(8, floor(extent.width * fineScale)),
        height: max(8, floor(extent.height * fineScale))
    )
    let fineLongEdge = max(fineExtent.width, fineExtent.height)
    let fineRadius = max(3.0, min(9.0, fineLongEdge * 0.0110))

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

    // Step B: Coarse Morphological Closing @ 0.14x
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

    // Step C: Relative-Chroma Mask `(0.5 * bgFine) / clamp(luma, 0.15, 1.0)` vs `0.5`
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
                    let midColor = CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0, colorSpace: sRGBSpace)!
                    let midGray = CIImage(color: midColor).cropped(to: fineExtent)

                    diffMid.setValue(midGray, forKey: kCIInputBackgroundImageKey)
                    diffMid.setValue(normHalf, forKey: kCIInputImageKey)

                    if let absDiff = diffMid.outputImage {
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

    // Step D: Blend bgFine and bgCoarse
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
        if let out = blend.outputImage { bgCombinedSmall = out.cropped(to: fineExtent) }
    }

    // Step E: Upscale & clamp floor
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
        if let out = clamp.outputImage { bgFull = out.cropped(to: extent) }
    }

    // Step F: Division
    let divide = CIFilter(name: "CIDivideBlendMode")!
    divide.setValue(ci, forKey: kCIInputBackgroundImageKey)
    divide.setValue(bgFull, forKey: kCIInputImageKey)
    ci = divide.outputImage!.cropped(to: extent)

    if let postClamp = CIFilter(name: "CIColorClamp") {
        postClamp.setValue(ci, forKey: kCIInputImageKey)
        postClamp.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputMinComponents")
        postClamp.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents")
        if let out = postClamp.outputImage { ci = out.cropped(to: extent) }
    }

    let curve = CIFilter(name: "CIToneCurve")!
    curve.setValue(ci, forKey: kCIInputImageKey)
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.00, y: 0.00)), forKey: "inputPoint0")
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.25, y: 0.11)), forKey: "inputPoint1")
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.56, y: 0.38)), forKey: "inputPoint2")
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.80, y: 0.69)), forKey: "inputPoint3")
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.95, y: 1.00)), forKey: "inputPoint4")
    ci = curve.outputImage!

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

    return ciContext.createCGImage(ci, from: extent)!
}

// MARK: - Part 2: Pixel-Verified Occluded-Corner Recovery Verification (3 Geometry+Pixel Assertions)

struct TestQuad: Equatable {
    var topLeft: CGPoint
    var topRight: CGPoint
    var bottomRight: CGPoint
    var bottomLeft: CGPoint

    var points: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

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

    var isStrictlyConvex: Bool {
        let pts = points
        var sign: CGFloat = 0
        for i in 0..<4 {
            let a = pts[i]
            let b = pts[(i + 1) % 4]
            let c = pts[(i + 2) % 4]
            let cross = (b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x)
            if abs(cross) < 1e-5 { return false }
            if sign == 0 { sign = cross > 0 ? 1 : -1 }
            else if (cross > 0 ? 1 : -1) != sign { return false }
        }
        return true
    }

    func metricInteriorAngles(aspectRatio: CGFloat) -> [CGFloat] {
        let aspect = max(0.1, aspectRatio)
        let pts = points.map { CGPoint(x: $0.x, y: $0.y * aspect) }
        var res: [CGFloat] = []
        for i in 0..<4 {
            let prev = pts[(i + 3) % 4]
            let curr = pts[i]
            let next = pts[(i + 1) % 4]
            let v1 = CGPoint(x: prev.x - curr.x, y: prev.y - curr.y)
            let v2 = CGPoint(x: next.x - curr.x, y: next.y - curr.y)
            let l1 = hypot(v1.x, v1.y)
            let l2 = hypot(v2.x, v2.y)
            guard l1 > 0.02, l2 > 0.02 else { return [0, 0, 0, 0] }
            let cosV = max(-1, min(1, (v1.x * v2.x + v1.y * v2.y) / (l1 * l2)))
            res.append(acos(cosV) * 180 / .pi)
        }
        return res
    }
}

func expandEdgesToOuterPaperBoundary(_ quad: TestQuad, in cgImage: CGImage) -> TestQuad {
    let srcW = cgImage.width, srcH = cgImage.height
    let maxDim = 240
    let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
    let bw = max(16, Int(round(Double(srcW) * scale)))
    let bh = max(16, Int(round(Double(srcH) * scale)))

    var buf = [UInt8](repeating: 0, count: bw * bh * 4)
    let ctx = CGContext(data: &buf, width: bw, height: bh, bitsPerComponent: 8, bytesPerRow: bw * 4, space: sRGBSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .medium
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: bw, height: bh))

    struct Px { let r: CGFloat; let g: CGFloat; let b: CGFloat; let luma: CGFloat; let relChroma: CGFloat }
    func sample(_ norm: CGPoint) -> Px? {
        guard norm.x >= 0.0, norm.x <= 1.0, norm.y >= 0.0, norm.y <= 1.0 else { return nil }
        let x = min(bw - 1, max(0, Int(round(norm.x * CGFloat(bw - 1)))))
        let y = min(bh - 1, max(0, Int(round(norm.y * CGFloat(bh - 1)))))
        let i = (y * bw + x) * 4
        let r = CGFloat(buf[i]) / 255.0, g = CGFloat(buf[i + 1]) / 255.0, b = CGFloat(buf[i + 2]) / 255.0
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let maxC = max(r, max(g, b)), minC = min(r, min(g, b))
        return Px(r: r, g: g, b: b, luma: luma, relChroma: (maxC - minC) / max(0.08, maxC))
    }
    func matches(_ px: Px, _ rr: CGFloat, _ rg: CGFloat, _ rb: CGFloat, _ rl: CGFloat, _ maxDrop: CGFloat) -> Bool {
        guard px.luma >= 0.30, px.relChroma <= 0.22 else { return false }
        guard px.luma >= rl - maxDrop, px.luma <= rl + 0.20 else { return false }
        let ip = 1.0 / max(0.15, px.luma), ir = 1.0 / max(0.15, rl)
        return max(abs(px.r * ip - rr * ir), max(abs(px.g * ip - rg * ir), abs(px.b * ip - rb * ir))) <= 0.10
    }
    func med(_ v: [CGFloat]) -> CGFloat { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }

    var pts = quad.points
    let aspect = CGFloat(srcH) / max(1, CGFloat(srcW))
    for _ in 0..<2 {
        let center = CGPoint(x: (pts[0].x + pts[1].x + pts[2].x + pts[3].x) * 0.25, y: (pts[0].y + pts[1].y + pts[2].y + pts[3].y) * 0.25)
        for e in 0..<4 {
            let i0 = e, i1 = (e + 1) % 4
            let p0 = pts[i0], p1 = pts[i1]
            let dx = p1.x - p0.x, dy = p1.y - p0.y, len = max(0.01, hypot(dx, dy))
            var nx = -dy / len, ny = dx / len
            let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
            if (mid.x - center.x) * nx + (mid.y - center.y) * ny < 0 { nx = -nx; ny = -ny }
            var reaches: [CGFloat] = []
            for sIdx in 0..<15 {
                let t = 0.08 + CGFloat(sIdx) * (0.84 / 14.0)
                let bp = CGPoint(x: p0.x + dx * t, y: p0.y + dy * t)
                var bestRef: Px? = nil
                for din in [CGFloat(0.025), CGFloat(0.045), CGFloat(0.065)] {
                    if let px = sample(CGPoint(x: bp.x - nx * din, y: bp.y - ny * din)), px.relChroma <= 0.22, px.luma >= 0.28 {
                        if bestRef == nil || px.luma > bestRef!.luma { bestRef = px }
                    }
                }
                guard let ref = bestRef else { reaches.append(0); continue }
                let baseL = ref.luma
                var cr = ref.r, cg = ref.g, cb = ref.b, cl = ref.luma
                var reach: CGFloat = 0
                for step in 1...15 {
                    let dist = CGFloat(step) * 0.008
                    let cand = CGPoint(x: bp.x + nx * dist, y: bp.y + ny * dist)
                    if cand.x <= 0.003 || cand.x >= 0.997 || cand.y <= 0.003 || cand.y >= 0.997 {
                        if reach > 0 || step == 1 { reach = dist }
                        break
                    }
                    if let px = sample(cand), matches(px, cr, cg, cb, cl, step <= 2 ? 0.052 : 0.065), px.luma >= baseL - 0.11 {
                        reach = dist
                        cr = 0.72 * cr + 0.28 * px.r; cg = 0.72 * cg + 0.28 * px.g; cb = 0.72 * cb + 0.28 * px.b; cl = 0.72 * cl + 0.28 * px.luma
                    } else {
                        break
                    }
                }
                reaches.append(reach)
            }
            let medAll = med(reaches), head = Array(reaches.prefix(4)), tail = Array(reaches.suffix(4))
            let headMed = med(head), tailMed = med(tail)
            let wholeFrac = CGFloat(reaches.filter { $0 >= 0.016 }.count) / CGFloat(reaches.count)
            var nextPts = pts
            if medAll >= 0.018 && wholeFrac >= 0.65 {
                nextPts[i0] = CGPoint(x: min(0.998, max(0.002, p0.x + nx * medAll)), y: min(0.998, max(0.002, p0.y + ny * medAll)))
                nextPts[i1] = CGPoint(x: min(0.998, max(0.002, p1.x + nx * medAll)), y: min(0.998, max(0.002, p1.y + ny * medAll)))
            } else {
                let axisN: CGPoint = e == 0 ? CGPoint(x: 0, y: -1) : (e == 1 ? CGPoint(x: 1, y: 0) : (e == 2 ? CGPoint(x: 0, y: 1) : CGPoint(x: -1, y: 0)))
                let dip0 = (p1.x - p0.x) * axisN.x + (p1.y - p0.y) * axisN.y
                let dip1 = (p0.x - p1.x) * axisN.x + (p0.y - p1.y) * axisN.y
                let hf = CGFloat(head.filter { $0 >= 0.016 }.count) / CGFloat(head.count)
                let tf = CGFloat(tail.filter { $0 >= 0.016 }.count) / CGFloat(tail.count)
                if dip0 >= 0.025 && headMed >= 0.020 && hf >= 0.75 {
                    let lift = min(headMed, max(0, dip0 - 0.010))
                    if lift >= 0.015 {
                        nextPts[i0] = CGPoint(x: min(0.998, max(0.002, p0.x + axisN.x * lift)), y: min(0.998, max(0.002, p0.y + axisN.y * lift)))
                    }
                } else if dip1 >= 0.025 && tailMed >= 0.020 && tf >= 0.75 {
                    let lift = min(tailMed, max(0, dip1 - 0.010))
                    if lift >= 0.015 {
                        nextPts[i1] = CGPoint(x: min(0.998, max(0.002, p1.x + axisN.x * lift)), y: min(0.998, max(0.002, p1.y + axisN.y * lift)))
                    }
                }
            }
            let tq = TestQuad(topLeft: nextPts[0], topRight: nextPts[1], bottomRight: nextPts[2], bottomLeft: nextPts[3])
            let angs = tq.metricInteriorAngles(aspectRatio: aspect)
            if tq.isStrictlyConvex && angs.allSatisfy({ $0 >= 38 && $0 <= 142 }) { pts = nextPts }
        }
    }
    return TestQuad(topLeft: pts[0], topRight: pts[1], bottomRight: pts[2], bottomLeft: pts[3])
}

func trimEdgeIntrusions(_ quad: TestQuad, in cgImage: CGImage) -> TestQuad {
    let srcW = cgImage.width, srcH = cgImage.height
    let maxDim = 240
    let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
    let bw = max(16, Int(round(Double(srcW) * scale)))
    let bh = max(16, Int(round(Double(srcH) * scale)))
    var buf = [UInt8](repeating: 0, count: bw * bh * 4)
    let ctx = CGContext(data: &buf, width: bw, height: bh, bitsPerComponent: 8, bytesPerRow: bw * 4, space: sRGBSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.interpolationQuality = .medium
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: bw, height: bh))

    func sample(_ norm: CGPoint) -> (r: CGFloat, g: CGFloat, b: CGFloat, luma: CGFloat) {
        let x = min(bw - 1, max(0, Int(round(min(1, max(0, norm.x)) * CGFloat(bw - 1)))))
        let y = min(bh - 1, max(0, Int(round(min(1, max(0, norm.y)) * CGFloat(bh - 1)))))
        let i = (y * bw + x) * 4
        let r = CGFloat(buf[i]) / 255.0, g = CGFloat(buf[i + 1]) / 255.0, b = CGFloat(buf[i + 2]) / 255.0
        return (r, g, b, 0.2126 * r + 0.7152 * g + 0.0722 * b)
    }

    var pts = quad.points
    var il: [CGFloat] = []
    for iu in 0..<6 {
        let u = 0.22 + CGFloat(iu) * (0.56 / 5.0)
        for iv in 0..<6 {
            let v = 0.22 + CGFloat(iv) * (0.56 / 5.0)
            let tx = pts[0].x + (pts[1].x - pts[0].x) * u, ty = pts[0].y + (pts[1].y - pts[0].y) * u
            let bx = pts[3].x + (pts[2].x - pts[3].x) * u, by = pts[3].y + (pts[2].y - pts[3].y) * u
            il.append(sample(CGPoint(x: tx + (bx - tx) * v, y: ty + (by - ty) * v)).luma)
        }
    }
    il.sort()
    let lPaper = il[min(il.count - 1, Int(Double(il.count) * 0.75))]
    guard lPaper >= 0.28 else { return quad }

    func isBad(_ p: CGPoint) -> Bool {
        let s = sample(p)
        if s.r > s.g && s.g > s.b && (s.r - s.b) / max(0.08, s.r) >= 0.18 && s.luma >= 0.16 { return false }
        return s.luma < 0.56 * lPaper
    }
    func badFrac(_ p0: CGPoint, _ d: CGPoint, _ iv: CGPoint, _ depth: CGFloat) -> CGFloat {
        var bad = 0
        for idx in 0..<25 {
            let t = 0.12 + CGFloat(idx) * (0.76 / 24.0)
            if isBad(CGPoint(x: p0.x + d.x * t + iv.x * depth, y: p0.y + d.y * t + iv.y * depth)) { bad += 1 }
        }
        return CGFloat(bad) / 25.0
    }

    let center = CGPoint(x: (pts[0].x + pts[1].x + pts[2].x + pts[3].x) * 0.25, y: (pts[0].y + pts[1].y + pts[2].y + pts[3].y) * 0.25)
    for e in 0..<4 {
        let i0 = e, i1 = (e + 1) % 4
        let p0 = pts[i0], p1 = pts[i1]
        let d = CGPoint(x: p1.x - p0.x, y: p1.y - p0.y)
        let elen = max(0.01, hypot(d.x, d.y))
        var nx = -d.y / elen, ny = d.x / elen
        let mid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        if (center.x - mid.x) * nx + (center.y - mid.y) * ny < 0 { nx = -nx; ny = -ny }
        let iv = CGPoint(x: nx, y: ny)
        guard badFrac(p0, d, iv, 0.005) >= 0.18 else { continue }
        var td: CGFloat = 0
        for step in 1...9 {
            let depth = CGFloat(step) * 0.005
            td = depth
            if badFrac(p0, d, iv, depth) < 0.08 { break }
        }
        if td >= 0.005 && badFrac(p0, d, iv, td + 0.010) < 0.14 {
            pts[i0] = CGPoint(x: min(0.998, max(0.002, p0.x + iv.x * td)), y: min(0.998, max(0.002, p0.y + iv.y * td)))
            pts[i1] = CGPoint(x: min(0.998, max(0.002, p1.x + iv.x * td)), y: min(0.998, max(0.002, p1.y + iv.y * td)))
        }
    }
    return TestQuad(topLeft: pts[0], topRight: pts[1], bottomRight: pts[2], bottomLeft: pts[3])
}

func refineDetectedQuad(_ ordered: TestQuad, in cgImage: CGImage) -> TestQuad {
    let expanded = expandEdgesToOuterPaperBoundary(ordered, in: cgImage)
    let repaired = repairOccludedCorner(expanded, in: cgImage)
    return trimEdgeIntrusions(repaired, in: cgImage)
}

func repairOccludedCorner(_ quad: TestQuad, in cgImage: CGImage) -> TestQuad {
    let aspect = CGFloat(cgImage.height) / max(1, CGFloat(cgImage.width))
    let pts = quad.points
    let angles = quad.metricInteriorAngles(aspectRatio: aspect)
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
        guard angles[c] >= 98.5,
              angles[c] - maxOther >= 7.5,
              min(angles[a], angles[b]) < 86.0,
              max(angles[a], angles[b]) <= 97.0,
              abs(angles[o] - 90.0) <= 14.0 else { continue }

        let mPara = CGPoint(x: metric[a].x + metric[b].x - metric[o].x, y: metric[a].y + metric[b].y - metric[o].y)
        let distOld = hypot(metric[c].x - metric[o].x, metric[c].y - metric[o].y)
        let distNew = hypot(mPara.x - metric[o].x, mPara.y - metric[o].y)
        guard distNew > distOld + 0.04 * diag else { continue }

        let pPara = CGPoint(x: min(0.998, max(0.002, mPara.x)), y: min(0.998, max(0.002, mPara.y / aspect)))
        var repairedPts = pts
        repairedPts[c] = pPara
        let candidate = TestQuad(topLeft: repairedPts[0], topRight: repairedPts[1], bottomRight: repairedPts[2], bottomLeft: repairedPts[3])
        guard candidate.isStrictlyConvex, candidate.normalizedArea > quad.normalizedArea * 1.03 else { continue }
        let newMaxErr = candidate.metricInteriorAngles(aspectRatio: aspect).map { abs($0 - 90) }.max() ?? 90
        guard newMaxErr <= origMaxErr - 5.0 else { continue }

        if verifyPaperContinuation(quad: quad, occludedIndex: c, repairedPoint: pPara, in: cgImage) {
            return candidate
        }
    }
    return quad
}

func verifyPaperContinuation(quad: TestQuad, occludedIndex c: Int, repairedPoint pNew: CGPoint, in cgImage: CGImage) -> Bool {
    let bw = 180
    let bh = 240
    var buf = [UInt8](repeating: 0, count: bw * bh * 4)
    let ctx = CGContext(data: &buf, width: bw, height: bh, bitsPerComponent: 8, bytesPerRow: bw * 4, space: sRGBSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: bw, height: bh))

    func sample(_ norm: CGPoint) -> (r: CGFloat, g: CGFloat, b: CGFloat, luma: CGFloat, relChroma: CGFloat)? {
        guard norm.x >= 0.005, norm.x <= 0.995, norm.y >= 0.005, norm.y <= 0.995 else { return nil }
        let x = min(bw - 1, max(0, Int(norm.x * CGFloat(bw - 1))))
        let y = min(bh - 1, max(0, Int(norm.y * CGFloat(bh - 1))))
        let i = (y * bw + x) * 4
        let r = CGFloat(buf[i]) / 255.0, g = CGFloat(buf[i + 1]) / 255.0, b = CGFloat(buf[i + 2]) / 255.0
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let maxC = max(r, max(g, b)), minC = min(r, min(g, b))
        return (r, g, b, luma, (maxC - minC) / max(0.08, maxC))
    }

    let pts = quad.points
    let o = (c + 2) % 4, a = (c + 3) % 4, b = (c + 1) % 4

    var interior: [CGFloat] = []
    for iu in 0..<6 {
        let u = 0.22 + CGFloat(iu) * (0.56 / 5.0)
        for iv in 0..<6 {
            let v = 0.22 + CGFloat(iv) * (0.56 / 5.0)
            let tx = pts[0].x + (pts[1].x - pts[0].x) * u, ty = pts[0].y + (pts[1].y - pts[0].y) * u
            let bx = pts[3].x + (pts[2].x - pts[3].x) * u, by = pts[3].y + (pts[2].y - pts[3].y) * u
            if let px = sample(CGPoint(x: tx + (bx - tx) * v, y: ty + (by - ty) * v)), px.relChroma <= 0.28 {
                interior.append(px.luma)
            }
        }
    }
    interior.sort()
    guard !interior.isEmpty else { return false }
    let lPaper = interior[min(interior.count - 1, Int(Double(interior.count) * 0.75))]

    let center = CGPoint(x: (pts[0].x + pts[1].x + pts[2].x + pts[3].x) * 0.25, y: (pts[0].y + pts[1].y + pts[2].y + pts[3].y) * 0.25)
    var bgSamples: [CGFloat] = []
    for edge in [(pts[o], pts[a]), (pts[o], pts[b])] {
        let dx = edge.1.x - edge.0.x, dy = edge.1.y - edge.0.y, len = max(0.01, hypot(dx, dy))
        var nx = -dy / len, ny = dx / len
        let mid = CGPoint(x: (edge.0.x + edge.1.x) * 0.5, y: (edge.0.y + edge.1.y) * 0.5)
        if (mid.x - center.x) * nx + (mid.y - center.y) * ny < 0 { nx = -nx; ny = -ny }
        for step in 1...6 {
            let t = CGFloat(step) / 7.0
            if let px = sample(CGPoint(x: edge.0.x + dx * t + nx * 0.035, y: edge.0.y + dy * t + ny * 0.035)) {
                bgSamples.append(px.luma)
            }
        }
    }
    bgSamples.sort()
    let lBg: CGFloat = bgSamples.isEmpty ? lPaper * 0.42 : bgSamples[bgSamples.count / 2]
    let hasClearContrast = (lPaper - lBg) >= 0.10
    let paperThreshold = hasClearContrast ? max(0.58 * lPaper, (lPaper + lBg) * 0.50) : (0.65 * lPaper)

    func isInsideQuad(_ p: CGPoint) -> Bool {
        var sign: CGFloat = 0
        for i in 0..<4 {
            let u = pts[i], v = pts[(i + 1) % 4]
            let cross = (v.x - u.x) * (p.y - u.y) - (v.y - u.y) * (p.x - u.x)
            if abs(cross) < 1e-6 { continue }
            let s: CGFloat = cross > 0 ? 1 : -1
            if sign == 0 { sign = s }
            else if s != sign { return false }
        }
        return sign != 0
    }

    var paperHits = 0, occluderHits = 0, total = 0
    for (v0, v1, v2) in [(pts[a], pts[c], pNew), (pts[b], pts[c], pNew)] {
        let triArea = abs((v1.x - v0.x) * (v2.y - v0.y) - (v2.x - v0.x) * (v1.y - v0.y)) * 0.5
        guard triArea >= 0.0015 else { continue }
        for isIdx in 1...9 {
            let s = CGFloat(isIdx) / 10.0
            for itIdx in 1...9 {
                let t = CGFloat(itIdx) / 10.0
                guard s + t <= 0.94 else { continue }
                let p = CGPoint(x: v0.x + s * (v1.x - v0.x) + t * (v2.x - v0.x), y: v0.y + s * (v1.y - v0.y) + t * (v2.y - v0.y))
                guard !isInsideQuad(p), let px = sample(p) else { continue }
                total += 1
                if px.relChroma <= 0.28 && px.luma >= paperThreshold { paperHits += 1 }
                else if px.luma < 0.56 * lPaper || (px.r > px.g && px.g > px.b && (px.r - px.b) / max(0.08, px.r) >= 0.20) { occluderHits += 1 }
            }
        }
    }
    guard total >= 12 else { return false }
    let pf = CGFloat(paperHits) / CGFloat(total)
    let of = CGFloat(occluderHits) / CGFloat(total)
    return hasClearContrast ? (pf >= 0.22) : (pf >= 0.22 && of >= 0.12)
}

func renderSyntheticScene(width: Int, height: Int, paperQuad: TestQuad, addFingers: Bool) -> CGImage {
    var buf = [UInt8](repeating: 0, count: width * height * 4)
    let ctx = CGContext(data: &buf, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: sRGBSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // Dark desk background
    ctx.setFillColor(CGColor(colorSpace: sRGBSpace, components: [0.22, 0.20, 0.19, 1.0])!)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // White paper polygon (convert top-left-origin -> CGContext bottom-left-origin)
    func cgPt(_ n: CGPoint) -> CGPoint { CGPoint(x: n.x * CGFloat(width), y: (1.0 - n.y) * CGFloat(height)) }
    ctx.setFillColor(CGColor(colorSpace: sRGBSpace, components: [0.76, 0.75, 0.73, 1.0])!)
    ctx.beginPath()
    ctx.move(to: cgPt(paperQuad.topLeft))
    ctx.addLine(to: cgPt(paperQuad.topRight))
    ctx.addLine(to: cgPt(paperQuad.bottomRight))
    ctx.addLine(to: cgPt(paperQuad.bottomLeft))
    ctx.closePath()
    ctx.fillPath()

    if addFingers {
        // Draw 3 shadowed fingers holding the bottom edge (exact Coteccons positions!)
        ctx.setFillColor(CGColor(colorSpace: sRGBSpace, components: [0.37, 0.28, 0.22, 1.0])!)
        for fx in [0.33, 0.56, 0.74] as [CGFloat] {
            let rx = fx * CGFloat(width)
            let rw = 0.085 * CGFloat(width)
            let rh = 0.19 * CGFloat(height)
            ctx.fill(CGRect(x: rx - rw * 0.5, y: 0, width: rw, height: rh))
        }
    }
    return ctx.makeImage()!
}

// MARK: - Execute All 12 Assertions

let W = 1600
let H = 1200
let src = makeTestDocumentCGImage(width: W, height: H)
let out = runCamScannerEnhance(cgImage: src)

var buf = [UInt8](repeating: 0, count: W * H * 4)
let ctx = CGContext(
    data: &buf,
    width: W,
    height: H,
    bitsPerComponent: 8,
    bytesPerRow: W * 4,
    space: sRGBSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
)!
ctx.draw(out, in: CGRect(x: 0, y: 0, width: W, height: H))

func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
    let i = (y * W + x) * 4
    return (Int(buf[i]), Int(buf[i + 1]), Int(buf[i + 2]))
}

let shadowInterior = rgb(100, 400)
let shadowEdge     = rgb(788, 400)
let brightPaper    = rgb(1200, 400)
let blackText      = rgb(244, 400)
let dottedLine     = rgb(300, 400)
let bluePen        = rgb(363, 400)
let redStamp       = rgb(485, 400)
let shadowedFinger = rgb(250, 1020)
let brightFinger   = rgb(1190, 1020)

print("Apple CoreImage REAL Dual-Scale sRGB Verification Results:")
print("  1. Shadow interior (100,400):      RGB\(shadowInterior)")
print("  2. 12px from shadow edge (788):    RGB\(shadowEdge)")
print("  3. Bright paper (1200,400):        RGB\(brightPaper)")
print("  4. Black text in shadow (244):     RGB\(blackText)")
print("  5. Faint dotted line (300,400):    RGB\(dottedLine)")
print("  6. Blue pen in shadow (363):       RGB\(bluePen)")
print("  7. Red stamp in shadow (485):      RGB\(redStamp)")
print("  8. Shadowed finger (250,1020):     RGB\(shadowedFinger)")
print("  9. Bright finger (1190,1020):      RGB\(brightFinger)")

var failed = false
func check(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        failed = true
    }
}

check(shadowInterior.0 >= 245 && shadowInterior.1 >= 245 && shadowInterior.2 >= 245,
      "Shadow interior not pure white: \(shadowInterior)")
check(shadowEdge.0 >= 240 && shadowEdge.1 >= 240 && shadowEdge.2 >= 240,
      "Shadow edge has dark/yellow halo: \(shadowEdge)")
check(brightPaper.0 >= 248 && brightPaper.1 >= 248 && brightPaper.2 >= 248,
      "Bright paper not white: \(brightPaper)")
check(blackText.0 <= 65 && blackText.1 <= 65 && blackText.2 <= 65,
      "Black text too faded: \(blackText)")
check(dottedLine.0 <= 185 && dottedLine.1 <= 185 && dottedLine.2 <= 185,
      "Faint dotted line got bleached white: \(dottedLine)")
check(bluePen.2 >= 155 && bluePen.2 > bluePen.0 + 65,
      "Blue pen lost blue color: \(bluePen)")
check(redStamp.0 >= 185 && redStamp.0 > redStamp.1 + 100,
      "Red stamp lost red color: \(redStamp)")
check(shadowedFinger.0 >= 165 && shadowedFinger.0 > shadowedFinger.1 + 22 && shadowedFinger.1 > shadowedFinger.2 + 8 && shadowedFinger.2 <= 170,
      "Shadowed finger bleached white or failed relight: \(shadowedFinger)")
check(brightFinger.0 >= 160 && brightFinger.0 > brightFinger.1 + 35 && brightFinger.1 > brightFinger.2 + 12 && brightFinger.2 <= 140,
      "Bright finger bleached white or distorted: \(brightFinger)")

// 10. Real Coteccons finger-occluded quad MUST repair BR from (0.921, 0.788) down to ~(0.949, 0.933)
let trueCoteccons = TestQuad(
    topLeft: CGPoint(x: 0.1093, y: 0.0709),
    topRight: CGPoint(x: 0.9617, y: 0.0258),
    bottomRight: CGPoint(x: 0.9520, y: 0.9500),
    bottomLeft: CGPoint(x: 0.0965, y: 0.9781)
)
let visionCoteccons = TestQuad(
    topLeft: CGPoint(x: 0.1093, y: 0.0709),
    topRight: CGPoint(x: 0.9617, y: 0.0258),
    bottomRight: CGPoint(x: 0.9207, y: 0.7881),
    bottomLeft: CGPoint(x: 0.0965, y: 0.9781)
)
let cotecconsScene = renderSyntheticScene(width: 600, height: 800, paperQuad: trueCoteccons, addFingers: true)
let repairedCoteccons = repairOccludedCorner(visionCoteccons, in: cotecconsScene)
print(String(format: " 10. Coteccons occluded BR: (%.3f, %.3f) -> REPAIRED (%.3f, %.3f)",
             visionCoteccons.bottomRight.x, visionCoteccons.bottomRight.y,
             repairedCoteccons.bottomRight.x, repairedCoteccons.bottomRight.y))
check(repairedCoteccons.bottomRight.x >= 0.93 && repairedCoteccons.bottomRight.x <= 0.97 &&
      repairedCoteccons.bottomRight.y >= 0.91 && repairedCoteccons.bottomRight.y <= 0.96,
      "Coteccons BR did not repair accurately: \(repairedCoteccons.bottomRight)")

// 11. Real 3D oblique perspective (-30 pitch, -30 yaw) on dark desk MUST NOT be altered!
let obliqueQuad = TestQuad(
    topLeft: CGPoint(x: 0.16, y: 0.18),
    topRight: CGPoint(x: 0.78, y: 0.14),
    bottomRight: CGPoint(x: 0.76, y: 0.74),
    bottomLeft: CGPoint(x: 0.08, y: 0.90)
)
let obliqueScene = renderSyntheticScene(width: 600, height: 800, paperQuad: obliqueQuad, addFingers: false)
let obliqueOut = repairOccludedCorner(obliqueQuad, in: obliqueScene)
print(" 11. Real 3D oblique quad preserved: \(obliqueOut == obliqueQuad)")
check(obliqueOut == obliqueQuad, "False positive! Real 3D oblique perspective quad was altered!")

// 12. Real 3D symmetric trapezoid MUST NOT be altered!
let trapQuad = TestQuad(
    topLeft: CGPoint(x: 0.18, y: 0.12),
    topRight: CGPoint(x: 0.82, y: 0.12),
    bottomRight: CGPoint(x: 0.94, y: 0.90),
    bottomLeft: CGPoint(x: 0.06, y: 0.90)
)
let trapScene = renderSyntheticScene(width: 600, height: 800, paperQuad: trapQuad, addFingers: false)
let trapOut = refineDetectedQuad(trapQuad, in: trapScene)
print(" 12. Real 3D symmetric trapezoid preserved: \(trapOut == trapQuad)")
check(trapOut == trapQuad, "False positive! Real 3D trapezoid was altered!")

// 13. Full Coteccons inner-table + finger-occluded recovery:
// White paper fills x=[0.00..0.98], y=[0.00..1.00] (only narrow dark right strip + tiny top-center wedge + 3 bottom fingers),
// while Apple Vision locked onto the inner printed table border at x=0.105, y=0.069 AND indented BR to y=0.788!
func renderInnerTableCotecconsScene(width: Int, height: Int) -> CGImage {
    var buf = [UInt8](repeating: 0, count: width * height * 4)
    let c = CGContext(data: &buf, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: sRGBSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // Dark desk background
    c.setFillColor(CGColor(colorSpace: sRGBSpace, components: [0.18, 0.18, 0.17, 1.0])!)
    c.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // White paper covering x=[0..0.98], y=[0..1.00] (slightly shadowed on left like real photo)
    c.setFillColor(CGColor(colorSpace: sRGBSpace, components: [0.64, 0.63, 0.61, 1.0])!)
    c.fill(CGRect(x: 0, y: 0, width: CGFloat(width) * 0.98, height: CGFloat(height)))
    // Tiny dark wedge at top-center x=[0.44..0.78], top 3%
    c.setFillColor(CGColor(colorSpace: sRGBSpace, components: [0.05, 0.05, 0.05, 1.0])!)
    c.fill(CGRect(x: CGFloat(width) * 0.44, y: CGFloat(height) * 0.965, width: CGFloat(width) * 0.34, height: CGFloat(height) * 0.035))
    // Thin inner black table border at x=0.105, top y=0.069
    c.setStrokeColor(CGColor(colorSpace: sRGBSpace, components: [0.10, 0.10, 0.10, 1.0])!)
    c.setLineWidth(2.0)
    c.stroke(CGRect(x: CGFloat(width) * 0.105, y: CGFloat(height) * 0.03, width: CGFloat(width) * 0.84, height: CGFloat(height) * 0.90))
    // 3 shadowed fingers holding bottom edge
    c.setFillColor(CGColor(colorSpace: sRGBSpace, components: [0.37, 0.28, 0.22, 1.0])!)
    for fx in [0.31, 0.56, 0.74] as [CGFloat] {
        let rx = fx * CGFloat(width), rw = 0.08 * CGFloat(width), rh = 0.18 * CGFloat(height)
        c.fill(CGRect(x: rx - rw * 0.5, y: 0, width: rw, height: rh))
    }
    return c.makeImage()!
}
let innerTableScene = renderInnerTableCotecconsScene(width: 600, height: 800)
let innerVisionQuad = TestQuad(
    topLeft: CGPoint(x: 0.1087, y: 0.0689),
    topRight: CGPoint(x: 0.9796, y: 0.0207),
    bottomRight: CGPoint(x: 0.9350, y: 0.7881),
    bottomLeft: CGPoint(x: 0.0932, y: 0.9950)
)
let refinedCoteccons = refineDetectedQuad(innerVisionQuad, in: innerTableScene)
print(String(format: " 13. Full Coteccons margin+finger recovery: TL(%.3f,%.3f) TR(%.3f,%.3f) BR(%.3f,%.3f) BL(%.3f,%.3f)",
             refinedCoteccons.topLeft.x, refinedCoteccons.topLeft.y,
             refinedCoteccons.topRight.x, refinedCoteccons.topRight.y,
             refinedCoteccons.bottomRight.x, refinedCoteccons.bottomRight.y,
             refinedCoteccons.bottomLeft.x, refinedCoteccons.bottomLeft.y))
check(refinedCoteccons.topLeft.x <= 0.02 && refinedCoteccons.topLeft.y <= 0.055 &&
      refinedCoteccons.bottomLeft.x <= 0.02 && refinedCoteccons.bottomLeft.y >= 0.98 &&
      refinedCoteccons.topRight.x >= 0.96 && refinedCoteccons.topRight.x <= 0.99 &&
      refinedCoteccons.bottomRight.x >= 0.96 && refinedCoteccons.bottomRight.y >= 0.96,
      "Failed to recover outer margins + occluded bottom-right corner: \(refinedCoteccons)")

// 14 & 15. Light-grey desk & warm cream desk MUST NOT falsely expand!
func renderFlatDeskScene(bg: [CGFloat], paper: [CGFloat]) -> CGImage {
    let w = 480, h = 600
    var b = [UInt8](repeating: 0, count: w * h * 4)
    let c = CGContext(data: &b, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: sRGBSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.setFillColor(CGColor(colorSpace: sRGBSpace, components: bg)!)
    c.fill(CGRect(x: 0, y: 0, width: w, height: h))
    c.setFillColor(CGColor(colorSpace: sRGBSpace, components: paper)!)
    c.fill(CGRect(x: CGFloat(w) * 0.15, y: CGFloat(h) * 0.15, width: CGFloat(w) * 0.70, height: CGFloat(h) * 0.70))
    return c.makeImage()!
}
let boxQuad = TestQuad(topLeft: CGPoint(x: 0.15, y: 0.15), topRight: CGPoint(x: 0.85, y: 0.15), bottomRight: CGPoint(x: 0.85, y: 0.85), bottomLeft: CGPoint(x: 0.15, y: 0.85))
let lightGreyScene = renderFlatDeskScene(bg: [196.0 / 255.0, 195.0 / 255.0, 193.0 / 255.0, 1.0], paper: [225.0 / 255.0, 224.0 / 255.0, 222.0 / 255.0, 1.0])
let lightGreyOut = refineDetectedQuad(boxQuad, in: lightGreyScene)
print(" 14. Light-grey desk preserved: \(lightGreyOut == boxQuad)")
check(lightGreyOut == boxQuad, "False expansion onto light-grey desk: \(lightGreyOut)")

let creamScene = renderFlatDeskScene(bg: [230.0 / 255.0, 214.0 / 255.0, 192.0 / 255.0, 1.0], paper: [225.0 / 255.0, 224.0 / 255.0, 222.0 / 255.0, 1.0])
let creamOut = refineDetectedQuad(boxQuad, in: creamScene)
print(" 15. Warm cream desk preserved: \(creamOut == boxQuad)")
check(creamOut == boxQuad, "False expansion onto warm cream desk: \(creamOut)")

// 16..19. REAL Apple Vision VNDetectDocumentSegmentationRequest on ALL 4 REAL Coteccons pages!
func orderedQuad(from rawPoints: [CGPoint]) -> TestQuad {
    let clamped = rawPoints.map { CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y))) }
    let cx = clamped.reduce(0) { $0 + $1.x } / 4
    let cy = clamped.reduce(0) { $0 + $1.y } / 4
    let cyclic = clamped.sorted { atan2($0.y - cy, $0.x - cx) < atan2($1.y - cy, $1.x - cx) }
    var tlIdx = 0
    var best = CGFloat.greatestFiniteMagnitude
    for i in 0..<4 {
        let s = cyclic[i].x + cyclic[i].y
        if s < best { best = s; tlIdx = i }
    }
    return TestQuad(topLeft: cyclic[tlIdx], topRight: cyclic[(tlIdx + 1) % 4], bottomRight: cyclic[(tlIdx + 2) % 4], bottomLeft: cyclic[(tlIdx + 3) % 4])
}

func makeShadowLeveledCGImage(from cgImage: CGImage) -> CGImage? {
    let ci = CIImage(cgImage: cgImage)
    let extent = ci.extent
    let scale: CGFloat = 0.16
    let smallExtent = CGRect(x: 0, y: 0, width: max(8, floor(extent.width * scale)), height: max(8, floor(extent.height * scale)))
    let r = max(6.0, min(18.0, max(smallExtent.width, smallExtent.height) * 0.08))
    var bg = ci.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y)).transformed(by: CGAffineTransform(scaleX: scale, y: scale)).cropped(to: smallExtent)
    if let mMax = CIFilter(name: "CIMorphologyMaximum") { mMax.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey); mMax.setValue(r, forKey: kCIInputRadiusKey); if let out = mMax.outputImage { bg = out.cropped(to: smallExtent) } }
    if let mMin = CIFilter(name: "CIMorphologyMinimum") { mMin.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey); mMin.setValue(max(3.0, r * 0.5), forKey: kCIInputRadiusKey); if let out = mMin.outputImage { bg = out.cropped(to: smallExtent) } }
    if let blur = CIFilter(name: "CIGaussianBlur") { blur.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey); blur.setValue(2.5, forKey: kCIInputRadiusKey); if let out = blur.outputImage { bg = out.cropped(to: smallExtent) } }
    var bgFull = bg.clampedToExtent().transformed(by: CGAffineTransform(scaleX: extent.width / smallExtent.width, y: extent.height / smallExtent.height)).cropped(to: extent)
    if let clamp = CIFilter(name: "CIColorClamp") { clamp.setValue(bgFull, forKey: kCIInputImageKey); clamp.setValue(CIVector(x: 0.42, y: 0.42, z: 0.42, w: 1), forKey: "inputMinComponents"); clamp.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents"); if let out = clamp.outputImage { bgFull = out.cropped(to: extent) } }
    let div = CIFilter(name: "CIDivideBlendMode")!; div.setValue(ci, forKey: kCIInputBackgroundImageKey); div.setValue(bgFull, forKey: kCIInputImageKey)
    var outCI = div.outputImage!.cropped(to: extent)
    if let pc = CIFilter(name: "CIColorClamp") { pc.setValue(outCI, forKey: kCIInputImageKey); pc.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputMinComponents"); pc.setValue(CIVector(x: 1, y: 1, z: 1, w: 1), forKey: "inputMaxComponents"); if let out = pc.outputImage { outCI = out.cropped(to: extent) } }
    return ciContext.createCGImage(outCI, from: extent)
}

let fixtures: [(String, CGFloat, Bool)] = [
    ("scripts/fixtures/raw_page5.jpg", 0.996, false),
    ("scripts/fixtures/page3.jpg", 0.930, true),
    ("scripts/fixtures/page4.jpg", 0.985, true),
    ("scripts/fixtures/page5.jpg", 0.996, true)
]

for (idx, item) in fixtures.enumerated() {
    let url = URL(fileURLWithPath: item.0)
    guard FileManager.default.fileExists(atPath: url.path),
          let dp = CGDataProvider(url: url as CFURL),
          let cg = CGImage(jpegDataProviderSource: dp, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
        check(false, "Missing fixture \(item.0)")
        continue
    }
    let req = VNDetectDocumentSegmentationRequest()
    let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
    try? handler.perform([req])
    var bestObs = req.results?.first
    if (bestObs?.confidence ?? 0) < 0.93, let lvlCG = makeShadowLeveledCGImage(from: cg) {
        let req2 = VNDetectDocumentSegmentationRequest()
        let h2 = VNImageRequestHandler(cgImage: lvlCG, orientation: .up, options: [:])
        try? h2.perform([req2])
        if let obs2 = req2.results?.first, obs2.confidence >= max(0.82, (bestObs?.confidence ?? 0) + 0.04) {
            bestObs = obs2
        }
    }
    guard let obs = bestObs else {
        check(false, "Apple Vision detected NO document on \(item.0)")
        continue
    }
    let rawPts = [
        CGPoint(x: obs.topLeft.x, y: 1.0 - obs.topLeft.y),
        CGPoint(x: obs.topRight.x, y: 1.0 - obs.topRight.y),
        CGPoint(x: obs.bottomRight.x, y: 1.0 - obs.bottomRight.y),
        CGPoint(x: obs.bottomLeft.x, y: 1.0 - obs.bottomLeft.y)
    ]
    let rawQ = orderedQuad(from: rawPts)
    let refQ = refineDetectedQuad(rawQ, in: cg)
    print(String(format: " %d. REAL Vision [%@] conf=%.2f\n     RAW : TL(%.3f,%.3f) TR(%.3f,%.3f) BR(%.3f,%.3f) BL(%.3f,%.3f)\n     REF : TL(%.3f,%.3f) TR(%.3f,%.3f) BR(%.3f,%.3f) BL(%.3f,%.3f)",
                 16 + idx, item.0, obs.confidence,
                 rawQ.topLeft.x, rawQ.topLeft.y, rawQ.topRight.x, rawQ.topRight.y, rawQ.bottomRight.x, rawQ.bottomRight.y, rawQ.bottomLeft.x, rawQ.bottomLeft.y,
                 refQ.topLeft.x, refQ.topLeft.y, refQ.topRight.x, refQ.topRight.y, refQ.bottomRight.x, refQ.bottomRight.y, refQ.bottomLeft.x, refQ.bottomLeft.y))
    check(obs.confidence >= 0.80, "Low Vision confidence on \(item.0): \(obs.confidence)")
    check(refQ.topLeft.x <= 0.08 && refQ.bottomLeft.x <= 0.08, "Left margin eaten in on \(item.0): \(refQ)")
    check(refQ.bottomLeft.y >= 0.92 && refQ.bottomRight.y >= 0.90, "Bottom cut off on \(item.0): \(refQ)")
    check(refQ.topRight.x <= item.1 && refQ.bottomRight.x <= item.1, "Over-cropped second sheet on right of \(item.0) (max \(item.1)): \(refQ)")
    if item.2 {
        check(refQ.topLeft.y >= 0.018 && refQ.topRight.y >= 0.018, "Failed to trim top clipboard/wires on \(item.0): \(refQ)")
    }
}

if failed {
    exit(1)
}
print("ALL 19 APPLE COREIMAGE + REAL MULTI-PAGE VISION ASSERTIONS PASSED!")
