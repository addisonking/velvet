import Accelerate
import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Metal
import SwiftUI

struct Palette: Equatable, Sendable {
    var average: Color
    var light: Color
    var dark: Color
    /// near-white with a hint of the artwork, for the lock screen clock
    var tint: Color

    static let fallback = Palette(average: Color(white: 0.3), light: Color(white: 0.92), dark: Color(white: 0.12), tint: Color(white: 0.97))
}

/// off-main-thread decoded artwork with cached CGImage and dimensions
final class DecodedArtwork: @unchecked Sendable {
    let image: NSImage
    let cgImage: CGImage
    let pixelWidth: Int
    let pixelHeight: Int

    init(cgImage: CGImage) {
        self.cgImage = cgImage
        self.pixelWidth = cgImage.width
        self.pixelHeight = cgImage.height
        self.image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

enum ArtworkProcessing {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])
    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let cgLock = NSLock()
    /// weak-key map avoids both ObjectIdentifier reuse bugs and strong retention of freed NSImages
    private static let cgCache = NSMapTable<NSImage, CGImage>.weakToStrongObjects()

    /// decodes image bytes off the main thread using ImageIO (no slow CPU Lanczos resample)
    static func decode(data: Data, maxPixelSize: Int = 0) -> DecodedArtwork? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: true]
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let decoded = DecodedArtwork(cgImage: cg)
        register(cg, for: decoded.image)
        return decoded
    }

    static func register(_ cg: CGImage, for image: NSImage) {
        cgLock.withLock { cgCache.setObject(cg, forKey: image) }
    }

    static func cgImage(_ image: NSImage) -> CGImage? {
        if let cached = cgLock.withLock({ cgCache.object(forKey: image) }) { return cached }

        // the biggest bitmap, not one sized to image.size (points), which drops pixels on 144dpi files
        let result: CGImage?
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).max(by: { $0.pixelsWide < $1.pixelsWide }),
           let cg = rep.cgImage {
            result = cg
        } else {
            var rect = CGRect(origin: .zero, size: image.size)
            result = image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        if let result { register(result, for: image) }
        return result
    }

    static func pixelWidth(_ image: NSImage) -> Int {
        cgImage(image)?.width ?? 0
    }

    /// fast 36x36px (18pt @ 2x) rounded thumbnail for the menu bar
    static func menuBarThumbnail(_ image: NSImage) -> NSImage? {
        guard let cg = cgImage(image) else { return nil }
        let px = 36
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4, space: srgbSpace, bitmapInfo: info) else { return nil }
        ctx.interpolationQuality = .medium
        let rect = CGRect(x: 0, y: 0, width: px, height: px)
        let path = CGPath(roundedRect: rect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(path)
        ctx.clip()
        ctx.draw(cg, in: rect)
        guard let out = ctx.makeImage() else { return nil }
        return NSImage(cgImage: out, size: NSSize(width: 18, height: 18))
    }

    /// fused single-pass colorField + palette on CPU + vImage SIMD (zero CoreImage / GPU sync)
    static func colorFieldAndPalette(_ image: NSImage) -> (field: CGImage?, palette: Palette) {
        guard let cg = cgImage(image) else { return (nil, .fallback) }
        return colorFieldAndPalette(cg)
    }

    static func colorFieldAndPalette(_ cg: CGImage) -> (field: CGImage?, palette: Palette) {
        let src = 60, n = 5, cell = src / n
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var srcBuf = [UInt8](repeating: 0, count: src * src * 4)
        let ok: Bool = srcBuf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: src, height: src,
                bitsPerComponent: 8, bytesPerRow: src * 4, space: srgbSpace, bitmapInfo: info
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: src, height: src))
            return true
        }
        guard ok else { return (nil, .fallback) }

        // single pass over 60x60: accumulate chroma-weighted 5x5 cells + unweighted global palette average
        var cellR = [Float](repeating: 0, count: n * n)
        var cellG = [Float](repeating: 0, count: n * n)
        var cellB = [Float](repeating: 0, count: n * n)
        var cellW = [Float](repeating: 0, count: n * n)
        var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0
        let inv255: Float = 1.0 / 255.0

        srcBuf.withUnsafeBufferPointer { px in
            for y in 0..<src {
                let cy = (y / cell) * n
                let row = y * src
                for x in 0..<src {
                    let i = (row + x) * 4
                    let pr = Float(px[i]) * inv255
                    let pg = Float(px[i + 1]) * inv255
                    let pb = Float(px[i + 2]) * inv255
                    sumR += pr; sumG += pg; sumB += pb

                    let hi = max(pr, max(pg, pb))
                    let lo = min(pr, min(pg, pb))
                    let chroma = hi - lo
                    let w = 0.03 + chroma * chroma
                    let ci = cy + (x / cell)
                    cellR[ci] += pr * w
                    cellG[ci] += pg * w
                    cellB[ci] += pb * w
                    cellW[ci] += w
                }
            }
        }

        let invPixels: Float = 1.0 / Float(src * src)
        let avgR = Double(sumR * invPixels), avgG = Double(sumG * invPixels), avgB = Double(sumB * invPixels)
        let palette = makePalette(r: avgR, g: avgG, b: avgB)

        // global chroma-weighted accent is simply the sum of the 25 cells
        var totR: Float = 0, totG: Float = 0, totB: Float = 0, totW: Float = 0
        for i in 0..<(n * n) {
            totR += cellR[i]; totG += cellG[i]; totB += cellB[i]; totW += cellW[i]
        }
        let invTotW = totW > 0 ? 1.0 / totW : 0
        let accR = totR * invTotW, accG = totG * invTotW, accB = totB * invTotW

        // convert 25 mixed cells to HSV in pure float math
        var hs = [Float](repeating: 0, count: n * n)
        var ss = [Float](repeating: 0, count: n * n)
        var vs = [Float](repeating: 0, count: n * n)
        var loV: Float = 1, hiV: Float = 0
        let mix: Float = 0.12

        for i in 0..<(n * n) {
            let iw = cellW[i] > 0 ? 1.0 / cellW[i] : 0
            let r = cellR[i] * iw + (accR - cellR[i] * iw) * mix
            let g = cellG[i] * iw + (accG - cellG[i] * iw) * mix
            let b = cellB[i] * iw + (accB - cellB[i] * iw) * mix
            let (h, s, v) = rgbToHSV(r, g, b)
            hs[i] = h; ss[i] = s; vs[i] = v
            if v < loV { loV = v }
            if v > hiV { hiV = v }
        }

        // stretch brightness + boost saturation -> 5x5 graded sRGB table
        var gridR = [Float](repeating: 0, count: n * n)
        var gridG = [Float](repeating: 0, count: n * n)
        var gridB = [Float](repeating: 0, count: n * n)
        let gain = min(0.56 / max(hiV - loV, 0.01), 3.0)
        for i in 0..<(n * n) {
            let v = 0.13 + min((vs[i] - loV) * gain, 0.6)
            let s = min(ss[i] * 1.6, 0.95)
            let (r, g, b) = hsvToRGB(hs[i], s, v)
            gridR[i] = r * 255.0
            gridG[i] = g * 255.0
            gridB[i] = b * 255.0
        }

        // bilinear upscale 5x5 -> 128x128 (matches CIImage samplingLinear + clampedToExtent)
        let side = 128
        var bufA = [UInt8](repeating: 255, count: side * side * 4)
        var bufB = [UInt8](repeating: 255, count: side * side * 4)
        let scale = Float(n) / Float(side)

        // precompute x indices and fractional weights
        var x0s = [Int](repeating: 0, count: side)
        var x1s = [Int](repeating: 0, count: side)
        var xfs = [Float](repeating: 0, count: side)
        for x in 0..<side {
            let fx = (Float(x) + 0.5) * scale - 0.5
            let clamped = min(max(fx, 0), Float(n - 1))
            let i0 = Int(clamped)
            x0s[x] = i0
            x1s[x] = min(i0 + 1, n - 1)
            xfs[x] = clamped - Float(i0)
        }

        bufA.withUnsafeMutableBufferPointer { dst in
            for y in 0..<side {
                let fy = (Float(y) + 0.5) * scale - 0.5
                let clampedY = min(max(fy, 0), Float(n - 1))
                let y0 = Int(clampedY)
                let y1 = min(y0 + 1, n - 1)
                let wy1 = clampedY - Float(y0)
                let wy0 = 1.0 - wy1
                let r0 = y0 * n, r1 = y1 * n
                let outRow = y * side * 4
                for x in 0..<side {
                    let x0 = x0s[x], x1 = x1s[x]
                    let wx1 = xfs[x], wx0 = 1.0 - wx1
                    let i00 = r0 + x0, i10 = r0 + x1, i01 = r1 + x0, i11 = r1 + x1
                    let w00 = wy0 * wx0, w10 = wy0 * wx1, w01 = wy1 * wx0, w11 = wy1 * wx1
                    let r = gridR[i00] * w00 + gridR[i10] * w10 + gridR[i01] * w01 + gridR[i11] * w11
                    let g = gridG[i00] * w00 + gridG[i10] * w10 + gridG[i01] * w01 + gridG[i11] * w11
                    let b = gridB[i00] * w00 + gridB[i10] * w10 + gridB[i01] * w01 + gridB[i11] * w11
                    let o = outRow + x * 4
                    dst[o] = UInt8(min(max(r, 0), 255))
                    dst[o + 1] = UInt8(min(max(g, 0), 255))
                    dst[o + 2] = UInt8(min(max(b, 0), 255))
                    dst[o + 3] = 255
                }
            }
        }

        // 3-pass box convolve via Accelerate SIMD == Gaussian blur (sigma ~10.5 at 128px == radius 20 at 256px)
        let kSize: UInt32 = 21
        let flags = vImage_Flags(kvImageEdgeExtend)
        var vErr: vImage_Error = kvImageNoError
        bufA.withUnsafeMutableBytes { ptrA in
            bufB.withUnsafeMutableBytes { ptrB in
                var vA = vImage_Buffer(data: ptrA.baseAddress!, height: vImagePixelCount(side), width: vImagePixelCount(side), rowBytes: side * 4)
                var vB = vImage_Buffer(data: ptrB.baseAddress!, height: vImagePixelCount(side), width: vImagePixelCount(side), rowBytes: side * 4)
                vErr = vImageBoxConvolve_ARGB8888(&vA, &vB, nil, 0, 0, kSize, kSize, nil, flags)
                if vErr == kvImageNoError { vErr = vImageBoxConvolve_ARGB8888(&vB, &vA, nil, 0, 0, kSize, kSize, nil, flags) }
                if vErr == kvImageNoError { vErr = vImageBoxConvolve_ARGB8888(&vA, &vB, nil, 0, 0, kSize, kSize, nil, flags) }
            }
        }
        guard vErr == kvImageNoError else { return (nil, palette) }

        let data = Data(bufB)
        guard let provider = CGDataProvider(data: data as CFData),
              let field = CGImage(
                  width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                  space: srgbSpace, bitmapInfo: CGBitmapInfo(rawValue: info),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return (nil, palette) }
        return (field, palette)
    }

    static func colorField(_ image: NSImage) -> CGImage? {
        colorFieldAndPalette(image).field
    }

    static func palette(_ image: NSImage) -> Palette {
        guard let cg = cgImage(image) else { return .fallback }
        let s = 16
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        var buf = [UInt8](repeating: 0, count: s * s * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: s, height: s,
                bitsPerComponent: 8, bytesPerRow: s * 4, space: srgbSpace, bitmapInfo: info
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: s, height: s))
            return true
        }
        guard ok else { return .fallback }
        var r = 0, g = 0, b = 0
        for i in stride(from: 0, to: buf.count, by: 4) {
            r += Int(buf[i]); g += Int(buf[i + 1]); b += Int(buf[i + 2])
        }
        let denom = Double(s * s * 255)
        return makePalette(r: Double(r) / denom, g: Double(g) / denom, b: Double(b) / denom)
    }

    private static func makePalette(r: Double, g: Double, b: Double) -> Palette {
        let lr = r * 0.38 + 0.62, lg = g * 0.38 + 0.62, lb = b * 0.38 + 0.62
        let dr = r * 0.45, dg = g * 0.45, db = b * 0.45
        let tr = r * 0.16 + 0.84, tg = g * 0.16 + 0.84, tb = b * 0.16 + 0.84
        return Palette(
            average: Color(.sRGB, red: r, green: g, blue: b, opacity: 1),
            light: Color(.sRGB, red: lr, green: lg, blue: lb, opacity: 1),
            dark: Color(.sRGB, red: dr, green: dg, blue: db, opacity: 1),
            tint: Color(.sRGB, red: tr, green: tg, blue: tb, opacity: 1)
        )
    }

    @inline(__always)
    private static func rgbToHSV(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        let mx = max(r, max(g, b))
        let mn = min(r, min(g, b))
        let d = mx - mn
        let s = mx > 0 ? d / mx : 0
        var h: Float = 0
        if d > 0 {
            if mx == r {
                h = ((g - b) / d).truncatingRemainder(dividingBy: 6)
                if h < 0 { h += 6 }
            } else if mx == g {
                h = (b - r) / d + 2
            } else {
                h = (r - g) / d + 4
            }
            h /= 6
        }
        return (h, s, mx)
    }

    @inline(__always)
    private static func hsvToRGB(_ h: Float, _ s: Float, _ v: Float) -> (Float, Float, Float) {
        if s <= 0 { return (v, v, v) }
        let hh = (h - floor(h)) * 6
        let sector = Int(hh)
        let f = hh - Float(sector)
        let p = v * (1 - s)
        let q = v * (1 - s * f)
        let t = v * (1 - s * (1 - f))
        switch sector {
        case 0: return (v, t, p)
        case 1: return (q, v, p)
        case 2: return (p, v, t)
        case 3: return (p, q, v)
        case 4: return (t, p, v)
        default: return (v, p, q)
        }
    }

    /// `pixelHeight` is the display's real backing height, so the result is shown 1:1 instead of
    /// getting stretched again on big or retina screens
    static func lockScreen(_ image: NSImage, aspect: CGFloat, pixelHeight: CGFloat) -> CGImage? {
        guard let cg = cgImage(image) else { return nil }
        if let fast = LockMetalRenderer.shared?.render(cg, aspect: aspect, pixelHeight: pixelHeight) {
            return fast
        }
        let composer = LockComposer.cached(aspect: aspect, pixelHeight: pixelHeight)
        return render(composer.compose(CIImage(cgImage: cg)), composer.bounds)
    }

    /// renders right now into plain memory. a deferred cgimage only runs core image when it's first
    /// drawn, which for the lock screen means mid-lock, where the tiled render can get cut off halfway
    private static func render(_ image: CIImage, _ rect: CGRect) -> CGImage? {
        context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: srgbSpace, deferred: false)
    }
}

