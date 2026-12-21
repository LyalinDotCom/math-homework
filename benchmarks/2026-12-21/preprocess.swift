import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let ctx = CIContext(options: [.useSoftwareRenderer: false])

func loadImage(_ path: String) -> CIImage {
    guard let img = CIImage(contentsOf: URL(fileURLWithPath: path)) else {
        fatalError("Failed to load \(path)")
    }
    return img
}

func saveJPEG(_ image: CIImage, to path: String, quality: CGFloat = 0.90) {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let cg = ctx.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: cs) else {
        fatalError("Failed to render \(path)")
    }
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(url, UTType.jpeg.identifier as CFString, 1, nil) else {
        fatalError("Failed to create dest \(path)")
    }
    CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(dest)
}

/// Normalize local illumination: ratio = clamp(gray / blur(gray, r=60), 0, 1).
/// Returns RGBA8 normalized luminance buffer [0..255] where white paper ~255, pencil ~90..235, printed ~15..95.
func normalizedLumaBuffer(_ img: CIImage) -> (width: Int, height: Int, luma: [UInt8]) {
    let extent = img.extent
    let w = Int(extent.width)
    let h = Int(extent.height)
    let gray = img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
    let clamped = gray.clampedToExtent()
    let bg = clamped.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 55.0]).cropped(to: extent)

    let cs = CGColorSpaceCreateDeviceGray()
    var gBuf = [UInt8](repeating: 255, count: w * h)
    var bBuf = [UInt8](repeating: 255, count: w * h)
    ctx.render(gray, toBitmap: &gBuf, rowBytes: w, bounds: extent, format: .L8, colorSpace: cs)
    ctx.render(bg, toBitmap: &bBuf, rowBytes: w, bounds: extent, format: .L8, colorSpace: cs)

    var out = [UInt8](repeating: 255, count: w * h)
    for i in 0..<(w * h) {
        let g = Float(gBuf[i])
        // Floor bg slightly so dark regions (like sticker edges or printed borders) don't blow out
        let b = max(Float(bBuf[i]), 120.0)
        // Slight shift: if g is darker than local bg, ratio < 1
        let ratio = min(1.0, max(0.0, g / b))
        // Blend with raw gray when background is very dark (e.g. thick black ink area)
        out[i] = UInt8(min(255.0, max(0.0, ratio * 255.0)))
    }
    return (w, h, out)
}

func makeCIImage(rgb: [UInt8], width: Int, height: Int) -> CIImage {
    let data = Data(rgb)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    return CIImage(bitmapData: data, bytesPerRow: width * 4, size: CGSize(width: width, height: height), format: .RGBA8, colorSpace: cs)
}

func clampByte(_ v: Float) -> UInt8 {
    UInt8(min(255.0, max(0.0, v.rounded())))
}

func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
    let t = min(1.0, max(0.0, (x - e0) / (e1 - e0)))
    return t * t * (3.0 - 2.0 * t)
}

