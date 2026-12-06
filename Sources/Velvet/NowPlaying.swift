import AppKit
import Observation

/// MediaRemote command ids
enum MRCommand: Int {
    case play = 0, pause = 1, togglePlayPause = 2, stop = 3
    case next = 4, previous = 5
}

@MainActor @Observable
final class NowPlaying {
    static let shared = NowPlaying()

    var title = ""
    var artist = ""
    var album = ""
    var duration: Double = 0
    var elapsed: Double = 0
    var timestamp = Date()
    var rate: Double = 1
    var isPlaying = false
    var isExplicit = false
    var bundleID: String?
    /// MediaRemote commands the current player actually handles. nil = unknown (assume transport works)
    var commands: Set<Int>?

    /// whatever the source app published. it knows the exact release, so it wins unless it's tiny
    var sourceArtwork: NSImage? {
        didSet { sourceIsSmall = sourceArtwork.map { ArtworkProcessing.pixelWidth($0) < 1000 } ?? false }
    }
    /// itunes catalog cover: the fallback for players that publish none, and the hi-res swap for
    /// small player thumbnails when it's the same album
    var catalogArtwork: NSImage?
    private var catalogMatchesAlbum = false
    private var sourceIsSmall = false
    var artwork: NSImage? {
        if let catalogArtwork, catalogMatchesAlbum, sourceIsSmall { return catalogArtwork }
        return sourceArtwork ?? catalogArtwork
    }
    var backdropArtwork: CGImage?
    /// local file of the album's apple music motion artwork loop, when it has one
    var motionArtwork: URL?
    var palette = Palette.fallback
    var artworkVersion = 0

    var hasTrack: Bool { !title.isEmpty }
    /// a track that has stuck around for a moment. sites like x publish short-lived sessions as
    /// videos autoplay and get scrolled away, which would flash the desktop backdrop otherwise
    var isSettled = false
    private var settleTask: Task<Void, Never>?
    var trackKey: String { "\(title)\u{1f}\(artist)" }

