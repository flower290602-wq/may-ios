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
    // 6px blue ballpoint pen inside shadow
    fill(x0: 360, y0: 200, x1: 366, y1: 600, r: 28, g: 46, b: 105)
    // 10px red construction stamp inside shadow
    fill(x0: 480, y0: 300, x1: 490, y1: 500, r: 115, g: 28, b: 25)
    // 260px wide skin-tone finger spanning across the bottom shadow edge
    fill(x0: 660, y0: 760, x1: 920, y1: height, r: 190, g: 125, b: 92)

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
    let originalCI = CIImage(cgImage: cgImage)
    var ci = originalCI
    let extent = ci.extent
    let scale: CGFloat = 0.35
    let smallExtent = CGRect(
        x: 0,
        y: 0,
        width: max(8, floor(extent.width * scale)),
        height: max(8, floor(extent.height * scale))
    )
    let smallLongEdge = max(smallExtent.width, smallExtent.height)
    let morphRadius = max(3.5, min(10.0, smallLongEdge * 0.0110))

    var bg = ci
        .transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        .cropped(to: smallExtent)

    if let morphMax = CIFilter(name: "CIMorphologyMaximum") {
        morphMax.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
        morphMax.setValue(morphRadius, forKey: kCIInputRadiusKey)
        if let out = morphMax.outputImage { bg = out.cropped(to: smallExtent) }
    }
    if let morphMin = CIFilter(name: "CIMorphologyMinimum") {
        morphMin.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
        morphMin.setValue(morphRadius, forKey: kCIInputRadiusKey)
        if let out = morphMin.outputImage { bg = out.cropped(to: smallExtent) }
    }
    if let blur = CIFilter(name: "CIGaussianBlur") {
        blur.setValue(bg.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(1.5, forKey: kCIInputRadiusKey)
        if let out = blur.outputImage { bg = out.cropped(to: smallExtent) }
    }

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
        if let out = clamp.outputImage { bgSafe = out.cropped(to: extent) }
    }

    let divide = CIFilter(name: "CIDivideBlendMode")!
    divide.setValue(ci, forKey: kCIInputBackgroundImageKey)
    divide.setValue(bgSafe, forKey: kCIInputImageKey)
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
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.25, y: 0.12)), forKey: "inputPoint1")
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.58, y: 0.55)), forKey: "inputPoint2")
    curve.setValue(CIVector(cgPoint: CGPoint(x: 0.88, y: 0.995)), forKey: "inputPoint3")
    curve.setValue(CIVector(cgPoint: CGPoint(x: 1.00, y: 1.00)), forKey: "inputPoint4")
    ci = curve.outputImage!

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

    if let mask = fullChromaMask, let preserve = CIFilter(name: "CIBlendWithMask") {
        preserve.setValue(ci, forKey: kCIInputBackgroundImageKey)
        preserve.setValue(originalCI, forKey: kCIInputImageKey)
        preserve.setValue(mask, forKey: kCIInputMaskImageKey)
        if let out = preserve.outputImage {
            ci = out.cropped(to: extent)
        }
    }

    return ciContext.createCGImage(ci, from: extent)!
}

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
let shadowEdge     = rgb(788, 400) // 12px inside sharp shadow border!
let brightPaper    = rgb(1200, 400)
let blackText      = rgb(244, 400)
let bluePen        = rgb(363, 400)
let redStamp       = rgb(485, 400)
let fingerCenter   = rgb(790, 960)

print("Apple CoreImage REAL sRGB Verification Results:")
print("  Shadow interior (100,400):    RGB\(shadowInterior)")
print("  12px from shadow edge (788):  RGB\(shadowEdge)")
print("  Bright paper (1200,400):      RGB\(brightPaper)")
print("  Black text in shadow (244):   RGB\(blackText)")
print("  Blue pen in shadow (363):     RGB\(bluePen)")
print("  Red stamp in shadow (485):    RGB\(redStamp)")
print("  Finger center (790,960):      RGB\(fingerCenter)")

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
check(brightPaper.0 >= 250 && brightPaper.1 >= 250 && brightPaper.2 >= 250,
      "Bright paper not white: \(brightPaper)")
check(blackText.0 <= 65 && blackText.1 <= 65 && blackText.2 <= 65,
      "Black text too faded: \(blackText)")
check(bluePen.2 >= 160 && bluePen.2 > bluePen.0 + 70,
      "Blue pen lost blue color: \(bluePen)")
check(redStamp.0 >= 190 && redStamp.0 > redStamp.1 + 110,
      "Red stamp lost red color: \(redStamp)")
check(fingerCenter.0 >= 150 && fingerCenter.1 <= 170 && fingerCenter.2 <= 135,
      "Finger bleached white or distorted: \(fingerCenter)")

if failed {
    exit(1)
}
print("ALL 7 APPLE COREIMAGE PIXEL ASSERTIONS PASSED!")
