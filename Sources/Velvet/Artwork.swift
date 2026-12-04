import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

struct Palette: Equatable {
    var average: Color
    var light: Color
    var dark: Color
    /// near-white with a hint of the artwork, for the lock screen clock
    var tint: Color

    static let fallback = Palette(average: Color(white: 0.3), light: Color(white: 0.92), dark: Color(white: 0.12), tint: Color(white: 0.97))
}

enum ArtworkProcessing {
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    static func cgImage(_ image: NSImage) -> CGImage? {
        // the biggest bitmap, not one sized to image.size (points), which drops pixels on 144dpi files
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).max(by: { $0.pixelsWide < $1.pixelsWide }),
           let cg = rep.cgImage {
            return cg
        }
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    static func pixelWidth(_ image: NSImage) -> Int {
        cgImage(image)?.width ?? 0
    }

    /// soft blotches of the artwork's colors for backdrops. the cover gets crushed to a tiny grid so
    /// no detail survives, then graded so dark covers still glow and bright ones don't blind.
    static func colorField(_ image: NSImage) -> CGImage? {
        guard let cg = cgImage(image) else { return nil }
        let src = 120, n = 5, cell = src / n
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: src, height: src, bitsPerComponent: 8, bytesPerRow: src * 4, space: space, bitmapInfo: info),
              let tiny = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: space, bitmapInfo: info),
              let srcData = ctx.data, let tinyData = tiny.data else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: src, height: src))

        let px = srcData.bindMemory(to: UInt8.self, capacity: src * src * 4)
        let out = tinyData.bindMemory(to: UInt8.self, capacity: n * n * 4)

        // vivid pixels outweigh dull ones so a splash of color isn't averaged into mud
        func average(_ xs: Range<Int>, _ ys: Range<Int>) -> (r: Double, g: Double, b: Double) {
            var r = 0.0, g = 0.0, b = 0.0, total = 0.0
            for y in ys {
                for x in xs {
                    let i = (y * src + x) * 4
                    let pr = Double(px[i]) / 255, pg = Double(px[i + 1]) / 255, pb = Double(px[i + 2]) / 255
                    let chroma = max(pr, pg, pb) - min(pr, pg, pb)
                    let w = 0.03 + chroma * chroma
                    r += pr * w; g += pg * w; b += pb * w; total += w
                }
            }
            return (r / total, g / total, b / total)
        }
        let accent = average(0..<src, 0..<src)

        var cells: [(h: CGFloat, s: CGFloat, v: CGFloat)] = []
        for cy in 0..<n {
            for cx in 0..<n {
                let c = average(cx * cell..<(cx + 1) * cell, cy * cell..<(cy + 1) * cell)
                // a little of the cover's overall accent ties the patches together and tints the darks
                let mix = 0.12
                var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0
                NSColor(
                    srgbRed: c.r + (accent.r - c.r) * mix,
                    green: c.g + (accent.g - c.g) * mix,
                    blue: c.b + (accent.b - c.b) * mix,
                    alpha: 1
                ).getHue(&h, saturation: &s, brightness: &v, alpha: nil)
                cells.append((h, s, v))
            }
        }

        // stretch the patches apart in brightness so flat covers still have light and shadow to move around
        let lo = cells.map(\.v).min() ?? 0, hi = cells.map(\.v).max() ?? 1
        let gain = min(0.56 / max(hi - lo, 0.01), 3)
        for (i, c) in cells.enumerated() {
            let v = 0.13 + min((c.v - lo) * gain, 0.6)
            let graded = NSColor(hue: c.h, saturation: min(c.s * 1.6, 0.95), brightness: v, alpha: 1)
                .usingColorSpace(.sRGB) ?? .black
            out[i * 4] = UInt8(graded.redComponent * 255)
            out[i * 4 + 1] = UInt8(graded.greenComponent * 255)
            out[i * 4 + 2] = UInt8(graded.blueComponent * 255)
            out[i * 4 + 3] = 255
        }
        guard let grid = tiny.makeImage() else { return nil }

        // smooth upscale, then blur away the grid so it reads as soft paint
        let side: CGFloat = 256
        let up = CIImage(cgImage: grid).samplingLinear()
            .transformed(by: .init(scaleX: side / CGFloat(n), y: side / CGFloat(n)))
            .clampedToExtent()
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = up
        blur.radius = 20
        let extent = CGRect(x: 0, y: 0, width: side, height: side)
        guard let field = blur.outputImage?.cropped(to: extent) else { return nil }
        return context.createCGImage(field, from: extent)
    }

    /// `pixelHeight` is the display's real backing height, so the result is shown 1:1 instead of
    /// getting stretched again on big or retina screens
    static func lockScreen(_ image: NSImage, aspect: CGFloat, pixelHeight: CGFloat) -> CGImage? {
        guard let cg = cgImage(image) else { return nil }
        let composer = LockComposer(aspect: aspect, pixelHeight: pixelHeight)
        return render(composer.compose(CIImage(cgImage: cg)), composer.bounds)
    }

    /// renders right now into plain memory. a deferred cgimage only runs core image when it's first
    /// drawn, which for the lock screen means mid-lock, where the tiled render can get cut off halfway
    private static func render(_ image: CIImage, _ rect: CGRect) -> CGImage? {
        context.createCGImage(image, from: rect, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB), deferred: false)
    }

    static func palette(_ image: NSImage) -> Palette {
        guard let cg = cgImage(image) else { return .fallback }
        let input = CIImage(cgImage: cg)
        let avg = CIFilter.areaAverage()
        avg.inputImage = input
        avg.extent = input.extent
        guard let out = avg.outputImage else { return .fallback }
        var px = [UInt8](repeating: 0, count: 4)
        context.render(out, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        let r = Double(px[0]) / 255, g = Double(px[1]) / 255, b = Double(px[2]) / 255
        let ns = NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
        let light = ns.blended(withFraction: 0.62, of: .white) ?? .white
        let dark = ns.blended(withFraction: 0.55, of: .black) ?? .black
        let tint = ns.blended(withFraction: 0.84, of: .white) ?? .white
        return Palette(average: Color(nsColor: ns), light: Color(nsColor: light), dark: Color(nsColor: dark), tint: Color(nsColor: tint))
    }
}