    var appName: String? {
        guard let id = bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    private let bridge = MediaBridge()
    private var lastTrackKey = ""
    private var artworkTask: Task<Void, Never>?
    private var motionTask: Task<Void, Never>?
    private var motionAlbum = ""
    /// browsers publish each cover twice (a big and a small copy) and re-send it every few seconds,
    /// so remember what we already show and only take a genuinely new or bigger one
    private var sourceArtworkData: Data?
    private var sourceArtworkWidth = 0.0
    /// the previous song's cover stays up after a track change until the new one shows up, so
    /// there's no flash to the placeholder in between
    private var artworkIsStale = false
    private var staleTask: Task<Void, Never>?

    func start() {
        if let demo = ProcessInfo.processInfo.environment["VELVET_DEMO"] {
            loadDemo(demo)
            return
        }
        bridge.onMessage = { [weak self] msg in self?.apply(msg) }
        bridge.start()
        track { [weak self] in
            _ = Prefs.shared.musicOnly
            self?.bridge.send("refresh")
        }
        track { [weak self] in
            _ = Prefs.shared.motionArtwork
            _ = Prefs.shared.lockScreen
            self?.lookupMotionArtwork()
        }
    }

    private var lastReportedElapsed: Double?

    /// browsers re-send the same elapsed time with a fresh timestamp about half a second after each
    /// real update, which would drag us ~0.5s behind and make lyrics jitter. so we keep our own clock
    /// and only take reports that actually carry new information.
    private func syncClock(elapsed e: Double, at ts: Date, now: Date, predicted: Double, wasPlaying: Bool, isNewTrack: Bool) {
        defer { lastReportedElapsed = e }
        let r = isPlaying ? (rate > 0 ? rate : 1) : 0
        let reported = e + now.timeIntervalSince(ts) * r
        let restamp = lastReportedElapsed.map { abs($0 - e) < 0.001 } ?? false

        if isNewTrack || lastReportedElapsed == nil || abs(reported - predicted) > 1.0 && !restamp {
            // new song, first report, or a real seek: trust it
            elapsed = e
            timestamp = ts
        } else if wasPlaying != isPlaying || restamp {
            // play/pause flip or a stale re-stamp: continue from our own clock
            elapsed = predicted
            timestamp = now
        } else if reported > predicted {
            // small forward correction only; never step backwards for sub-second noise
            elapsed = reported
            timestamp = now
        }
    }

    func position(at date: Date = .now) -> Double {
        guard isPlaying else { return elapsed }
        let p = elapsed + date.timeIntervalSince(timestamp) * (rate > 0 ? rate : 1)
        return duration > 0 ? min(max(p, 0), duration) : max(p, 0)
    }

    /// fake track for screenshots: VELVET_DEMO="title|artist|/path/to/art"
    private func loadDemo(_ spec: String) {
        let parts = spec.components(separatedBy: "|")
        title = parts[0]
        artist = parts.count > 1 ? parts[1] : ""
        let env = ProcessInfo.processInfo.environment
        duration = Double(env["VELVET_DEMO_DUR"] ?? "") ?? 199
        elapsed = Double(env["VELVET_DEMO_AT"] ?? "") ?? 58
        timestamp = .now
        isPlaying = true
        isSettled = true
        if parts.count > 2 { sourceArtwork = NSImage(contentsOfFile: parts[2]) }
        artworkChanged()
        if parts.count <= 2 { lookupCatalogArtwork() }
        album = env["VELVET_DEMO_ALBUM"] ?? ""
        lookupMotionArtwork()
        Lyrics.shared.load(title: title, artist: artist, album: "", duration: 0)
    }

    // MARK: commands

    func togglePlayPause() {
        let now = Date()
        elapsed = position(at: now)
        timestamp = now
        isPlaying.toggle()
        bridge.send("cmd \(MRCommand.togglePlayPause.rawValue)")
    }

    func next() {
        guard canNext else { return }
        bridge.send("cmd \(MRCommand.next.rawValue)")
    }

    func previous() {
        // like every player: restart unless we're near the top
        if position() > 3 || !canPrevious {
            seek(to: 0)
        } else {
            bridge.send("cmd \(MRCommand.previous.rawValue)")
        }
    }

    func seek(to t: Double) {
        guard canSeek else { return }
        elapsed = max(0, min(t, duration))
        timestamp = .now
        bridge.send("seek \(elapsed)")
    }

    private func supports(_ ids: [Int], default fallback: Bool) -> Bool {
        guard let commands else { return fallback }
        return ids.contains { commands.contains($0) }
    }
    var canNext: Bool { supports([4, 17], default: true) }
    var canPrevious: Bool { supports([5, 18], default: true) }
    var canSeek: Bool { supports([24], default: true) && duration > 0 }


    // MARK: bridge messages

    private func apply(_ msg: [String: Any]) {
        guard msg["type"] as? String == "info" else {
            clear()
            return
        }
        let newTitle = msg["Title"] as? String ?? ""
        let newArtist = msg["Artist"] as? String ?? ""
        let newAlbum = msg["Album"] as? String ?? ""
        let newBundle = (msg["parent"] as? String) ?? (msg["bundle"] as? String)
        guard !newTitle.isEmpty, Self.isAllowed(msg, artist: newArtist, album: newAlbum, bundle: newBundle) else {
            clear()
            return
        }
        // snapshot our own clock before this report changes anything
        let now = Date()
        let isNewTrack = "\(newTitle)\u{1f}\(newArtist)" != lastTrackKey
        let wasPlaying = isPlaying
        let predicted = position(at: now)

        title = newTitle
        artist = newArtist
        album = newAlbum
        duration = msg["Duration"] as? Double ?? 0
        isPlaying = msg["playing"] as? Bool ?? false
        rate = msg["PlaybackRate"] as? Double ?? (isPlaying ? 1 : 0)
        isExplicit = (msg["IsExplicitTrack"] as? Bool) ?? false
        bundleID = newBundle
        if let c = msg["commands"] as? [Int] { commands = Set(c) }

        settle()

        if let e = msg["ElapsedTime"] as? Double {
            let ts = (msg["Timestamp"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? now
            syncClock(elapsed: e, at: ts, now: now, predicted: predicted, wasPlaying: wasPlaying, isNewTrack: isNewTrack)
        }

        if trackKey != lastTrackKey {
            lastTrackKey = trackKey
            holdArtwork()
            lookupCatalogArtwork()
            lookupMotionArtwork()
            Lyrics.shared.load(title: title, artist: artist, album: album, duration: duration)
            bridge.send("refresh")
        }

        if let b64 = msg["ArtworkData"] as? String, let data = Data(base64Encoded: b64) {
            let width = msg["ArtworkDataWidth"] as? Double ?? 0
            let isNew = artworkIsStale || data != sourceArtworkData && width >= sourceArtworkWidth
            if isNew, let img = NSImage(data: data) {
                sourceArtworkData = data
                sourceArtworkWidth = width
                if artworkIsStale { catalogArtwork = nil }
                endHold()
                sourceArtwork = img
                // a small thumbnail keeps the catalog lookup going so a hi-res copy can replace it
                if !sourceIsSmall { artworkTask?.cancel() }
                artworkChanged()
            }
        }
    }

    private static let musicApps: Set<String> = [
        "com.apple.Music", "com.spotify.client", "com.tidal.desktop",
        "com.qobuz.QobuzDesktop", "com.amazon.music", "com.soundcloud.desktop",
        "com.deezer.deezer-desktop", "com.roon.Roon", "com.audirvana.Audirvana",
        "com.swinsian.Swinsian", "co.brushedtype.doppler-macos",
        "com.github.th-ch.youtube-music", "com.pear.youtube-music", "app.ytmdesktop.ytmdesktop",
    ]

    private static let videoApps: Set<String> = [
        "com.apple.TV", "com.apple.QuickTimePlayerX", "org.videolan.vlc",
        "com.colliderli.iina", "io.mpv", "com.netflix.Netflix",
        "com.apple.FinalCut", "com.apple.iMovieApp", "com.apple.Preview",
        "com.apple.Photos", "com.apple.Podcasts",
    ]

    /// filters out regular browser videos (16:9 thumbnails, no album) and video apps when musicOnly is enabled
    private static func isAllowed(_ msg: [String: Any], artist: String, album: String, bundle: String?) -> Bool {
        guard Prefs.shared.musicOnly else { return true }
        if let bundle {
            if musicApps.contains(bundle) { return true }
            if videoApps.contains(bundle) { return false }
        }
        if let mediaType = msg["MediaType"] as? String, mediaType.localizedCaseInsensitiveContains("video"), album.isEmpty {
            return false
        }
        guard !artist.isEmpty else { return false }
        if !album.isEmpty { return true }
        // x and other feeds publish square thumbnails too, but only music players have a queue to skip
        if let cmds = msg["commands"] as? [Int], !cmds.contains(MRCommand.next.rawValue), !cmds.contains(MRCommand.previous.rawValue) {
            return false
        }
        if let w = msg["ArtworkDataWidth"] as? Double, let h = msg["ArtworkDataHeight"] as? Double, w > 0, h > 0 {
            return abs(w / h - 1.0) < 0.15
        }
        return false
    }

    private func settle() {
        guard !isSettled, settleTask == nil else { return }
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, !Task.isCancelled else { return }
            self.settleTask = nil
            if self.hasTrack { self.isSettled = true }
        }
    }

    private func clear() {
        settleTask?.cancel()
        settleTask = nil
        if isSettled { isSettled = false }
        guard hasTrack else { return }
        title = ""; artist = ""; album = ""
        duration = 0; elapsed = 0; isPlaying = false
        sourceArtwork = nil; catalogArtwork = nil; catalogMatchesAlbum = false
        motionTask?.cancel(); motionArtwork = nil; motionAlbum = ""
        sourceArtworkData = nil; sourceArtworkWidth = 0
        endHold()
        lastTrackKey = ""
        artworkChanged()
        Lyrics.shared.clear()
    }

    private func lookupCatalogArtwork() {
        artworkTask?.cancel()
        let t = title, a = artist, al = album
        artworkTask = Task { [weak self] in
            guard let hit = await ArtworkCatalog.lookup(title: t, artist: a, album: al) else { return }
            guard let self, !Task.isCancelled, self.title == t, self.artist == a else { return }
            if self.artworkIsStale { self.sourceArtwork = nil }
            self.endHold()
            self.catalogArtwork = hit.image
            self.catalogMatchesAlbum = hit.albumMatched
            self.artworkChanged()
        }
    }

    /// motion artwork is per album, so a loop keeps playing across tracks of the same record
    private func lookupMotionArtwork() {
        motionTask?.cancel()
        let prefs = Prefs.shared
        guard prefs.motionArtwork, prefs.lockScreen, hasTrack, !album.isEmpty else {
            motionArtwork = nil
            motionAlbum = ""
            return
        }
        if album != motionAlbum { motionArtwork = nil }
        motionAlbum = album
        let t = title, a = artist, al = album
        let minSide = NSScreen.lockArtwork.map { $0.frame.height * $0.backingScaleFactor * 1.04 } ?? 1500
        motionTask = Task { [weak self] in
            // only the album the player named, so a compilation's video never shows up by mistake
            guard let match = await ArtworkCatalog.match(title: t, artist: a, album: al), match.albumMatched,
                  let loop = await MotionArtwork.loop(albumID: match.albumID, minSide: minSide) else {
                guard let self, !Task.isCancelled, self.album == al else { return }
                self.motionArtwork = nil
                return
            }
            guard let self, !Task.isCancelled, self.title == t, self.artist == a else { return }
            if self.motionArtwork != loop { self.motionArtwork = loop }
        }
    }

    private func holdArtwork() {
        sourceArtworkData = nil
        sourceArtworkWidth = 0
        staleTask?.cancel()
        guard artwork != nil else { return }
        artworkIsStale = true
        // nothing new turned up, so stop pretending the old cover belongs to this song
        staleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.artworkIsStale else { return }
            self.endHold()
            self.sourceArtwork = nil
            self.catalogArtwork = nil
            self.artworkChanged()
        }
    }

    private func endHold() {
        artworkIsStale = false
        staleTask?.cancel()
        staleTask = nil
    }

    private func artworkChanged() {
        artworkVersion += 1
        guard let art = artwork else {
            backdropArtwork = nil
            palette = .fallback
            return
        }
        let version = artworkVersion
        Task.detached(priority: .userInitiated) {
            let field = ArtworkProcessing.colorField(art)
            let palette = ArtworkProcessing.palette(art)
            await MainActor.run {
                guard NowPlaying.shared.artworkVersion == version else { return }
                NowPlaying.shared.backdropArtwork = field
                NowPlaying.shared.palette = palette
            }
        }
    }
}

/// talks to the perl-hosted MediaRemote bridge
@MainActor
final class MediaBridge {
    var onMessage: (([String: Any]) -> Void)?
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var restarts = 0

