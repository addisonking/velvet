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
        var rect = CGRect(origin: .zero, size: image.size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    /// heavily blurred, slightly saturated copy for backdrops
    static func blurred(_ image: NSImage) -> CGImage? {
        guard let cg = cgImage(image) else { return nil }
        let input = CIImage(cgImage: cg)
        let side: CGFloat = 256
        let scale = side / max(input.extent.width, input.extent.height)
        let small = input.transformed(by: .init(scaleX: scale, y: scale))
        let extent = small.extent

        let saturate = CIFilter.colorControls()
        saturate.inputImage = small.clampedToExtent()
        saturate.saturation = 1.75
        saturate.brightness = -0.02

        let blur = CIFilter.gaussianBlur()
        blur.inputImage = saturate.outputImage
        blur.radius = 26

        guard let out = blur.outputImage?.cropped(to: extent) else { return nil }
        return context.createCGImage(out, from: extent)
    }

    /// mirrored | sharp center | mirrored with a true per-pixel CIMaskedVariableBlur
    /// (zero double-exposure halos from stacked blur layers)
    static func lockScreen(_ image: NSImage, aspect: CGFloat) -> CGImage? {
        guard let cg = cgImage(image) else { return nil }
        let input = CIImage(cgImage: cg)
        let side: CGFloat = min(max(input.extent.height, 1080), 1440)
        let scale = side / min(input.extent.width, input.extent.height)
        let scaled = input.transformed(by: .init(scaleX: scale, y: scale))
        let cropX = (scaled.extent.width - side) / 2
        let cropY = (scaled.extent.height - side) / 2
        let center = scaled
            .cropped(to: CGRect(x: scaled.extent.minX + cropX, y: scaled.extent.minY + cropY, width: side, height: side))
            .transformed(by: .init(translationX: -(scaled.extent.minX + cropX), y: -(scaled.extent.minY + cropY)))

        // match Canapé's 1.04x center scale so the mirror axis sits at ~17.4% on 16:10
        let outH = (side / 1.04).rounded()
        let outW = (outH * max(aspect, 1.0)).rounded()
        let wing = ((outW - side) / 2).rounded()
        let yOff = ((outH - side) / 2).rounded()
        let bounds = CGRect(x: 0, y: 0, width: outW, height: outH)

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

        guard wing > 2 else { return context.createCGImage(strip, from: bounds) }

        // 0 = sharp center, 1 = soft reflection. wide smootherstep, eased again near the sharp side
        // so the defocus creeps in and the photo's own grain fades out gradually (no synthetic noise,
        // the reference has none either).
        let wInt = Int(outW)
        let edge = Double(wing / outW)
        let inner = edge + 0.18 // fully sharp inside this
        let outer = edge        // fully soft from the mirror seam outward
        func ramp(_ x: Int) -> Double {
            let f = min(Double(x) / Double(wInt), Double(wInt - 1 - x) / Double(wInt))
            let t = min(max((inner - f) / max(inner - outer, 0.001), 0), 1)
            let s = t * t * t * (t * (t * 6 - 15) + 10)
            return pow(s, 1.7)
        }
        func lineImage(_ value: (Int) -> Double) -> CIImage? {
            var bytes = [UInt8](repeating: 0, count: wInt)
            for x in 0..<wInt { bytes[x] = UInt8((min(max(value(x), 0), 1) * 255).rounded()) }
            guard let provider = CGDataProvider(data: Data(bytes) as CFData),
                  let cg = CGImage(
                      width: wInt, height: 1, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: wInt,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                  ) else { return nil }
            return CIImage(cgImage: cg).transformed(by: .init(scaleX: 1, y: outH))
        }
        guard let mask = lineImage(ramp) else { return context.createCGImage(strip, from: bounds) }
        let blur = CIFilter.maskedVariableBlur()
        blur.inputImage = strip
        blur.mask = mask
        blur.radius = Float(outH * 0.016) // lighter defocus keeps the reflection's contrast
        guard let out = blur.outputImage?.cropped(to: bounds) else { return nil }
        return context.createCGImage(out, from: bounds)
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
    private static let cache = NSCache<NSString, NSImage>()

    static func lookup(title: String, artist: String, album: String) async -> NSImage? {
        let cleanTitle = TitleCleaner.title(title)
        let cleanArtist = TitleCleaner.artist(artist)
        guard !cleanTitle.isEmpty, !cleanArtist.isEmpty else { return nil }
        let key = "\(cleanTitle)|\(cleanArtist)|\(album)" as NSString
        if let hit = cache.object(forKey: key) { return hit }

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
        let match = wantAlbum.isEmpty ? songs.first : songs.first { r in
            let c = TitleCleaner.normalize(TitleCleaner.album(r["collectionName"] as? String ?? ""))
            return !c.isEmpty && (c == wantAlbum || c.hasPrefix(wantAlbum) || wantAlbum.hasPrefix(c))
        }
        guard let art = match?["artworkUrl100"] as? String,
              let big = URL(string: art.replacingOccurrences(of: "100x100bb", with: "1600x1600bb")),
              let (imgData, _) = try? await URLSession.shared.data(from: big),
              let img = NSImage(data: imgData) else { return nil }
        cache.setObject(img, forKey: key)
        return img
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