/// Metal compute renderer for lock screen mirrored + per-pixel variable blurred artwork.
/// Uses zero-copy unified memory for both source CGImage and output CGImage, a GPU-downsampled
/// mipmap pyramid for the wings, and pooled intermediate textures.
final class LockMetalRenderer: @unchecked Sendable {
    static let shared: LockMetalRenderer? = LockMetalRenderer()

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let passDownsample: MTLComputePipelineState
    private let passV: MTLComputePipelineState
    private let passH: MTLComputePipelineState
    private let renderLock = NSLock()
    private var maskCache: [String: (buffer: MTLBuffer, wingZone: Int)] = [:]
    private var cachedTmp: (w: Int, h: Int, tex: MTLTexture)?
    private var cachedMip: MTLTexture?

    private struct Params {
        var outW: UInt32
        var outH: UInt32
        var srcW: UInt32
        var srcH: UInt32
        var srcStridePx: UInt32
        var srcByteOffset: UInt32
        var isBGRA: UInt32
        var mipSize: UInt32
        var side: Float
        var wing: Float
        var yOff: Float
        var radius: Float
        var cropMinX: Float
        var cropMinY: Float
        var cropSide: Float
        var maxMipLod: Float
        var maxTmpLod: Float
        var wingZone: UInt32
        var pad0: UInt32
        var pad1: UInt32
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        uint outW;
        uint outH;
        uint srcW;
        uint srcH;
        uint srcStridePx;
        uint srcByteOffset;
        uint isBGRA;
        uint mipSize;
        float side;
        float wing;
        float yOff;
        float radius;
        float cropMinX;
        float cropMinY;
        float cropSide;
        float maxMipLod;
        float maxTmpLod;
        uint wingZone;
        uint pad0;
        uint pad1;
    };