    private static let script = """
    use DynaLoader;
    my $lib = DynaLoader::dl_load_file($ARGV[0], 0) or die DynaLoader::dl_error();
    my $sym = DynaLoader::dl_find_symbol($lib, "velvet_main") or die "velvet_main missing";
    DynaLoader::dl_install_xsub("main::velvet_main", $sym)->();
    """

    func start() {
        guard let dylib = Bundle.main.url(forResource: "VelvetBridge", withExtension: "dylib") else {
            NSLog("velvet: VelvetBridge.dylib missing from bundle")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = ["-e", Self.script, dylib.path]
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.standardError
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard !chunk.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(chunk) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.restartLater() }
        }
        do {
            try p.run()
            process = p
            input = inp.fileHandleForWriting
        } catch {
            NSLog("velvet: bridge failed to launch: \(error)")
        }
    }

    func send(_ line: String) {
        guard let input else { return }
        try? input.write(contentsOf: Data((line + "\n").utf8))
    }

    private func consume(_ chunk: Data) {
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            onMessage?(obj)
        }
    }

    private func restartLater() {
        process = nil
        input = nil
        buffer.removeAll()
        restarts += 1
        let delay = min(Double(restarts), 10)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.start() }
    }
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite else { return "0:00" }
    let s = Int(t.rounded(.down))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}
