import AppKit

/// apple music's animated album covers ("motion artwork"). the catalog api takes the token the
/// music.apple.com web player ships in its own js, and each loop is one fragmented mp4 that we
/// download once and keep in the caches folder, so the lock screen never streams.
@MainActor
enum MotionArtwork {
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let tokenKey = "motionArtworkToken"
    private static var token = UserDefaults.standard.string(forKey: tokenKey)
    /// albums that turned out to have no motion artwork, so we don't ask again this session
    private static var misses = Set<Int>()
    private static var inflight: [String: Task<URL?, Never>] = [:]
    private static let keep = 24

    private static let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.velvet.app").appendingPathComponent("motion")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// local file for the album's square loop, at the smallest size that still covers `minSide`
    static func loop(albumID: Int, minSide: CGFloat) async -> URL? {
        guard !misses.contains(albumID) else { return nil }
        if let cached = cachedFile(albumID) { return cached }
        let key = "\(albumID)"
        if let running = inflight[key] { return await running.value }
        let task = Task { await fetch(albumID: albumID, minSide: minSide) }
        inflight[key] = task
        let url = await task.value
        inflight[key] = nil
        return url
    }

    private static func cachedFile(_ albumID: Int) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        guard let hit = files.first(where: { $0.lastPathComponent.hasPrefix("\(albumID)-") && $0.pathExtension == "mp4" }) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: hit.path)
        return hit
    }

    private static func fetch(albumID: Int, minSide: CGFloat) async -> URL? {
        guard let master = await masterPlaylist(albumID: albumID) else { return nil }
        guard let (variant, side) = await pickVariant(master, minSide: minSide),
              let file = await singleFile(variant) else { return nil }
        let dest = folder.appendingPathComponent("\(albumID)-\(side).mp4")
        guard let (tmp, response) = try? await session.download(from: file),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        try? FileManager.default.removeItem(at: dest)
        guard (try? FileManager.default.moveItem(at: tmp, to: dest)) != nil else { return nil }
        prune()
        return dest
    }

    // MARK: catalog

    private static func masterPlaylist(albumID: Int, retried: Bool = false) async -> URL? {
        guard let token = await validToken(refresh: retried),
              let url = URL(string: "https://amp-api.music.apple.com/v1/catalog/us/albums/\(albumID)?extend=editorialVideo") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
        guard let (data, response) = try? await session.data(for: req),
              let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        // the web token rotates every couple of months; grab a fresh one once
        if status == 401 || status == 403 { return retried ? nil : await masterPlaylist(albumID: albumID, retried: true) }
        guard status == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let attrs = (json["data"] as? [[String: Any]])?.first?["attributes"] as? [String: Any] else { return nil }
        let videos = attrs["editorialVideo"] as? [String: Any] ?? [:]
        let square = (videos["motionDetailSquare"] ?? videos["motionSquareVideo1x1"]) as? [String: Any]
        guard let link = square?["video"] as? String, let master = URL(string: link) else {
            misses.insert(albumID)
            return nil
        }
        return master
    }

    private static func validToken(refresh: Bool) async -> String? {
        if !refresh, let token, let exp = claims(token)?["exp"] as? Double,
           Date(timeIntervalSince1970: exp) > .now.addingTimeInterval(3600) {
            return token
        }
        guard let fresh = await scrapeToken() else { return nil }
        token = fresh
        UserDefaults.standard.set(fresh, forKey: tokenKey)
        return fresh
    }

    private static func scrapeToken() async -> String? {
        guard let html = await text("https://music.apple.com/us/browse"),
              let path = html.firstMatch(of: #/\/assets\/index[^"']*\.js/#).map({ String($0.output) }),
              let js = await text("https://music.apple.com\(path)") else { return nil }
        for m in js.matches(of: #/"(eyJ[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+\.[A-Za-z0-9_\-]+)"/#) {
            let jwt = String(m.output.1)
            if claims(jwt)?["iss"] as? String == "AMPWebPlay" { return jwt }
        }
        return nil
    }

    private static func claims(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: hls

    /// smallest square variant that covers the screen, else the biggest there is
    private static func pickVariant(_ master: URL, minSide: CGFloat) async -> (URL, Int)? {
        guard let body = await text(master.absoluteString) else { return nil }
        let lines = body.components(separatedBy: .newlines)
        var variants: [(url: URL, side: Int, hevc: Bool)] = []
        for (i, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF:") && i + 1 < lines.count {
            guard let res = line.firstMatch(of: #/RESOLUTION=(\d+)x\d+/#), let side = Int(res.output.1),
                  let url = URL(string: lines[i + 1], relativeTo: master)?.absoluteURL else { continue }
            variants.append((url, side, line.contains("hvc1")))
        }
        // hevc is half the size for the same picture, and every mac that runs tahoe decodes it in hardware
        let ranked = variants.sorted { ($0.side, $0.hevc ? 1 : 0) < ($1.side, $1.hevc ? 1 : 0) }
        let pick = ranked.first(where: { CGFloat($0.side) >= minSide && $0.hevc }) ?? ranked.last
        return pick.map { ($0.url, $0.side) }
    }

    /// apple's media playlists are byte ranges of one mp4, so the whole file is the whole loop
    private static func singleFile(_ media: URL) async -> URL? {
        guard let body = await text(media.absoluteString),
              let map = body.firstMatch(of: #/#EXT-X-MAP:URI="([^"]+)"/#) else { return nil }
        let name = String(map.output.1)
        let segments = body.components(separatedBy: .newlines).filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !segments.isEmpty, segments.allSatisfy({ $0 == name }) else { return nil }
        return URL(string: name, relativeTo: media)?.absoluteURL
    }

    // MARK: plumbing

    /// apple serves the web player's page empty without a browser user agent
    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: config)
    }()

    private static func text(_ link: String) async -> String? {
        guard let url = URL(string: link),
              let (data, response) = try? await session.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// loops are ~20-50MB each, so only the most recently shown albums stay on disk
    private static func prune() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(keep) { try? fm.removeItem(at: url) }
    }
}