    constant constexpr sampler linClamp(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);

    inline half4 fetchSrcPx(device const uchar *base, uint x, uint y, constant Params &p) {
        uint idx = p.srcByteOffset + (y * p.srcStridePx + x) * 4u;
        uchar4 raw = uchar4(base[idx], base[idx + 1u], base[idx + 2u], base[idx + 3u]);
        if (p.isBGRA != 0u) {
            return half4(raw.z, raw.y, raw.x, 255) / 255.0h;
        }
        return half4(raw.x, raw.y, raw.z, 255) / 255.0h;
    }

    inline half4 sampleSrcBilinear(device const uchar *base, float sx, float sy, constant Params &p) {
        float x = clamp(sx - 0.5, 0.0, float(p.srcW - 1u));
        float y = clamp(sy - 0.5, 0.0, float(p.srcH - 1u));
        uint x0 = uint(x), y0 = uint(y);
        uint x1 = min(x0 + 1u, p.srcW - 1u);
        uint y1 = min(y0 + 1u, p.srcH - 1u);
        half fx = half(x - float(x0));
        half fy = half(y - float(y0));
        half4 c00 = fetchSrcPx(base, x0, y0, p);
        half4 c10 = fetchSrcPx(base, x1, y0, p);
        half4 c01 = fetchSrcPx(base, x0, y1, p);
        half4 c11 = fetchSrcPx(base, x1, y1, p);
        half4 top = mix(c00, c10, fx);
        half4 bot = mix(c01, c11, fx);
        return mix(top, bot, fy);
    }

    inline float mirrorCoord(float cx, float side) {
        if (cx < 0.0) return clamp(-cx, 0.0, side - 1.0);
        if (cx >= side) return clamp(2.0 * side - 1.0 - cx, 0.0, side - 1.0);
        return cx;
    }

    // Pass 0: downsample cropped center square into a compact mipSize x mipSize texture for blurred wings
    kernel void lock_downsample(
        device const uchar *src [[buffer(0)]],
        texture2d<half, access::write> mip0 [[texture(0)]],
        constant Params &p [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= p.mipSize || gid.y >= p.mipSize) return;
        float inv = p.cropSide / float(p.mipSize);
        float sx = p.cropMinX + (float(gid.x) + 0.5) * inv;
        float sy = p.cropMinY + (float(gid.y) + 0.5) * inv;
        half4 c = sampleSrcBilinear(src, sx, sy, p);
        c.a = 1.0h;
        mip0.write(c, gid);
    }