func processFile(src: String, outDir: String, name: String, printStats: Bool = false) {
    let img = loadImage(src)
    let (w, h, luma) = normalizedLumaBuffer(img)
    let n = w * h

    if printStats {
        var hist = [Int](repeating: 0, count: 256)
        for v in luma { hist[Int(v)] += 1 }
        func pct(_ range: ClosedRange<Int>) -> Double {
            Double(range.reduce(0) { $0 + hist[$1] }) * 100.0 / Double(n)
        }
        print(String(format: "STATS %@ (%dx%d): <80=%.2f%% 80-140=%.2f%% 140-200=%.2f%% 200-230=%.2f%% 230-245=%.2f%% >245=%.2f%%",
                     name, w, h, pct(0...79), pct(80...139), pct(140...199), pct(200...229), pct(230...244), pct(245...255)))
    }

    // 1. contrast: background-normalized high-contrast grayscale (white paper clipped >= 238, pencil darkened, ghost erasures > 232 kept light)
    var contrastRGB = [UInt8](repeating: 255, count: n * 4)
    // 2. blue_pencil: printed ink (< 105) stays crisp black; pencil (105..232) pops in vivid cobalt blue; paper/faint ghost (>= 236) stays pure white
    var blueRGB = [UInt8](repeating: 255, count: n * 4)
    // 3. blueprint: inverted deep navy background; printed ink = bright white; pencil = vivid bright cyan/yellow
    var blueprintRGB = [UInt8](repeating: 255, count: n * 4)

    for i in 0..<n {
        let L = Float(luma[i]) / 255.0 // 0=black, 1=white
        let p = i * 4

        // --- 1. contrast ---
        // Map [0.18, 0.96] -> [0, 1], with gamma 3.2 to aggressively darken very faint pencil while keeping pure paper (>=0.96) white
        let cNorm = min(1.0, max(0.0, (L - 0.18) / (0.96 - 0.18)))
        let cVal = clampByte(powf(cNorm, 3.0) * 255.0)
        contrastRGB[p] = cVal; contrastRGB[p+1] = cVal; contrastRGB[p+2] = cVal; contrastRGB[p+3] = 255

        // --- 2. blue_pencil ---
        // Printed ink (< 0.30) -> crisp black; pencil (0.30..0.955) -> vivid cobalt blue with strong faint-stroke boost; paper (>= 0.958) -> white
        if L >= 0.958 {
            blueRGB[p] = 255; blueRGB[p+1] = 255; blueRGB[p+2] = 255; blueRGB[p+3] = 255
        } else if L <= 0.30 {
            let k = clampByte((L / 0.30) * 25.0)
            blueRGB[p] = k; blueRGB[p+1] = k; blueRGB[p+2] = k; blueRGB[p+3] = 255
        } else {
            let tInk = 1.0 - smoothstep(0.30, 0.45, L)
            let rawPen = min(1.0, max(0.0, (0.958 - L) / (0.958 - 0.45)))
            let tPen = powf(rawPen, 0.42)
            let pr: Float = 255.0 * (1.0 - tPen) + 0.0 * tPen
            let pg: Float = 255.0 * (1.0 - tPen) + 55.0 * tPen
            let pb: Float = 255.0 * (1.0 - tPen) + 240.0 * tPen
            blueRGB[p]   = clampByte(pr * (1.0 - tInk) + 12.0 * tInk)
            blueRGB[p+1] = clampByte(pg * (1.0 - tInk) + 12.0 * tInk)
            blueRGB[p+2] = clampByte(pb * (1.0 - tInk) + 18.0 * tInk)
            blueRGB[p+3] = 255
        }

        // --- 3. blueprint ---
        // Deep navy bg: (10, 22, 60), printed ink: bright white, pencil: bright yellow-gold with strong faint-stroke boost
        if L >= 0.958 {
            blueprintRGB[p] = 10; blueprintRGB[p+1] = 22; blueprintRGB[p+2] = 60; blueprintRGB[p+3] = 255
        } else if L <= 0.30 {
            blueprintRGB[p] = 248; blueprintRGB[p+1] = 250; blueprintRGB[p+2] = 255; blueprintRGB[p+3] = 255
        } else {
            let tInk = 1.0 - smoothstep(0.30, 0.45, L)
            let rawPen = min(1.0, max(0.0, (0.958 - L) / (0.958 - 0.45)))
            let tPen = powf(rawPen, 0.42)
            let pr: Float = 10.0 * (1.0 - tPen) + 255.0 * tPen
            let pg: Float = 22.0 * (1.0 - tPen) + 232.0 * tPen
            let pb: Float = 60.0 * (1.0 - tPen) + 45.0 * tPen
            blueprintRGB[p]   = clampByte(pr * (1.0 - tInk) + 248.0 * tInk)
            blueprintRGB[p+1] = clampByte(pg * (1.0 - tInk) + 250.0 * tInk)
            blueprintRGB[p+2] = clampByte(pb * (1.0 - tInk) + 255.0 * tInk)
            blueprintRGB[p+3] = 255
        }
    }

    let cImg = makeCIImage(rgb: contrastRGB, width: w, height: h)
        .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 1.5, kCIInputIntensityKey: 0.45])
        .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    let bImg = makeCIImage(rgb: blueRGB, width: w, height: h)
        .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 1.2, kCIInputIntensityKey: 0.35])
        .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    let bpImg = makeCIImage(rgb: blueprintRGB, width: w, height: h)
        .applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 1.2, kCIInputIntensityKey: 0.35])
        .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))

    saveJPEG(cImg, to: "\(outDir)/\(name)__contrast.jpg")
    saveJPEG(bImg, to: "\(outDir)/\(name)__blue_pencil.jpg")
    saveJPEG(bpImg, to: "\(outDir)/\(name)__blueprint.jpg")
}

let args = CommandLine.arguments
let gtPath = args[1]
let backupRoot = args[2]
let outDir = args[3]
try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

struct GT: Decodable {
    struct Page: Decodable { let id: String; let rel: String }
    let pages: [Page]
}
let gt = try JSONDecoder().decode(GT.self, from: Data(contentsOf: URL(fileURLWithPath: gtPath)))
for pg in gt.pages {
    let src = "\(backupRoot)/\(pg.rel).jpg"
    processFile(src: src, outDir: outDir, name: pg.id, printStats: ["B43b", "B45a", "B178a", "B93a"].contains(pg.id))
    print("processed \(pg.id)")
}
