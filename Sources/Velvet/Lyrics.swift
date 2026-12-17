import SwiftUI
import Observation

struct LyricWord: Hashable {
    var start: Double
    var end: Double
    var text: String
}

struct LyricLine: Identifiable, Hashable {
    let id: Int
    var start: Double
    var end: Double
    var text: String
    var words: [LyricWord]
}

@MainActor @Observable
final class Lyrics {
    static let shared = Lyrics()

    enum State { case idle, loading, loaded, unavailable }

    var lines: [LyricLine] = []
    var state: State = .idle
    var available: Bool { state == .loaded && !lines.isEmpty }

    private var task: Task<Void, Never>?
    private let cache = NSCache<NSString, NSArray>()
    private var misses = Set<String>()

    private static let diskFolder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.velvet.app").appendingPathComponent("lyrics")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 16 * 1024 * 1024)
        cfg.timeoutIntervalForRequest = 8
        return URLSession(configuration: cfg)
    }()

    private static func diskPath(for key: String) -> URL {
        var h: UInt64 = 14695981039346656037
        for b in key.utf8 { h ^= UInt64(b); h &*= 1099511628211 }
        return diskFolder.appendingPathComponent(String(format: "%016llx.lrc", h))
    }

    func clear() {
        task?.cancel()
        lines = []
        state = .idle
    }

    func load(title: String, artist: String, album: String, duration: Double) {
        task?.cancel()
        let cleanTitle = TitleCleaner.title(title)
        let cleanArtist = TitleCleaner.artist(artist)
        guard !cleanTitle.isEmpty else {
            lines = []
            state = .unavailable
            return
        }
        let normAlbum = TitleCleaner.normalize(TitleCleaner.album(album))
        let durBucket = duration > 0 ? Int((duration / 5.0).rounded()) : 0
        let key = "\(TitleCleaner.normalize(cleanTitle))|\(TitleCleaner.normalize(cleanArtist))|\(normAlbum)|\(durBucket)"
        if let hit = cache.object(forKey: key as NSString) as? [LyricLine] {
            lines = hit
            state = .loaded
            return
        }
        if misses.contains(key) {
            lines = []
            state = .unavailable
            return
        }
        lines = []
        state = .loading
        let file = Self.diskPath(for: key)
        task = Task { [weak self] in
            // check persistent disk cache on background thread; delete corrupt/empty entries
            let diskParsed: [LyricLine]? = await Task.detached(priority: .userInitiated) {
                guard let cachedLrc = try? String(contentsOf: file, encoding: .utf8), !cachedLrc.isEmpty else { return nil }
                let parsed = LRC.parse(cachedLrc)
                if parsed.isEmpty {
                    try? FileManager.default.removeItem(at: file)
                    return nil
                }
                return parsed
            }.value
            if let diskParsed {
                guard let self, !Task.isCancelled else { return }
                self.cache.setObject(diskParsed as NSArray, forKey: key as NSString)
                self.lines = diskParsed
                self.state = .loaded
                return
            }

            let fetchResult = await Self.fetch(cleanTitle: cleanTitle, cleanArtist: cleanArtist, album: album, duration: duration)
            guard let self, !Task.isCancelled else { return }
            switch fetchResult {
            case .found(let lrc, let persist):
                let parsed = await Task.detached(priority: .userInitiated) { LRC.parse(lrc) }.value
                guard !Task.isCancelled else { return }
                if !parsed.isEmpty {
                    self.cache.setObject(parsed as NSArray, forKey: key as NSString)
                    self.lines = parsed
                    self.state = .loaded
                    if persist {
                        Task.detached(priority: .utility) {
                            try? lrc.write(to: file, atomically: true, encoding: .utf8)
                        }
                    }
                    return
                }
                self.misses.insert(key)
                self.state = .unavailable
            case .notFound:
                self.misses.insert(key)
                self.state = .unavailable
            case .networkError:
                // transient network error: do not poison misses so later retries succeed
                self.state = .unavailable
            }
        }
    }

    func index(at t: Double) -> Int? {
        guard let first = lines.first, t >= first.start - 0.05 else { return nil }
        var lo = 0, hi = lines.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lines[mid].start <= t + 0.05 { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    // MARK: lrclib

    private enum FetchResult: Sendable {
        case found(String, persist: Bool)
        case notFound
        case networkError
    }

    private enum RequestResult {
        case ok(Any)
        case notFound
        case failed
    }

    private static func fetch(cleanTitle t: String, cleanArtist a: String, album: String, duration: Double) async -> FetchResult {
        var get = URLComponents(string: "https://lrclib.net/api/get")!
        get.queryItems = [.init(name: "track_name", value: t), .init(name: "artist_name", value: a)]
        if !album.isEmpty { get.queryItems?.append(.init(name: "album_name", value: album)) }
        if duration > 0 { get.queryItems?.append(.init(name: "duration", value: String(Int(duration.rounded())))) }
        switch await request(get.url) {
        case .ok(let json):
            if let obj = json as? [String: Any], let synced = obj["syncedLyrics"] as? String, !synced.isEmpty {
                return .found(synced, persist: true)
            }
        case .failed:
            return .networkError
        case .notFound:
            break
        }

        var search = URLComponents(string: "https://lrclib.net/api/search")!
        search.queryItems = [.init(name: "track_name", value: t), .init(name: "artist_name", value: a)]
        let results: [[String: Any]]
        switch await request(search.url) {
        case .ok(let json):
            results = json as? [[String: Any]] ?? []
        case .notFound:
            return .notFound
        case .failed:
            return .networkError
        }
        let synced = results.filter { ($0["syncedLyrics"] as? String)?.isEmpty == false }
        let best: [String: Any]?
        if duration > 0 {
            best = synced.min { lhs, rhs in
                let l = abs(((lhs["duration"] as? Double) ?? 0) - duration)
                let r = abs(((rhs["duration"] as? Double) ?? 0) - duration)
                return l < r
            }
            if let best, abs(((best["duration"] as? Double) ?? duration) - duration) > 8 { return .notFound }
        } else {
            best = synced.first
        }
        if let text = best?["syncedLyrics"] as? String {
            return .found(text, persist: duration > 0)
        }
        return .notFound
    }

    private static func request(_ url: URL?) async -> RequestResult {
        guard let url else { return .notFound }
        var req = URLRequest(url: url)
        req.setValue("Velvet/1.0 (macOS now playing)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 8
        guard let (data, resp) = try? await session.data(for: req),
              let status = (resp as? HTTPURLResponse)?.statusCode else { return .failed }
        if status == 404 { return .notFound }
        guard status == 200 else { return .failed }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return .failed }
        return .ok(obj)
    }
}

enum LRC {
    private static let stamp = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\]"#)
    private static let endTag = try! NSRegularExpression(pattern: #"\[end:(\d+):(\d+(?:\.\d+)?)\]"#, options: .caseInsensitive)
    private static let wordStamp = try! NSRegularExpression(pattern: #"<(\d+):(\d+(?:\.\d+)?)>"#)

    static func parse(_ text: String) -> [LyricLine] {
        var raw: [(start: Double, end: Double?, body: String)] = []
        for line in text.components(separatedBy: .newlines) {
            let ns = line as NSString
            let matches = stamp.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            var body = ns.substring(from: last.range.upperBound)
            var explicitEnd: Double?
            let bodyNS = body as NSString
            let endMatches = endTag.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            if let lastEnd = endMatches.last {
                let min = Double(bodyNS.substring(with: lastEnd.range(at: 1))) ?? 0
                let sec = Double(bodyNS.substring(with: lastEnd.range(at: 2))) ?? 0
                explicitEnd = min * 60 + sec
                body = endTag.stringByReplacingMatches(in: body, range: NSRange(location: 0, length: bodyNS.length), withTemplate: "")
            }
            body = body.trimmingCharacters(in: .whitespaces)
            for m in matches {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
                raw.append((min * 60 + sec, explicitEnd, body))
            }
        }
        raw.sort { $0.start < $1.start }

        var out: [LyricLine] = []
        for (i, entry) in raw.enumerated() {
            let (start, explicitEnd, body) = entry
            let nextStart = i + 1 < raw.count ? raw[i + 1].start : start + 6
            let end = explicitEnd.map { max($0, start) } ?? nextStart
            let hasExplicitEnd = explicitEnd != nil || (i + 1 < raw.count && raw[i + 1].body.isEmpty)
            guard !body.isEmpty else { continue }
            let (plain, words) = splitWords(body, start: start, end: end, hasExplicitEnd: hasExplicitEnd)
            out.append(LyricLine(id: out.count, start: start, end: end, text: plain, words: words))
        }
        return out
    }

    private static func splitWords(_ body: String, start: Double, end: Double, hasExplicitEnd: Bool) -> (String, [LyricWord]) {
        let ns = body as NSString
        let stamps = wordStamp.matches(in: body, range: NSRange(location: 0, length: ns.length))
        if !stamps.isEmpty {
            var words: [LyricWord] = []
            for (i, m) in stamps.enumerated() {
                let t = (Double(ns.substring(with: m.range(at: 1))) ?? 0) * 60 + (Double(ns.substring(with: m.range(at: 2))) ?? 0)
                let from = m.range.upperBound
                let to = i + 1 < stamps.count ? stamps[i + 1].range.location : ns.length
                let piece = ns.substring(with: NSRange(location: from, length: to - from)).trimmingCharacters(in: .whitespaces)
                guard !piece.isEmpty else { continue }
                words.append(LyricWord(start: t, end: t, text: piece))
            }
            for i in words.indices { words[i].end = i + 1 < words.count ? words[i + 1].start : end }
            return (words.map(\.text).joined(separator: " "), words)
        }

        // no word timing: follow the line's actual gap so slow hooks/ballads don't rush at rap speed,
        // while still capping unmarked long instrumental breaks
        let pieces = body.split(separator: " ").map(String.init)
        let chars = Double(pieces.reduce(0) { $0 + $1.count + 1 })
        let span = max(0, end - start)
        let cap = hasExplicitEnd ? 12.0 : max(1.2, chars * 0.24 + 1.4)
        let sung = min(span * (hasExplicitEnd ? 0.92 : 0.90), cap)
        var t = start
        let words = pieces.map { p -> LyricWord in
            let d = sung * Double(p.count + 1) / max(chars, 1)
            defer { t += d }
            return LyricWord(start: t, end: t + d, text: p)
        }
        return (body, words)
    }
}

// MARK: views

/// apple music style lyrics: bold, left aligned, current line lights up word by word,
/// upcoming lines dim and progressively out of focus.
struct LyricsView: View {
    var fontSize: CGFloat = 34
    var anchor: CGFloat = 0.32
    let np = NowPlaying.shared
    let lyrics = Lyrics.shared
    @State private var current: Int?

    /// slight lead for line scroll rise only; word sweep runs on the unshifted clock
    fileprivate static let syncLead: Double = 0.12

    private func syncCurrent(at date: Date = .now) {
        let next = lyrics.index(at: np.position(at: date) + Self.syncLead)
        if next != current { current = next }
    }

    var body: some View {
        GeometryReader { geo in
            LyricsList(
                lines: lyrics.lines,
                current: current,
                fontSize: fontSize,
                anchor: anchor,
                width: geo.size.width
            )
            .equatable()
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .onAppear { syncCurrent() }
        .onChange(of: np.elapsed) { _, _ in syncCurrent() }
        .onChange(of: np.timestamp) { _, _ in syncCurrent() }
        .onChange(of: np.isPlaying) { _, _ in syncCurrent() }
        .onChange(of: np.trackKey) { _, _ in syncCurrent() }
        .onChange(of: lyrics.lines) { _, _ in syncCurrent() }
        .task(id: np.isPlaying) {
            syncCurrent()
            guard np.isPlaying else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { break }
                syncCurrent()
            }
        }
        .overlay {
            if lyrics.state == .unavailable || lyrics.state == .idle {
                Text("Lyrics aren’t available for this song.")
                    .font(.system(size: fontSize * 0.55, weight: .bold))
                    .foregroundStyle(.white.opacity(0.4))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
    }
}

private struct LyricsList: View, Equatable {
    var lines: [LyricLine]
    var current: Int?
    var fontSize: CGFloat
    var anchor: CGFloat
    var width: CGFloat
    @State private var positioned = false

    static func == (lhs: LyricsList, rhs: LyricsList) -> Bool {
        lhs.current == rhs.current
            && lhs.fontSize == rhs.fontSize
            && lhs.anchor == rhs.anchor
            && abs(lhs.width - rhs.width) < 0.5
            && lhs.lines == rhs.lines
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: fontSize * 0.85) {
                    Color.clear.frame(height: 400)
                    ForEach(lines) { line in
                        LyricLineView(line: line, distance: distance(line.id), fontSize: fontSize, width: width)
                            .equatable()
                            .id(line.id)
                            .onTapGesture { NowPlaying.shared.seek(to: line.start) }
                    }
                    Color.clear.frame(height: 800)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDisabled(true)
            .opacity(positioned || lines.isEmpty ? 1 : 0)
            .mask(
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.12),
                    .init(color: .black, location: 0.82),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
            )
            .onChange(of: current, initial: true) { _, new in
                scroll(proxy, to: new, animated: positioned)
            }
            .onChange(of: lines.isEmpty) { _, empty in
                if empty {
                    positioned = false
                } else {
                    scroll(proxy, to: current, animated: false)
                }
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to index: Int?, animated: Bool) {
        guard let target = index ?? lines.first?.id else { return }
        if animated {
            withAnimation(.spring(response: 0.65, dampingFraction: 0.86)) {
                proxy.scrollTo(target, anchor: UnitPoint(x: 0, y: anchor))
            }
            return
        }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            proxy.scrollTo(target, anchor: UnitPoint(x: 0, y: anchor))
            positioned = true
        }
    }

    private func distance(_ id: Int) -> Int {
        guard let current else { return min(id + 1, 6) }
        // clamp off-screen lines to ±6 so ~50 invisible lines never re-animate or re-blur on line change
        return min(max(id - current, -6), 6)
    }
}

private struct LyricLineView: View, Equatable {
    var line: LyricLine
    var distance: Int
    var fontSize: CGFloat
    var width: CGFloat

    static func == (lhs: LyricLineView, rhs: LyricLineView) -> Bool {
        lhs.distance == rhs.distance
            && lhs.fontSize == rhs.fontSize
            && abs(lhs.width - rhs.width) < 0.5
            && lhs.line == rhs.line
    }

    var body: some View {
        Group {
            if distance == 0 {
                ActiveLyricLine(line: line, fontSize: fontSize, width: width)
                    .transition(.identity)
            } else {
                Text(line.text)
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundStyle(.white.opacity(distance < 0 ? 0.28 : 0.36))
                    .lineSpacing(fontSize * 0.08)
                    .blur(radius: blur)
                    .transition(.identity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .scaleEffect(distance == 0 ? 1 : 0.97, anchor: .leading)
        .animation(.spring(response: 0.58, dampingFraction: 0.85).delay(Double(max(distance, 0)) * 0.032), value: distance)
    }

    private var blur: CGFloat { min(CGFloat(abs(distance)), 5) * 0.9 }
}

/// pure-SwiftUI Canvas active lyric line with pre-rasterized word bitmaps (zero CoreText shaping at 60fps).
/// stays cleanly inside ScrollView/.mask/animations on seeks and rewinds with zero NSView clipping.
private struct ActiveLyricLine: View {
    var line: LyricLine
    var fontSize: CGFloat
    var width: CGFloat
    let np = NowPlaying.shared
    @Environment(\.displayScale) private var displayScale

    private final class CachedLayout {
        struct PlacedWord {
            let word: LyricWord
            let origin: CGPoint
            let size: CGSize
            let dim: CGImage?
            let lit: CGImage?
        }
        let placed: [PlacedWord]
        let height: CGFloat
        let scale: CGFloat
        init(placed: [PlacedWord], height: CGFloat, scale: CGFloat) {
            self.placed = placed; self.height = height; self.scale = scale
        }
    }

    private static let layoutCache = NSCache<NSString, CachedLayout>()

    var body: some View {
        let scale = max(displayScale, 1)
        let measured = Self.measure(line: line, fontSize: fontSize, maxWidth: width, scale: scale)
        let glowPad: CGFloat = 10
        let _ = (np.elapsed, np.timestamp, np.isPlaying, np.rate)
        TimelineView(.animation(minimumInterval: 1 / 60, paused: !np.isPlaying || np.rate <= 0)) { ctx in
            let t = np.position(at: ctx.date)
            let liftMax = fontSize * 0.05
            Canvas(opaque: false, rendersAsynchronously: false) { gctx, _ in
                for item in measured.placed {
                    let p = Self.progress(item.word, t)
                    let lift = liftMax * Self.smooth(p)
                    let pt = CGPoint(x: item.origin.x, y: item.origin.y + glowPad - lift)

                    if p <= 0 {
                        if let cg = item.dim {
                            gctx.draw(Image(decorative: cg, scale: measured.scale), at: pt, anchor: .topLeading)
                        }
                    } else if p >= 1 {
                        if let cg = item.lit {
                            gctx.draw(Image(decorative: cg, scale: measured.scale), at: pt, anchor: .topLeading)
                        }
                    } else {
                        if let cg = item.dim {
                            gctx.draw(Image(decorative: cg, scale: measured.scale), at: pt, anchor: .topLeading)
                        }
                        if let cg = item.lit {
                            let w = item.size.width
                            let h = item.size.height
                            let soft = min(w, fontSize * 0.6)
                            let travel = w + soft
                            let edgeX = pt.x + travel * p - soft

                            gctx.drawLayer { layer in
                                let glow = 0.35 * p * (1 - p) * 4
                                if glow > 0.01 {
                                    layer.addFilter(.shadow(color: .white.opacity(glow), radius: 6))
                                }
                                layer.draw(Image(decorative: cg, scale: measured.scale), at: pt, anchor: .topLeading)

                                layer.blendMode = .destinationIn
                                let pad: CGFloat = 12
                                let maskRect = CGRect(x: pt.x - pad, y: pt.y - pad, width: w + pad * 2, height: h + pad * 2)
                                layer.fill(
                                    Path(maskRect),
                                    with: .linearGradient(
                                        Gradient(colors: [.white, .clear]),
                                        startPoint: CGPoint(x: edgeX, y: pt.y),
                                        endPoint: CGPoint(x: edgeX + soft, y: pt.y)
                                    )
                                )
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: measured.height + glowPad * 2, maxHeight: measured.height + glowPad * 2, alignment: .topLeading)
        .padding(.vertical, -glowPad)
        .accessibilityLabel(line.text)
    }

    private static func progress(_ w: LyricWord, _ t: Double) -> Double {
        guard w.end > w.start else { return t >= w.start ? 1 : 0 }
        return min(max((t - w.start) / (w.end - w.start), 0), 1)
    }

    private static func smooth(_ x: Double) -> CGFloat {
        CGFloat(x * x * (3 - 2 * x))
    }

    private static func renderWord(_ text: String, size: CGSize, font: NSFont, color: NSColor, scale: CGFloat) -> CGImage? {
        let pw = max(1, Int(ceil(size.width * scale)))
        let ph = max(1, Int(ceil(size.height * scale)))
        guard let ctx = CGContext(
            data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(ph))
        ctx.scaleBy(x: scale, y: -scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        (text as NSString).draw(at: .zero, withAttributes: [.font: font, .foregroundColor: color])
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    private static func measure(line: LyricLine, fontSize: CGFloat, maxWidth: CGFloat, scale: CGFloat) -> CachedLayout {
        let key = "\(line.id)|\(line.text)|\(Int((fontSize * 10).rounded()))|\(Int(maxWidth.rounded()))|\(Int((scale * 10).rounded()))" as NSString
        if let hit = layoutCache.object(forKey: key) { return hit }

        let nsFont = NSFont.systemFont(ofSize: fontSize, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: nsFont]
        let dimColor = NSColor.white.withAlphaComponent(0.36)
        let litColor = NSColor.white
        // match the font's real space advance so line wraps and word positions align with SwiftUI Text
        let spacing = (" " as NSString).size(withAttributes: attrs).width
        let lineSpacing = fontSize * 0.08
        let limit = maxWidth > 1 ? maxWidth : .infinity
        let defaultH = ceil(nsFont.ascender - nsFont.descender + nsFont.leading)

        var placed: [CachedLayout.PlacedWord] = []
        placed.reserveCapacity(line.words.count)
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowH: CGFloat = defaultH

        for w in line.words {
            let raw = (w.text as NSString).size(withAttributes: attrs)
            let sz = CGSize(width: ceil(raw.width), height: ceil(raw.height))
            if x > 0 && x + sz.width > limit {
                x = 0
                y += rowH + lineSpacing
                rowH = sz.height
            }
            let dim = renderWord(w.text, size: sz, font: nsFont, color: dimColor, scale: scale)
            let lit = renderWord(w.text, size: sz, font: nsFont, color: litColor, scale: scale)
            placed.append(.init(word: w, origin: CGPoint(x: x, y: y), size: sz, dim: dim, lit: lit))
            x += sz.width + spacing
            rowH = max(rowH, sz.height)
        }
        let result = CachedLayout(placed: placed, height: line.words.isEmpty ? rowH : y + rowH, scale: scale)
        layoutCache.setObject(result, forKey: key)
        return result
    }
}