/// finds a high resolution cover in the itunes catalog. browsers (youtube music)
/// usually publish small thumbnails, which look rough full screen.
enum ArtworkCatalog {
    final class Hit: Sendable {
        let image: NSImage
        /// matched the album the player told us, so it's the same release and safe to swap in
        let albumMatched: Bool
        init(image: NSImage, albumMatched: Bool) { self.image = image; self.albumMatched = albumMatched }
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

    private static let cache = NSCache<NSString, Hit>()
    private static let matches = NSCache<NSString, Match>()

    static func lookup(title: String, artist: String, album: String) async -> Hit? {
        guard let match = await match(title: title, artist: artist, album: album),
              let url = match.artworkURL else { return nil }
        let key = url.absoluteString as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let img = NSImage(data: data) else { return nil }
        let hit = Hit(image: img, albumMatched: match.albumMatched)
        cache.setObject(hit, forKey: key)
        return hit
    }

    static func match(title: String, artist: String, album: String) async -> Match? {
        let cleanTitle = TitleCleaner.title(title)
        let cleanArtist = TitleCleaner.artist(artist)
        guard !cleanTitle.isEmpty, !cleanArtist.isEmpty else { return nil }
        let key = "\(cleanTitle)|\(cleanArtist)|\(album)" as NSString
        if let hit = matches.object(forKey: key) { return hit }

        var comps = URLComponents(string: "https://itunes.apple.com/search")!
        comps.queryItems = [
            .init(name: "term", value: "\(cleanArtist) \(cleanTitle)"),
            .init(name: "media", value: "music"),
            .init(name: "entity", value: "song"),
            .init(name: "limit", value: "25"),
        ]
        guard let url = comps.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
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
        // the top hit for a well-known song is often a compilation, so when the player told us the
        // album, only take that album's cover and otherwise keep the one the player published
        let found = wantAlbum.isEmpty ? songs.first : songs.first { r in
            let c = TitleCleaner.normalize(TitleCleaner.album(r["collectionName"] as? String ?? ""))
            return !c.isEmpty && (c == wantAlbum || c.hasPrefix(wantAlbum) || wantAlbum.hasPrefix(c))
        }
        guard let found, let albumID = found["collectionId"] as? Int else { return nil }
        let art = (found["artworkUrl100"] as? String).flatMap {
            URL(string: $0.replacingOccurrences(of: "100x100bb", with: "3000x3000bb"))
        }
        let match = Match(albumID: albumID, artworkURL: art, albumMatched: !wantAlbum.isEmpty)
        matches.setObject(match, forKey: key)
        return match
    }
}

enum TitleCleaner {
    private static let junk = [
        #"\s*[\(\[][^\)\]]*(official|lyric|audio|video|visuali[sz]er|music video|mv|hd|4k|remaster)[^\)\]]*[\)\]]"#,
        #"\s*[\(\[]\s*(feat|ft|with)\.?\s[^\)\]]*[\)\]]"#,
        #"\s+(feat|ft)\.?\s.*$"#,
    ]

    static func title(_ s: String) -> String {
        var t = s
        for p in junk { t = t.replacingOccurrences(of: p, with: "", options: [.regularExpression, .caseInsensitive]) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// "Aja (Remastered 2019)" -> "Aja"
    static func album(_ s: String) -> String {
        s.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func artist(_ s: String) -> String {
        var a = s
        for suffix in [" - Topic", "VEVO"] where a.hasSuffix(suffix) { a = String(a.dropLast(suffix.count)) }
        // "A, B & C" -> "A"
        if let first = a.components(separatedBy: CharacterSet(charactersIn: ",&")).first { a = first }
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
        let blur = CIFilter.maskedVariableBlur()
        blur.inputImage = strip
        blur.mask = mask
        blur.radius = radius
        return (blur.outputImage ?? strip).cropped(to: bounds)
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
