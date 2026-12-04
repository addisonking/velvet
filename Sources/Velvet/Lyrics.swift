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
    private let cache = NSCache<NSString, NSString>()

    func clear() {
        task?.cancel()
        lines = []
        state = .idle
    }

    func load(title: String, artist: String, album: String, duration: Double) {
        task?.cancel()
        lines = []
        state = .loading
        task = Task { [weak self] in
            let lrc = await Self.fetch(title: title, artist: artist, album: album, duration: duration)
            guard let self, !Task.isCancelled else { return }
            if let lrc, case let parsed = LRC.parse(lrc), !parsed.isEmpty {
                self.lines = parsed
                self.state = .loaded
            } else {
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

    private static func fetch(title: String, artist: String, album: String, duration: Double) async -> String? {
        let t = TitleCleaner.title(title)
        let a = TitleCleaner.artist(artist)
        guard !t.isEmpty else { return nil }

        var get = URLComponents(string: "https://lrclib.net/api/get")!
        get.queryItems = [.init(name: "track_name", value: t), .init(name: "artist_name", value: a)]
        if !album.isEmpty { get.queryItems?.append(.init(name: "album_name", value: album)) }
        if duration > 0 { get.queryItems?.append(.init(name: "duration", value: String(Int(duration.rounded())))) }
        if let obj = await request(get.url) as? [String: Any], let synced = obj["syncedLyrics"] as? String, !synced.isEmpty {
            return synced
        }

        var search = URLComponents(string: "https://lrclib.net/api/search")!
        search.queryItems = [.init(name: "track_name", value: t), .init(name: "artist_name", value: a)]
        guard let results = await request(search.url) as? [[String: Any]] else { return nil }
        let synced = results.filter { ($0["syncedLyrics"] as? String)?.isEmpty == false }
        let best = synced.min { lhs, rhs in
            let l = abs(((lhs["duration"] as? Double) ?? 0) - duration)
            let r = abs(((rhs["duration"] as? Double) ?? 0) - duration)
            return l < r
        }
        if let best, duration > 0, abs(((best["duration"] as? Double) ?? duration) - duration) > 8 { return nil }
        return best?["syncedLyrics"] as? String
    }

    private static func request(_ url: URL?) async -> Any? {
        guard let url else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Velvet/1.0 (macOS now playing)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}

enum LRC {
    private static let stamp = try! NSRegularExpression(pattern: #"\[(\d+):(\d+(?:\.\d+)?)\]"#)
    private static let wordStamp = try! NSRegularExpression(pattern: #"<(\d+):(\d+(?:\.\d+)?)>"#)

    static func parse(_ text: String) -> [LyricLine] {
        var raw: [(Double, String)] = []
        for line in text.components(separatedBy: .newlines) {
            let ns = line as NSString
            let matches = stamp.matches(in: line, range: NSRange(location: 0, length: ns.length))
            guard let last = matches.last else { continue }
            let body = ns.substring(from: last.range.upperBound).trimmingCharacters(in: .whitespaces)
            for m in matches {
                let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
                let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
                raw.append((min * 60 + sec, body))
            }
        }
        raw.sort { $0.0 < $1.0 }

        var out: [LyricLine] = []
        for (i, entry) in raw.enumerated() {
            let (start, body) = entry
            let nextStart = i + 1 < raw.count ? raw[i + 1].0 : start + 6
            guard !body.isEmpty else { continue }
            let (plain, words) = splitWords(body, start: start, end: nextStart)
            out.append(LyricLine(id: out.count, start: start, end: nextStart, text: plain, words: words))
        }
        return out
    }

    private static func splitWords(_ body: String, start: Double, end: Double) -> (String, [LyricWord]) {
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

        // no word timing: spread the line across a plausible singing duration
        let pieces = body.split(separator: " ").map(String.init)
        let chars = Double(pieces.reduce(0) { $0 + $1.count + 1 })
        let sung = min(end - start, max(1.2, chars * 0.075 + 0.5))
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

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
            let t = np.position(at: ctx.date) + 0.12
            LyricsList(lines: lyrics.lines, current: lyrics.index(at: t), fontSize: fontSize, anchor: anchor)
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

private struct LyricsList: View {
    var lines: [LyricLine]
    var current: Int?
    var fontSize: CGFloat
    var anchor: CGFloat
    @State private var positioned = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: fontSize * 0.85) {
                    Color.clear.frame(height: 400)
                    ForEach(lines) { line in
                        LyricLineView(line: line, distance: distance(line.id), fontSize: fontSize)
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
            withAnimation(.spring(response: 0.7, dampingFraction: 0.86)) {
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
        guard let current else { return id + 1 }
        return id - current
    }
}

private struct LyricLineView: View {
    var line: LyricLine
    var distance: Int
    var fontSize: CGFloat

    var body: some View {
        Group {
            if distance == 0 {
                TimelineView(.animation) { ctx in
                    let t = NowPlaying.shared.position(at: ctx.date) + 0.12
                    WordFlow(spacing: fontSize * 0.26, lineSpacing: fontSize * 0.08) {
                        ForEach(Array(line.words.enumerated()), id: \.offset) { _, word in
                            SungWord(text: word.text, progress: progress(word, t), fontSize: fontSize)
                        }
                    }
                }
            } else {
                Text(line.text)
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundStyle(.white.opacity(distance < 0 ? 0.28 : 0.36))
                    .lineSpacing(fontSize * 0.08)
                    .blur(radius: blur)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .scaleEffect(distance == 0 ? 1 : 0.97, anchor: .leading)
        .animation(.spring(response: 0.6, dampingFraction: 0.85).delay(Double(max(distance, 0)) * 0.035), value: distance)
    }

    private var blur: CGFloat { min(CGFloat(abs(distance)), 5) * 0.9 }

    private func progress(_ w: LyricWord, _ t: Double) -> Double {
        guard w.end > w.start else { return t >= w.start ? 1 : 0 }
        return min(max((t - w.start) / (w.end - w.start), 0), 1)
    }
}

private struct SungWord: View {
    var text: String
    var progress: Double
    var fontSize: CGFloat

    var body: some View {
        let font = Font.system(size: fontSize, weight: .bold)
        Text(text)
            .font(font)
            .foregroundStyle(.white.opacity(0.36))
            .overlay {
                Text(text)
                    .font(font)
                    .foregroundStyle(.white)
                    .shadow(color: .white.opacity(0.35 * progress * (1 - progress) * 4), radius: 6)
                    .mask {
                        GeometryReader { g in
                            let soft = min(g.size.width, fontSize * 0.6)
                            let travel = g.size.width + soft
                            HStack(spacing: 0) {
                                Rectangle().frame(width: g.size.width)
                                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: soft)
                            }
                            .offset(x: travel * progress - travel)
                        }
                    }
            }
            .offset(y: -fontSize * 0.05 * smooth(progress))
    }

    private func smooth(_ x: Double) -> CGFloat { CGFloat(x * x * (3 - 2 * x)) }
}

/// lays words out left to right, wrapping like text
struct WordFlow: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: .unspecified)
                x += s.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].items.isEmpty ? s.width : rows[rows.count - 1].width + spacing + s.width
            if needed > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row())
            }
            var r = rows[rows.count - 1]
            r.width = r.items.isEmpty ? s.width : r.width + spacing + s.width
            r.height = max(r.height, s.height)
            r.items.append(i)
            rows[rows.count - 1] = r
        }
        return rows
    }
}