    // Pass 1: sharp center writes straight from zero-copy srcBuf to outTex; wings write vertically blurred to tmpTex
    kernel void lock_blur_v(
        device const uchar *src [[buffer(0)]],
        texture2d<half, access::sample> mip [[texture(0)]],
        texture2d<half, access::write> tmp [[texture(1)]],
        texture2d<half, access::write> out [[texture(2)]],
        device const float *mask [[buffer(1)]],
        constant Params &p [[buffer(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= p.outW || gid.y >= p.outH) return;
        float r = mask[gid.x] * p.radius;

        if (r <= 0.15) {
            float mx = mirrorCoord(float(gid.x) - p.wing, p.side);
            float my = clamp(float(gid.y) - p.yOff, 0.0, p.side - 1.0);
            float sx = p.cropMinX + (mx + 0.5) * (p.cropSide / p.side);
            float sy = p.cropMinY + (my + 0.5) * (p.cropSide / p.side);
            half4 c = sampleSrcBilinear(src, sx, sy, p);
            c.a = 1.0h;
            out.write(c, gid);
            uint margin = uint(ceil(p.radius)) + 4u;
            if (gid.x < p.wingZone + margin || gid.x + p.wingZone + margin >= p.outW) {
                tmp.write(c, gid);
            }
            return;
        }

        float mx = mirrorCoord(float(gid.x) - p.wing, p.side);
        float my = clamp(float(gid.y) - p.yOff, 0.0, p.side - 1.0);
        float u = (mx + 0.5) / p.side;
        float baseV = (my + 0.5) / p.side;

        float sigma = r * 0.82;
        float mipScale = float(p.mipSize) / p.side;
        float lod = clamp(log2(max(sigma * mipScale * 0.4, 1.0)), 0.0, p.maxMipLod);
        float stepV = (sigma * 0.50) / p.side;

        half4 acc = half4(0.0h);
        float wsum = 0.0;
        for (int k = -5; k <= 5; k++) {
            float off = float(k) * sigma * 0.50;
            float w = exp(-0.5 * (off * off) / (sigma * sigma));
            float v = clamp(baseV + float(k) * stepV, 0.5 / float(p.mipSize), 1.0 - 0.5 / float(p.mipSize));
            acc += mip.sample(linClamp, float2(u, v), level(lod)) * half(w);
            wsum += w;
        }
        half4 res = acc / half(wsum);
        res.a = 1.0h;
        tmp.write(res, gid);
    }

    // Pass 2: horizontal Gaussian ONLY on left + right wing zones (~36% of width)
    kernel void lock_blur_h(
        texture2d<half, access::sample> tmp [[texture(0)]],
        texture2d<half, access::write> out [[texture(1)]],
        device const float *mask [[buffer(0)]],
        constant Params &p [[buffer(1)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.y >= p.outH) return;
        uint x = gid.x < p.wingZone ? gid.x : (p.outW - p.wingZone + (gid.x - p.wingZone));
        if (x >= p.outW) return;

        float r = mask[x] * p.radius;
        if (r <= 0.15) return;

        float sigma = r * 0.82;
        float lod = clamp(log2(max(sigma * 0.35, 1.0)), 0.0, p.maxTmpLod);
        float stepU = (sigma * 0.50) / float(p.outW);
        float baseU = (float(x) + 0.5) / float(p.outW);
        float baseV = (float(gid.y) + 0.5) / float(p.outH);

        half4 acc = half4(0.0h);
        float wsum = 0.0;
        for (int k = -5; k <= 5; k++) {
            float off = float(k) * sigma * 0.50;
            float w = exp(-0.5 * (off * off) / (sigma * sigma));
            float u = clamp(baseU + float(k) * stepU, 0.5 / float(p.outW), 1.0 - 0.5 / float(p.outW));
            acc += tmp.sample(linClamp, float2(u, baseV), level(lod)) * half(w);
            wsum += w;
        }
        half4 res = acc / half(wsum);
        res.a = 1.0h;
        out.write(res, uint2(x, gid.y));
    }
    """

    private init?() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let q = dev.makeCommandQueue() else { return nil }
        let lib: MTLLibrary
        if let url = Bundle.main.url(forResource: "LockMetal", withExtension: "metallib"),
           let precompiled = try? dev.makeLibrary(URL: url) {
            lib = precompiled
        } else if let compiled = try? dev.makeLibrary(source: Self.shaderSource, options: nil) {
            lib = compiled
        } else {
            return nil
        }
        guard let fnD = lib.makeFunction(name: "lock_downsample"),
              let fnV = lib.makeFunction(name: "lock_blur_v"),
              let fnH = lib.makeFunction(name: "lock_blur_h") else { return nil }

        // persist compiled GPU machine code keyed by shader source hash; delete & rebuild if corrupt
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.velvet.app")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var sh: UInt64 = 14695981039346656037
        for b in Self.shaderSource.utf8 { sh ^= UInt64(b); sh &*= 1099511628211 }
        let archiveURL = dir.appendingPathComponent(String(format: "lock_metal_%016llx.metallib", sh))

        let archDesc = MTLBinaryArchiveDescriptor()
        let hadArchive = FileManager.default.fileExists(atPath: archiveURL.path)
        archDesc.url = hadArchive ? archiveURL : nil
        var archive = try? dev.makeBinaryArchive(descriptor: archDesc)
        var needsSerialize = !hadArchive
        if archive == nil && hadArchive {
            try? FileManager.default.removeItem(at: archiveURL)
            archDesc.url = nil
            archive = try? dev.makeBinaryArchive(descriptor: archDesc)
            needsSerialize = true
        }

        func makePipe(_ fn: MTLFunction) -> MTLComputePipelineState? {
            let desc = MTLComputePipelineDescriptor()
            desc.computeFunction = fn
            if let archive { desc.binaryArchives = [archive] }
            if let ps = try? dev.makeComputePipelineState(descriptor: desc, options: [], reflection: nil) {
                return ps
            }
            return try? dev.makeComputePipelineState(function: fn)
        }

        guard let pD = makePipe(fnD), let pV = makePipe(fnV), let pH = makePipe(fnH) else { return nil }
        if let archive, needsSerialize {
            for fn in [fnD, fnV, fnH] {
                let d = MTLComputePipelineDescriptor()
                d.computeFunction = fn
                try? archive.addComputePipelineFunctions(descriptor: d)
            }
            let tmpURL = dir.appendingPathComponent("lock_metal.tmp.\(UUID().uuidString)")
            if (try? archive.serialize(to: tmpURL)) != nil {
                _ = try? FileManager.default.replaceItemAt(archiveURL, withItemAt: tmpURL)
                try? FileManager.default.removeItem(at: tmpURL)
            }
        }
        self.device = dev
        self.queue = q
        self.passDownsample = pD
        self.passV = pV
        self.passH = pH
    }

    static func warmUp() {
        Task.detached(priority: .utility) { _ = LockMetalRenderer.shared }
    }

    private func maskBuffer(outW: Int, wing: CGFloat) -> (MTLBuffer, Int)? {
        let key = "\(outW)-\(Int(wing))"
        if let hit = maskCache[key] { return hit }

        let edge = Double(wing) / Double(outW)
        let inner = edge + 0.18
        let outer = edge
        var vals = [Float](repeating: 0, count: outW)
        var wingZone = 0
        if wing > 2 {
            for x in 0..<outW {
                let f = min(Double(x) / Double(outW), Double(outW - 1 - x) / Double(outW))
                let t = min(max((inner - f) / max(inner - outer, 0.001), 0), 1)
                let s = pow(t * t * t * (t * (t * 6 - 15) + 10), 1.7)
                vals[x] = Float(min(max(s, 0), 1))
                if x < outW / 2 && vals[x] > 0.001 { wingZone = x + 1 }
            }
        }
        guard let buf = device.makeBuffer(bytes: vals, length: outW * MemoryLayout<Float>.stride, options: .storageModeShared) else { return nil }
        maskCache[key] = (buf, wingZone)
        return (buf, wingZone)
    }

    /// wraps CGImage's backing pixel bytes zero-copy in an MTLBuffer when already 32-bpp sRGB RGBA/BGRA
    private func sourceBuffer(_ cg: CGImage) -> (buffer: MTLBuffer, stridePx: Int, byteOffset: Int, isBGRA: Bool, keepAlive: AnyObject?)? {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }

        let bpc = cg.bitsPerComponent
        let bpp = cg.bitsPerPixel
        let alpha = cg.alphaInfo
        let order = cg.bitmapInfo.intersection(.byteOrderMask)
        let csName = cg.colorSpace?.name
        let isSRGB = csName == nil || csName == CGColorSpace.sRGB || csName == CGColorSpace.genericRGBLinear
        var isBGRA: Bool?
        if isSRGB && bpc == 8 && bpp == 32 && cg.bytesPerRow % 4 == 0 {
            if order == .byteOrder32Little && (alpha == .premultipliedFirst || alpha == .noneSkipFirst) {
                isBGRA = true
            } else if (order == .byteOrderDefault || order == .byteOrder32Big) && (alpha == .premultipliedLast || alpha == .noneSkipLast) {
                isBGRA = false
            }
        }

        if let isBGRA, let cfData = cg.dataProvider?.data, let ptr = CFDataGetBytePtr(cfData) {
            let dataLen = CFDataGetLength(cfData)
            let needed = cg.bytesPerRow * h
            if dataLen >= needed {
                let pageSize = Int(getpagesize())
                let addr = UInt(bitPattern: ptr)
                let alignedAddr = addr & ~UInt(pageSize - 1)
                let offset = Int(addr - alignedAddr)
                let alignedLen = ((offset + needed + pageSize - 1) / pageSize) * pageSize
                if let alignedPtr = UnsafeMutableRawPointer(bitPattern: alignedAddr),
                   let buf = device.makeBuffer(bytesNoCopy: alignedPtr, length: alignedLen, options: .storageModeShared, deallocator: nil) {
                    return (buf, cg.bytesPerRow / 4, offset, isBGRA, cfData as AnyObject)
                }
                if let buf = device.makeBuffer(bytes: ptr, length: needed, options: .storageModeShared) {
                    return (buf, cg.bytesPerRow / 4, 0, isBGRA, nil)
                }
            }
        }

        // fallback for exotic formats (grayscale, 16-bpc, 24-bpp): draw once into shared MTLBuffer
        let bpr = w * 4
        guard let buf = device.makeBuffer(length: bpr * h, options: .storageModeShared),
              let ctx = CGContext(
                  data: buf.contents(), width: w, height: h,
                  bitsPerComponent: 8, bytesPerRow: bpr,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (buf, w, 0, false, nil)
    }

    private func reusableTmpTexture(outW: Int, outH: Int) -> MTLTexture? {
        if let c = cachedTmp, c.w == outW, c.h == outH { return c.tex }
        let levels = max(1, Int(floor(log2(Double(max(outW, outH))))) + 1)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: outW, height: outH, mipmapped: true)
        desc.mipmapLevelCount = levels
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        cachedTmp = (outW, outH, tex)
        return tex
    }

    private func reusableMipTexture() -> MTLTexture? {
        if let tex = cachedMip { return tex }
        let side = 1024
        let levels = Int(log2(Double(side))) + 1
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: side, height: side, mipmapped: true)
        desc.mipmapLevelCount = levels
        desc.usage = [.shaderRead, .shaderWrite]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        cachedMip = tex
        return tex
    }

    func render(_ cg: CGImage, aspect: CGFloat, pixelHeight: CGFloat) -> CGImage? {
        renderLock.lock()
        defer { renderLock.unlock() }

        let side = (min(max(pixelHeight, 1080), 3456) * 1.04).rounded()
        let outH = Int((side / 1.04).rounded())
        let outW = Int((CGFloat(outH) * max(aspect, 1.0)).rounded())
        let wing = ((CGFloat(outW) - side) / 2).rounded()
        let yOff = ((CGFloat(outH) - side) / 2).rounded()
        let radius = Float(CGFloat(outH) * 0.016)

        guard let src = sourceBuffer(cg),
              let (maskBuf, wingZone) = maskBuffer(outW: outW, wing: wing),
              let tmpTex = reusableTmpTexture(outW: outW, outH: outH),
              let mipTex = reusableMipTexture(),
              let cmdBuf = queue.makeCommandBuffer() else { return nil }

        // zero-copy output: linear RGBA8 texture backed by a shared MTLBuffer wrapped directly as CGImage
        let align = max(256, device.minimumLinearTextureAlignment(for: .rgba8Unorm))
        let outBpr = ((outW * 4 + align - 1) / align) * align
        let outByteCount = outBpr * outH
        guard let outBuf = device.makeBuffer(length: outByteCount, options: .storageModeShared) else { return nil }
        let outDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: outW, height: outH, mipmapped: false)
        outDesc.usage = [.shaderWrite]
        outDesc.storageMode = .shared
        guard let outTex = outBuf.makeTexture(descriptor: outDesc, offset: 0, bytesPerRow: outBpr) else { return nil }

        let srcW = cg.width, srcH = cg.height
        let cropSide = Float(min(srcW, srcH))
        let cropMinX = (Float(srcW) - cropSide) * 0.5
        let cropMinY = (Float(srcH) - cropSide) * 0.5
        var params = Params(
            outW: UInt32(outW), outH: UInt32(outH),
            srcW: UInt32(srcW), srcH: UInt32(srcH),
            srcStridePx: UInt32(src.stridePx),
            srcByteOffset: UInt32(src.byteOffset),
            isBGRA: src.isBGRA ? 1 : 0,
            mipSize: UInt32(mipTex.width),
            side: Float(side), wing: Float(wing), yOff: Float(yOff), radius: radius,
            cropMinX: cropMinX, cropMinY: cropMinY, cropSide: cropSide,
            maxMipLod: Float(max(0, mipTex.mipmapLevelCount - 1)),
            maxTmpLod: Float(max(0, tmpTex.mipmapLevelCount - 1)),
            wingZone: UInt32(wingZone), pad0: 0, pad1: 0
        )

        let tg = MTLSize(width: 16, height: 16, depth: 1)

        let completed = withExtendedLifetime(src) { () -> Bool in
            // 0. downsample cropped square to compact 1024x1024 + generate mipmaps (wings only)
            if wingZone > 0 {
                if let enc = cmdBuf.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(passDownsample)
                    enc.setBuffer(src.buffer, offset: 0, index: 0)
                    enc.setTexture(mipTex, index: 0)
                    enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
                    enc.dispatchThreads(MTLSize(width: mipTex.width, height: mipTex.height, depth: 1), threadsPerThreadgroup: tg)
                    enc.endEncoding()
                }
                if let blit = cmdBuf.makeBlitCommandEncoder() {
                    blit.generateMipmaps(for: mipTex)
                    blit.endEncoding()
                }
            }

            // 1. Pass 1: sharp center straight from zero-copy srcBuf to outTex; wings vertically blurred to tmpTex
            if let enc = cmdBuf.makeComputeCommandEncoder() {
                enc.setComputePipelineState(passV)
                enc.setBuffer(src.buffer, offset: 0, index: 0)
                enc.setTexture(mipTex, index: 0)
                enc.setTexture(tmpTex, index: 1)
                enc.setTexture(outTex, index: 2)
                enc.setBuffer(maskBuf, offset: 0, index: 1)
                enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 2)
                enc.dispatchThreads(MTLSize(width: outW, height: outH, depth: 1), threadsPerThreadgroup: tg)
                enc.endEncoding()
            }

            // 2. Pass 2: mipmap tmpTex + horizontal blur ONLY on wing columns
            if wingZone > 0 {
                if let blit = cmdBuf.makeBlitCommandEncoder() {
                    blit.generateMipmaps(for: tmpTex)
                    blit.endEncoding()
                }
                if let enc = cmdBuf.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(passH)
                    enc.setTexture(tmpTex, index: 0)
                    enc.setTexture(outTex, index: 1)
                    enc.setBuffer(maskBuf, offset: 0, index: 0)
                    enc.setBytes(&params, length: MemoryLayout<Params>.stride, index: 1)
                    enc.dispatchThreads(MTLSize(width: min(wingZone * 2, outW), height: outH, depth: 1), threadsPerThreadgroup: tg)
                    enc.endEncoding()
                }
            }

            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()
            return cmdBuf.status == .completed
        }
        guard completed else { return nil }

        // wrap shared MTLBuffer directly in CGDataProvider (zero memcpy!)
        let retained = Unmanaged.passRetained(outBuf as AnyObject).toOpaque()
        guard let provider = CGDataProvider(
            dataInfo: retained,
            data: outBuf.contents(),
            size: outByteCount,
            releaseData: { info, _, _ in
                if let info { Unmanaged<AnyObject>.fromOpaque(info).release() }
            }
        ) else {
            Unmanaged<AnyObject>.fromOpaque(retained).release()
            return nil
        }

        return CGImage(
            width: outW, height: outH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outBpr,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

/// finds a high resolution cover in the itunes catalog. browsers (youtube music)
/// usually publish small thumbnails, which look rough full screen.
enum ArtworkCatalog {
    final class Hit: Sendable {
        let image: NSImage
        let decoded: DecodedArtwork
        /// matched the album the player told us, so it's the same release and safe to swap in
        let albumMatched: Bool
        init(decoded: DecodedArtwork, albumMatched: Bool) {
            self.decoded = decoded
            self.image = decoded.image
            self.albumMatched = albumMatched
        }
    }

    /// the catalog entry for a song: its album id (shared with apple music) and cover
    final class Match: Sendable {
        let albumID: Int
        let artworkURL: URL?
        let albumMatched: Bool
        init(albumID: Int, artworkURL: URL?, albumMatched: Bool) {
            self.albumID = albumID; self.artworkURL = artworkURL; self.albumMatched = albumMatched
        }
    }

    private static let cache = NSCache<NSString, DecodedArtwork>()
    private static let matches = NSCache<NSString, Match>()
    private static let stateLock = NSLock()
    private static var matchInflight: [String: Task<Match?, Never>] = [:]
    private static var lookupInflight: [String: Task<DecodedArtwork?, Never>] = [:]
    private static var matchMisses = Set<String>()

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 64 * 1024 * 1024)
        cfg.timeoutIntervalForRequest = 8
        return URLSession(configuration: cfg)
    }()

    private static let diskFolder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.velvet.app").appendingPathComponent("artwork")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// choose the smallest Apple CDN size that still gives 1:1 sharpness on the user's displays
    @MainActor
    static func targetArtworkSide() -> Int {
        let maxSide = NSScreen.screens.map { $0.frame.height * $0.backingScaleFactor * 1.04 }.max() ?? 2000
        if maxSide <= 1400 { return 1400 }
        if maxSide <= 1600 { return 1600 }
        if maxSide <= 2000 { return 2000 }
        return 3000
    }

    private static func albumKey(artist: String, album: String) -> String? {
        let ca = TitleCleaner.normalize(TitleCleaner.artist(artist))
        let cal = TitleCleaner.normalize(TitleCleaner.album(album))
        guard !ca.isEmpty, !cal.isEmpty else { return nil }
        return "album:\(ca)|\(cal)"
    }

    private static func diskPath(for key: String, ext: String) -> URL {
        // simple stable FNV-1a hex filename
        var h: UInt64 = 14695981039346656037
        for b in key.utf8 { h ^= UInt64(b); h &*= 1099511628211 }
        return diskFolder.appendingPathComponent(String(format: "%016llx.%@", h, ext))
    }

    static func lookup(title: String, artist: String, album: String, targetSide: Int = 2000) async -> Hit? {
        // fast path: check album-level decoded cover cache (instant across tracks on the same album)
        if let ak = albumKey(artist: artist, album: album) {
            if let decoded = cache.object(forKey: "\(ak)|\(targetSide)" as NSString) {
                return Hit(decoded: decoded, albumMatched: true)
            }
        }
        guard let match = await match(title: title, artist: artist, album: album, targetSide: targetSide),
              let url = match.artworkURL else { return nil }
        let key = url.absoluteString
        if let decoded = cache.object(forKey: key as NSString) {
            if let ak = albumKey(artist: artist, album: album), match.albumMatched {
                cache.setObject(decoded, forKey: "\(ak)|\(targetSide)" as NSString)
            }
            return Hit(decoded: decoded, albumMatched: match.albumMatched)
        }

        // deduplicate concurrent downloads for the same URL (albumMatched stays per-caller!)
        let imgFile = diskPath(for: key, ext: "img")
        let (task, isOwner): (Task<DecodedArtwork?, Never>, Bool) = stateLock.withLock {
            if let running = lookupInflight[key] { return (running, false) }
            let t = Task.detached(priority: .userInitiated) { () -> DecodedArtwork? in
                if let diskData = try? Data(contentsOf: imgFile),
                   let decoded = ArtworkProcessing.decode(data: diskData) {
                    cache.setObject(decoded, forKey: key as NSString)
                    return decoded
                }
                guard let (data, resp) = try? await session.data(from: url),
                      (resp as? HTTPURLResponse)?.statusCode == 200,
                      let decoded = ArtworkProcessing.decode(data: data) else { return nil }
                try? data.write(to: imgFile, options: .atomic)
                pruneDiskCache()
                cache.setObject(decoded, forKey: key as NSString)
                return decoded
            }
            lookupInflight[key] = t
            return (t, true)
        }

        let decoded = await task.value
        if isOwner {
            stateLock.withLock { lookupInflight[key] = nil }
        }

        guard let decoded else { return nil }
        if let ak = albumKey(artist: artist, album: album), match.albumMatched {
            cache.setObject(decoded, forKey: "\(ak)|\(targetSide)" as NSString)
        }
        return Hit(decoded: decoded, albumMatched: match.albumMatched)
    }

    static func match(title: String, artist: String, album: String, targetSide: Int = 2000) async -> Match? {
        let cleanTitle = TitleCleaner.title(title)
        let cleanArtist = TitleCleaner.artist(artist)
        guard !cleanTitle.isEmpty, !cleanArtist.isEmpty else { return nil }

        let key = "\(cleanTitle)|\(cleanArtist)|\(album)|\(targetSide)"
        if let hit = matches.object(forKey: key as NSString) { return hit }
        let ak = albumKey(artist: artist, album: album).map { "\($0)|\(targetSide)" }
        if let ak, let hit = matches.object(forKey: ak as NSString) {
            matches.setObject(hit, forKey: key as NSString)
            return hit
        }

        let side = targetSide
        let metaFile = diskPath(for: "v2:\(ak ?? key)", ext: "json")
        enum LookupPlan { case missed, running(Task<Match?, Never>), started(Task<Match?, Never>) }
        let plan: LookupPlan = stateLock.withLock {
            if matchMisses.contains(key) { return .missed }
            if let running = matchInflight[key] { return .running(running) }
            let t = Task.detached(priority: .userInitiated) { () -> Match? in
                // check persistent disk metadata cache first
                if let data = try? Data(contentsOf: metaFile),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let albumID = obj["albumID"] as? Int,
                   let urlStr = obj["artworkURL"] as? String,
                   let albumMatched = obj["albumMatched"] as? Bool {
                    let m = Match(albumID: albumID, artworkURL: URL(string: urlStr), albumMatched: albumMatched)
                    matches.setObject(m, forKey: key as NSString)
                    if let ak, albumMatched { matches.setObject(m, forKey: ak as NSString) }
                    return m
                }

                var comps = URLComponents(string: "https://itunes.apple.com/search")!
                comps.queryItems = [
                    .init(name: "term", value: "\(cleanArtist) \(cleanTitle)"),
                    .init(name: "media", value: "music"),
                    .init(name: "entity", value: "song"),
                    .init(name: "limit", value: "25"),
                ]
                guard let url = comps.url,
                      let (data, _) = try? await session.data(from: url),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let results = json["results"] as? [[String: Any]] else { return nil }

                let want = TitleCleaner.normalize(cleanTitle)
                let wantArtist = TitleCleaner.normalize(cleanArtist)
                let wantAlbum = TitleCleaner.normalize(TitleCleaner.album(album))
                let songs = results.filter { r in
                    let t = TitleCleaner.normalize(TitleCleaner.title(r["trackName"] as? String ?? ""))
                    let a = TitleCleaner.normalize(r["artistName"] as? String ?? "")
                    let titleOK = t == want || t.hasPrefix(want) || want.hasPrefix(t)
                    let artistOK = a.contains(wantArtist) || wantArtist.contains(a)
                    return titleOK && artistOK
                }
                // the top hit for a well-known song is often a compilation or deluxe edition;
                // prefer an exact album title match first so "B'Day" beats "B'Day Deluxe Edition"
                let rawWantAlbum = TitleCleaner.normalize(album)
                let found: [String: Any]?
                if wantAlbum.isEmpty {
                    found = songs.first
                } else {
                    found = songs.first { TitleCleaner.normalize($0["collectionName"] as? String ?? "") == rawWantAlbum }
                        ?? songs.first { TitleCleaner.normalize(TitleCleaner.album($0["collectionName"] as? String ?? "")) == wantAlbum }
                        ?? songs.first { r in
                            let c = TitleCleaner.normalize(TitleCleaner.album(r["collectionName"] as? String ?? ""))
                            return !c.isEmpty && (c.hasPrefix(wantAlbum) || wantAlbum.hasPrefix(c))
                        }
                }
                guard let found, let albumID = found["collectionId"] as? Int else {
                    stateLock.withLock { _ = matchMisses.insert(key) }
                    return nil
                }
                let art = (found["artworkUrl100"] as? String).flatMap {
                    URL(string: $0.replacingOccurrences(of: "100x100bb", with: "\(side)x\(side)bb"))
                }
                let albumMatched = !wantAlbum.isEmpty
                let match = Match(albumID: albumID, artworkURL: art, albumMatched: albumMatched)
                matches.setObject(match, forKey: key as NSString)
                if let ak, albumMatched { matches.setObject(match, forKey: ak as NSString) }
                if let artStr = art?.absoluteString,
                   let metaData = try? JSONSerialization.data(withJSONObject: [
                       "albumID": albumID, "artworkURL": artStr, "albumMatched": albumMatched
                   ]) {
                    try? metaData.write(to: metaFile, options: .atomic)
                }
                return match
            }
            matchInflight[key] = t
            return .started(t)
        }

        switch plan {
        case .missed: return nil
        case .running(let t): return await t.value
        case .started(let t):
            let result = await t.value
            stateLock.withLock { matchInflight[key] = nil }
            return result
        }
    }

    private static func pruneDiskCache() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: diskFolder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        guard files.count > 128 else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(96) { try? fm.removeItem(at: url) }
    }
}

enum TitleCleaner {
    private static let junk: [NSRegularExpression] = [
        #"\s*[\(\[][^\)\]]*(official|lyric|audio|video|visuali[sz]er|music video|mv|hd|4k|remaster)[^\)\]]*[\)\]]"#,
        #"\s*[\(\[]\s*(feat|ft|with)\.?\s[^\)\]]*[\)\]]"#,
        #"\s+(feat|ft)\.?\s.*$"#,
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    private static let parens = try! NSRegularExpression(pattern: #"\s*[\(\[][^\)\]]*[\)\]]"#)

    static func title(_ s: String) -> String {
        var t = s
        for rx in junk {
            let range = NSRange(t.startIndex..., in: t)
            t = rx.stringByReplacingMatches(in: t, range: range, withTemplate: "")
        }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// "Aja (Remastered 2019)" -> "Aja"
    static func album(_ s: String) -> String {
        let range = NSRange(s.startIndex..., in: s)
        return parens.stringByReplacingMatches(in: s, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespaces)
    }

    static func artist(_ s: String) -> String {
        var a = s
        for suffix in [" - Topic", "VEVO"] where a.hasSuffix(suffix) { a = String(a.dropLast(suffix.count)) }
        // "A, B & C" -> "A"
        if let idx = a.firstIndex(where: { $0 == "," || $0 == "&" }) { a = String(a[..<idx]) }
        return a.trimmingCharacters(in: .whitespaces)
    }

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }
}

/// artwork that crossfades when the track changes. the new cover fades in over the old one, which
/// stays fully opaque underneath, so the swap never dips toward transparent
struct ArtworkImage: View {
    var image: NSImage?
    var contentMode: ContentMode = .fill
    @State private var shown: NSImage?
    @State private var below: NSImage?
    @State private var reveal = 1.0
    @State private var swaps = 0

    var body: some View {
        ZStack {
            if let below { picture(below) }
            if let shown {
                picture(shown).opacity(reveal)
            } else {
                Rectangle().fill(.white.opacity(0.12))
                    .overlay {
                        Image(systemName: "music.note")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white.opacity(0.5))
                    }
            }
        }
        .onAppear { shown = image }
        .onChange(of: image.map(ObjectIdentifier.init)) {
            below = image == nil ? nil : shown
            shown = image
            swaps += 1
            guard below != nil else { return }
            let swap = swaps
            reveal = 0
            withAnimation(.easeInOut(duration: 0.45)) {
                reveal = 1
            } completion: {
                if swaps == swap { below = nil }
            }
        }
    }

    private func picture(_ img: NSImage) -> some View {
        Image(nsImage: img)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: contentMode)
    }
}

/// mirrored | sharp center | mirrored with a true per-pixel CIMaskedVariableBlur
/// (zero double-exposure halos from stacked blur layers). the geometry and blur mask only depend on
/// the screen, so one composer is built per screen and reused for every frame of motion artwork.
struct LockComposer: @unchecked Sendable {
    let side: CGFloat
    let bounds: CGRect
    private let wing: CGFloat
    private let yOff: CGFloat
    private let mask: CIImage?
    private let radius: Float
    private let wingBlurW: CGFloat

    private static let cacheLock = NSLock()
    private static var cache: [String: LockComposer] = [:]

    static func cached(aspect: CGFloat, pixelHeight: CGFloat) -> LockComposer {
        let key = "\(Int((aspect * 1000).rounded()))-\(Int(pixelHeight.rounded()))"
        cacheLock.lock()
        if let hit = cache[key] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let c = LockComposer(aspect: aspect, pixelHeight: pixelHeight)
        cacheLock.lock()
        cache[key] = c
        cacheLock.unlock()
        return c
    }

    init(aspect: CGFloat, pixelHeight: CGFloat) {
        side = (min(max(pixelHeight, 1080), 3456) * 1.04).rounded()
        // match Canapé's 1.04x center scale so the mirror axis sits at ~17.4% on 16:10
        let outH = (side / 1.04).rounded()
        let outW = (outH * max(aspect, 1.0)).rounded()
        wing = ((outW - side) / 2).rounded()
        yOff = ((outH - side) / 2).rounded()
        bounds = CGRect(x: 0, y: 0, width: outW, height: outH)
        radius = Float(outH * 0.016) // lighter defocus keeps the reflection's contrast
        mask = wing > 2 ? Self.mask(width: Int(outW), height: outH, wing: wing) : nil
        // mask is strictly zero inside the middle ~64%, so only blur the left and right strips
        let edge = wing / max(outW, 1)
        wingBlurW = min(((edge + 0.18) * outW).rounded(.up) + 2, outW / 2)
    }

    func compose(_ input: CIImage) -> CIImage {
        let scale = side / min(input.extent.width, input.extent.height)
        let scaled = input.transformed(by: .init(scaleX: scale, y: scale))
        let cropX = (scaled.extent.width - side) / 2
        let cropY = (scaled.extent.height - side) / 2
        let center = scaled
            .cropped(to: CGRect(x: scaled.extent.minX + cropX, y: scaled.extent.minY + cropY, width: side, height: side))
            .transformed(by: .init(translationX: -(scaled.extent.minX + cropX), y: -(scaled.extent.minY + cropY)))

        let mid = center.transformed(by: .init(translationX: wing, y: yOff))
        var strip = mid
        if wing > 1 {
            let flipped = center
                .transformed(by: .init(scaleX: -1, y: 1))
                .transformed(by: .init(translationX: side, y: 0))
            let left = flipped.transformed(by: .init(translationX: wing - side, y: yOff))
            let right = flipped.transformed(by: .init(translationX: wing + side, y: yOff))
            strip = mid.composited(over: left).composited(over: right)
        }
        strip = strip.cropped(to: bounds).clampedToExtent()

        guard let mask else { return strip.cropped(to: bounds) }

        // run CIMaskedVariableBlur only on the blurred left/right wing strips and keep the sharp center untouched
        let outW = bounds.width, outH = bounds.height
        let blur = CIFilter.maskedVariableBlur()
        blur.inputImage = strip
        blur.mask = mask
        blur.radius = radius
        guard let blurred = blur.outputImage else { return strip.cropped(to: bounds) }

        let sharpW = outW - wingBlurW * 2
        guard sharpW > 16 else { return blurred.cropped(to: bounds) }
        let leftRect = CGRect(x: 0, y: 0, width: wingBlurW, height: outH)
        let rightRect = CGRect(x: outW - wingBlurW, y: 0, width: wingBlurW, height: outH)
        let centerRect = CGRect(x: wingBlurW, y: 0, width: sharpW, height: outH)
        let sharpCenter = strip.cropped(to: centerRect)
        let blurredLeft = blurred.cropped(to: leftRect)
        let blurredRight = blurred.cropped(to: rightRect)
        return sharpCenter.composited(over: blurredLeft).composited(over: blurredRight).cropped(to: bounds)
    }

    /// 0 = sharp center, 1 = soft reflection. wide smootherstep, eased again near the sharp side
    /// so the defocus creeps in and the photo's own grain fades out gradually (no synthetic noise,
    /// the reference has none either).
    private static func mask(width wInt: Int, height outH: CGFloat, wing: CGFloat) -> CIImage? {
        let edge = Double(wing) / Double(wInt)
        let inner = edge + 0.18 // fully sharp inside this
        let outer = edge        // fully soft from the mirror seam outward
        var bytes = [UInt8](repeating: 0, count: wInt)
        for x in 0..<wInt {
            let f = min(Double(x) / Double(wInt), Double(wInt - 1 - x) / Double(wInt))
            let t = min(max((inner - f) / max(inner - outer, 0.001), 0), 1)
            let s = pow(t * t * t * (t * (t * 6 - 15) + 10), 1.7)
            bytes[x] = UInt8((min(max(s, 0), 1) * 255).rounded())
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(
                  width: wInt, height: 1, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: wInt,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        return CIImage(cgImage: cg).transformed(by: .init(scaleX: 1, y: outH))
    }
}
