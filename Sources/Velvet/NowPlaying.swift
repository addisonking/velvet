import AppKit
import CoreAudio
import Observation

/// MediaRemote command ids
enum MRCommand: Int {
    case play = 0, pause = 1, togglePlayPause = 2, stop = 3
    case next = 4, previous = 5
}

struct BridgeMessage: @unchecked Sendable {
    let info: [String: Any]
    let artwork: DecodedArtwork?
    let artworkLength: Int
    let artworkHash: UInt64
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
    /// a new track that arrived unconfirmed (no album, no cover size yet) while a settled track
    /// is up. browsers send such a provisional title ~0.5s before the full metadata that gets it
    /// filtered out, so it waits here instead of displacing the settled track first
    private var candidateKey = ""
    private var candidateDue = false
    private var candidateTask: Task<Void, Never>?
    /// expires a track held behind a filtered video once its duration runs out
    private var heldExpiryTask: Task<Void, Never>?
    var trackKey: String { "\(title)\u{1f}\(artist)" }

    private static var appNameCache: [String: String] = [:]
    var appName: String? {
        guard let id = bundleID else { return nil }
        if let cached = Self.appNameCache[id] { return cached.isEmpty ? nil : cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            Self.appNameCache[id] = ""
            return nil
        }
        let name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        Self.appNameCache[id] = name
        return name
    }

    private let bridge = MediaBridge()
    private var lastTrackKey = ""
    private var lastAlbumKey = ""
    private var artworkTask: Task<Void, Never>?
    private var motionTask: Task<Void, Never>?
    private var motionAlbum = ""
    /// browsers publish each cover twice (a big and a small copy) and re-send it every few seconds,
    /// so remember what we already show and only take a genuinely new or bigger one
    private var sourceArtworkHash: UInt64 = 0
    private var sourceArtworkLength = 0
    private var sourceArtworkWidth = 0.0
    /// set when Swift drops a cover (clear or 4s hold timeout) so we ask the bridge once if it sends ArtworkSame
    private var needsArtRefresh = false
    /// the previous song's cover stays up after a track change until the new one shows up, so
    /// there's no flash to the placeholder in between
    private var artworkIsStale = false
    private var staleTask: Task<Void, Never>?

    func start() {
        LockMetalRenderer.warmUp()
        if let demo = ProcessInfo.processInfo.environment["VELVET_DEMO"] {
            loadDemo(demo)
            return
        }
        bridge.onMessage = { [weak self] msg in self?.apply(msg) }
        bridge.start()
        observeAudioRouteChanges()
        track { [weak self] in
            let on = Prefs.shared.musicOnly
            self?.bridge.send("musicOnly \(on ? 1 : 0)")
        }
        track { [weak self] in
            _ = Prefs.shared.motionArtwork
            _ = Prefs.shared.lockScreen
            self?.lookupMotionArtwork()
        }
    }

    private var lastReportedElapsed: Double?
    private var lastReportedTimestamp: Date?
    private var lastReportedAt: Date?
    private var routeChangedAt: Date?
    private var routeRefreshTask: Task<Void, Never>?

    private func observeAudioRouteChanges() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            MainActor.assumeIsolated {
                AudioOutputs.shared.reload()
                self?.handleAudioRouteChange()
            }
        }
    }

    private func handleAudioRouteChange() {
        routeChangedAt = Date()
        routeRefreshTask?.cancel()
        guard hasTrack else { return }
        // AirPods handoff/reconnect stalls audio briefly before MediaRemote publishes a settled anchor;
        // re-query after the route settles so lyrics lock back onto the player clock
        routeRefreshTask = Task { [weak self] in
            for delay in [500, 1000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard let self, !Task.isCancelled, self.hasTrack else { return }
                self.bridge.send("refresh")
            }
        }
    }

    /// browsers re-send the same elapsed time with a fresh timestamp about half a second after each
    /// real update, which would drag us ~0.5s behind and make lyrics jitter. so we keep our own clock
    /// and only take reports that actually carry new information.
    private func syncClock(elapsed e: Double, at ts: Date, now: Date, predicted: Double, wasPlaying: Bool, isNewTrack: Bool) {
        defer {
            lastReportedElapsed = e
            lastReportedTimestamp = ts
            lastReportedAt = now
        }
        let r = isPlaying ? (rate > 0 ? rate : 1) : 0
        let reported = e + now.timeIntervalSince(ts) * r
        let drift = abs(reported - predicted)
        let elapsedDelta = lastReportedElapsed.map { abs($0 - e) } ?? .infinity
        // only treat as a browser restamp if it repeats the same elapsed shortly after with small drift;
        // a rewind back to 0:00 (or any >1.5s jump with a new timestamp) is a real seek, never a restamp
        let recent = lastReportedAt.map { now.timeIntervalSince($0) < 2.0 } ?? false
        let sameElapsed = elapsedDelta < 0.05
        let sameAnchor = sameElapsed && (lastReportedTimestamp.map { abs($0.timeIntervalSince(ts)) < 0.01 } ?? false)
        let restamp = recent && drift < 1.5 && sameElapsed
        let postRouteChange = routeChangedAt.map { now.timeIntervalSince($0) < 3.5 } ?? false
        let freshTimestamp = now.timeIntervalSince(ts) < 2.0 && (lastReportedTimestamp.map { ts > $0 } ?? true)

        if isNewTrack || lastReportedElapsed == nil || (drift > 1.2 && !restamp && !sameAnchor) {
            // new song, first report, or a real seek/rewind: trust it
            elapsed = e
            timestamp = ts
        } else if postRouteChange && ((!sameElapsed && drift > 0.15) || (freshTimestamp && drift > 0.25)) {
            // audio route handoff (e.g. AirPods switching devices) can stall playback briefly; re-lock to the player
            elapsed = e
            timestamp = ts
        } else if wasPlaying != isPlaying && !sameElapsed {
            // play/pause flip with a fresh elapsed value: lock directly to the player's anchor
            elapsed = e
            timestamp = ts
        } else if wasPlaying != isPlaying || restamp || sameAnchor {
            // play/pause flip with stale anchor, or a browser restamp: continue from our own clock
            elapsed = predicted
            timestamp = now
        } else if elapsedDelta > 0.3 && drift > 0.35 {
            // genuinely new elapsed that drifted either way (e.g. buffering or audio stall without a route event)
            elapsed = e
            timestamp = ts
        } else if !sameElapsed && reported - predicted > 0.15 {
            // small forward correction only; never step backwards for tiny browser jitter
            elapsed = reported
            timestamp = now
        }
    }

    func position(at date: Date = .now) -> Double {
        guard isPlaying, rate > 0 else { return elapsed }
        let p = elapsed + date.timeIntervalSince(timestamp) * rate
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
        if parts.count > 2, let data = try? Data(contentsOf: URL(fileURLWithPath: parts[2])),
           let decoded = ArtworkProcessing.decode(data: data) {
            sourceArtwork = decoded.image
        } else if parts.count > 2 {
            sourceArtwork = NSImage(contentsOfFile: parts[2])
        }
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
        let now = Date()
        elapsed = max(0, min(t, duration))
        timestamp = now
        lastReportedElapsed = elapsed
        lastReportedTimestamp = now
        lastReportedAt = now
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

    func apply(_ event: BridgeMessage) {
        let msg = event.info
        guard msg["type"] as? String == "info" else {
            clear()
            return
        }
        let newTitle = msg["Title"] as? String ?? ""
        let newArtist = msg["Artist"] as? String ?? ""
        let newAlbum = msg["Album"] as? String ?? ""
        let newBundle = (msg["parent"] as? String) ?? (msg["bundle"] as? String)
        let incomingKey = "\(newTitle)\u{1f}\(newArtist)"
        guard !newTitle.isEmpty, Self.isAllowed(msg, artist: newArtist, album: newAlbum, bundle: newBundle) else {
            // an unmuted browser video stole now playing from the music player, which keeps
            // playing behind it but never reclaims the origin until its play state cycles.
            // the filtered player is invisible to velvet either way, so a playing settled track
            // stays up instead of blanking until that cycle, expiring once its duration runs out.
            // a paused track, and the filtered track reclassifying itself, still clear as before
            if !newTitle.isEmpty, hasTrack, isSettled, isPlaying, incomingKey != trackKey {
                let r = rate > 0 ? rate : 1
                let unclamped = elapsed + Date().timeIntervalSince(timestamp) * r
                if duration <= 0 || unclamped < duration + 2 {
                    if incomingKey == candidateKey { clearCandidate() }
                    if duration > 0 { scheduleHeldExpiry(in: (duration - unclamped + 2) / r) }
                    return
                }
            }
            clear()
            return
        }
        // snapshot our own clock before this report changes anything
        let now = Date()
        let isNewTrack = incomingKey != lastTrackKey
        let wasPlaying = isPlaying
        let predicted = position(at: now)
        let confirmed = Self.isConfirmedMusic(msg, artist: newArtist, album: newAlbum, bundle: newBundle)

        // an unconfirmed new track doesn't displace the settled one yet: it may be the
        // provisional first publish of a feed video whose full metadata filters it out ~0.5s
        // later. a confirming publish applies it at once; one that never confirms applies
        // when its candidate window expires (see holdCandidate)
        let candidateIsDue = incomingKey == candidateKey && candidateDue
        if isSettled, isNewTrack, !confirmed, !candidateIsDue {
            holdCandidate(incomingKey)
            return
        }
        if !candidateKey.isEmpty { clearCandidate() }
        cancelHeldExpiry()

        title = newTitle
        artist = newArtist
        album = newAlbum
        duration = msg["Duration"] as? Double ?? 0
        isPlaying = msg["playing"] as? Bool ?? false
        if let r = msg["PlaybackRate"] as? Double {
            rate = r
        } else {
            rate = isPlaying ? 1 : 0
        }
        isExplicit = (msg["IsExplicitTrack"] as? Bool) ?? false
        bundleID = newBundle
        if let c = msg["commands"] as? [Int] { commands = Set(c) }

        settle(instant: confirmed, isNewTrack: isNewTrack)

        if let e = msg["ElapsedTime"] as? Double {
            let ts = (msg["Timestamp"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? now
            syncClock(elapsed: e, at: ts, now: now, predicted: predicted, wasPlaying: wasPlaying, isNewTrack: isNewTrack)
        }

        let newAlbumKey = newAlbum.isEmpty ? "" : "\(newArtist)\u{1f}\(newAlbum)"
        let sameAlbum = !newAlbumKey.isEmpty && newAlbumKey == lastAlbumKey
        let artSame = (msg["ArtworkSame"] as? Bool) == true

        if trackKey != lastTrackKey {
            lastTrackKey = trackKey
            lastAlbumKey = newAlbumKey
            if sameAlbum && artSame && artwork != nil {
                // identical cover bytes (same album): keep existing artwork/backdrop/palette with zero work
                endHold()
            } else if sameAlbum && catalogArtwork != nil && catalogMatchesAlbum {
                // same album with cached hi-res cover: keep it up seamlessly without marking stale
                sourceArtworkHash = 0
                sourceArtworkLength = 0
                sourceArtworkWidth = 0
                endHold()
            } else {
                holdArtwork()
                lookupCatalogArtwork()
            }
            lookupMotionArtwork()
            Lyrics.shared.load(title: title, artist: artist, album: album, duration: duration)
        } else if sameAlbum && artSame && artworkIsStale && sourceArtwork != nil {
            // bridge confirmed the cover is identical to the held cover
            endHold()
        }

        if artSame && sourceArtwork == nil && needsArtRefresh {
            needsArtRefresh = false
            bridge.send("refresh")
        }

        if let decoded = event.artwork {
            needsArtRefresh = false
            let width = max(msg["ArtworkDataWidth"] as? Double ?? 0, Double(decoded.pixelWidth))
            let different = event.artworkHash != sourceArtworkHash || event.artworkLength != sourceArtworkLength
            let isNew = artworkIsStale || (different && width >= sourceArtworkWidth)
            if isNew {
                sourceArtworkHash = event.artworkHash
                sourceArtworkLength = event.artworkLength
                sourceArtworkWidth = width
                if artworkIsStale && !sameAlbum {
                    catalogArtwork = nil
                    catalogMatchesAlbum = false
                }
                endHold()
                sourceArtwork = decoded.image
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

    private static func hasSquareArtwork(_ msg: [String: Any]) -> Bool? {
        guard let w = msg["ArtworkDataWidth"] as? Double,
              let h = msg["ArtworkDataHeight"] as? Double, w > 0, h > 0 else { return nil }
        return abs(w / h - 1.0) < 0.15
    }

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
        let cmds = msg["commands"] as? [Int]
        let hasQueue = cmds.map { $0.contains(MRCommand.next.rawValue) || $0.contains(MRCommand.previous.rawValue) } ?? false
        guard hasQueue else { return false }
        if let square = hasSquareArtwork(msg) {
            return square
        }
        // chromium sends title+artist+queue commands ~500ms before artwork dimensions arrive;
        // accept provisionally while waiting so browser players don't stall or drop the desktop
        return true
    }

    /// confirmed music players never need the 1.5s anti-scroll-flash settle wait
    private static func isConfirmedMusic(_ msg: [String: Any], artist: String, album: String, bundle: String?) -> Bool {
        if let bundle, musicApps.contains(bundle) { return true }
        if !artist.isEmpty && !album.isEmpty { return true }
        let cmds = msg["commands"] as? [Int]
        let hasQueue = cmds.map { $0.contains(MRCommand.next.rawValue) || $0.contains(MRCommand.previous.rawValue) } ?? false
        if !artist.isEmpty && hasQueue && hasSquareArtwork(msg) == true { return true }
        return false
    }

    private func settle(instant: Bool, isNewTrack: Bool) {
        if instant {
            settleTask?.cancel()
            settleTask = nil
            if !isSettled && hasTrack { isSettled = true }
            return
        }
        if isNewTrack && !isSettled {
            settleTask?.cancel()
            settleTask = nil
        }
        guard !isSettled, settleTask == nil else { return }
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled else { return }
            self.settleTask = nil
            if self.hasTrack { self.isSettled = true }
        }
    }

    /// park an unconfirmed new track for one settle window. expiry refreshes the bridge so the
    /// still-current publish comes back marked due and applies normally
    private func holdCandidate(_ key: String) {
        guard key != candidateKey else { return }
        candidateKey = key
        candidateDue = false
        candidateTask?.cancel()
        candidateTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard let self, !Task.isCancelled, self.candidateKey == key else { return }
            self.candidateDue = true
            self.bridge.send("refresh")
        }
    }

    private func clearCandidate() {
        candidateKey = ""
        candidateDue = false
        candidateTask?.cancel()
        candidateTask = nil
    }

    private func scheduleHeldExpiry(in seconds: Double) {
        guard heldExpiryTask == nil else { return }
        let key = trackKey
        heldExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(seconds, 0)))
            guard let self, !Task.isCancelled, self.trackKey == key else { return }
            self.heldExpiryTask = nil
            self.clear()
        }
    }

    private func cancelHeldExpiry() {
        heldExpiryTask?.cancel()
        heldExpiryTask = nil
    }

    private func clear() {
        settleTask?.cancel()
        settleTask = nil
        clearCandidate()
        cancelHeldExpiry()
        if isSettled { isSettled = false }
        guard hasTrack else { return }
        if sourceArtwork != nil { needsArtRefresh = true }
        title = ""; artist = ""; album = ""
        duration = 0; elapsed = 0; isPlaying = false
        sourceArtwork = nil; catalogArtwork = nil; catalogMatchesAlbum = false
        motionTask?.cancel(); motionArtwork = nil; motionAlbum = ""
        sourceArtworkHash = 0; sourceArtworkLength = 0; sourceArtworkWidth = 0
        endHold()
        lastTrackKey = ""
        lastAlbumKey = ""
        lastReportedElapsed = nil
        lastReportedTimestamp = nil
        lastReportedAt = nil
        artworkChanged()
        Lyrics.shared.clear()
    }

    private func lookupCatalogArtwork() {
        artworkTask?.cancel()
        let t = title, a = artist, al = album
        let side = ArtworkCatalog.targetArtworkSide()
        artworkTask = Task { [weak self] in
            guard let hit = await ArtworkCatalog.lookup(title: t, artist: a, album: al, targetSide: side) else { return }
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
        let side = ArtworkCatalog.targetArtworkSide()
        let minSide = NSScreen.lockArtwork.map { $0.frame.height * $0.backingScaleFactor * 1.04 } ?? 1500
        motionTask = Task { [weak self] in
            // only the album the player named, so a compilation's video never shows up by mistake
            guard let match = await ArtworkCatalog.match(title: t, artist: a, album: al, targetSide: side), match.albumMatched,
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
        sourceArtworkHash = 0
        sourceArtworkLength = 0
        sourceArtworkWidth = 0
        staleTask?.cancel()
        guard artwork != nil else { return }
        artworkIsStale = true
        // nothing new turned up, so stop pretending the old cover belongs to this song
        staleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, !Task.isCancelled, self.artworkIsStale else { return }
            self.endHold()
            if self.sourceArtwork != nil { self.needsArtRefresh = true }
            self.sourceArtwork = nil
            self.catalogArtwork = nil
            self.catalogMatchesAlbum = false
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
        guard let art = artwork, let cg = ArtworkProcessing.cgImage(art) else {
            backdropArtwork = nil
            palette = .fallback
            return
        }
        let version = artworkVersion
        Task.detached(priority: .userInitiated) {
            let (field, palette) = ArtworkProcessing.colorFieldAndPalette(cg)
            await MainActor.run {
                guard NowPlaying.shared.artworkVersion == version else { return }
                NowPlaying.shared.backdropArtwork = field
                NowPlaying.shared.palette = palette
            }
        }
    }
}

/// talks to the perl-hosted MediaRemote bridge using zero-base64 VLV1 binary framing
/// with all IO, JSON parsing, and image decoding off the main thread.
@MainActor
final class MediaBridge {
    var onMessage: ((BridgeMessage) -> Void)?
    private var process: Process?
    private var input: FileHandle?
    private var outputHandle: FileHandle?
    private var restarts = 0
    private let ioQueue = DispatchQueue(label: "velvet.bridge.io", qos: .userInteractive)
    private let parser = BridgeStreamParser()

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

        let parser = self.parser
        let queue = self.ioQueue
        let readHandle = out.fileHandleForReading
        queue.async { parser.reset() }
        readHandle.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard !chunk.isEmpty else {
                h.readabilityHandler = nil
                return
            }
            queue.async {
                let messages = parser.consume(chunk)
                guard !messages.isEmpty else { return }
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.restarts = 0
                    for m in messages { self.onMessage?(m) }
                }
            }
        }
        p.terminationHandler = { [weak self] _ in
            readHandle.readabilityHandler = nil
            DispatchQueue.main.async { self?.restartLater() }
        }
        do {
            try p.run()
            process = p
            input = inp.fileHandleForWriting
            outputHandle = readHandle
        } catch {
            readHandle.readabilityHandler = nil
            NSLog("velvet: bridge failed to launch: \(error)")
            restartLater()
        }
    }

    func send(_ line: String) {
        guard let input else { return }
        let data = Data((line + "\n").utf8)
        ioQueue.async { try? input.write(contentsOf: data) }
    }

    private func restartLater() {
        outputHandle?.readabilityHandler = nil
        outputHandle = nil
        process = nil
        input = nil
        ioQueue.async { [parser] in parser.reset() }
        restarts += 1
        let delay = min(Double(restarts), 10)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.start() }
    }
}

/// runs exclusively on MediaBridge.ioQueue
private final class BridgeStreamParser: @unchecked Sendable {
    private static let magic: UInt32 = 0x31564C56 // "VLV1"
    private static let magicBytes = Data([0x56, 0x4C, 0x56, 0x31])
    private static let maxJsonLen = 1_048_576
    private static let maxArtLen = 32 * 1024 * 1024
    private var buffer = Data()
    private var readOffset = 0

    func reset() {
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
    }

    func consume(_ chunk: Data) -> [BridgeMessage] {
        if readOffset > 0 && readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        buffer.append(chunk)
        var out: [BridgeMessage] = []

        while true {
            let avail = buffer.count - readOffset
            guard avail >= 12 else { break }

            let m = readU32(at: readOffset)
            if m == Self.magic {
                let jsonLen = Int(readU32(at: readOffset + 4))
                let artLen = Int(readU32(at: readOffset + 8))
                guard jsonLen > 0, jsonLen <= Self.maxJsonLen, artLen >= 0, artLen <= Self.maxArtLen else {
                    // corrupt header: advance past magic and resync
                    readOffset += 4
                    continue
                }
                let total = 12 + jsonLen + artLen
                guard avail >= total else { break }

                let jsonSlice = buffer.subdata(in: (readOffset + 12)..<(readOffset + 12 + jsonLen))
                let artSlice = artLen > 0 ? buffer.subdata(in: (readOffset + 12 + jsonLen)..<(readOffset + total)) : nil
                readOffset += total

                if let obj = try? JSONSerialization.jsonObject(with: jsonSlice) as? [String: Any] {
                    if let artSlice {
                        let decoded = ArtworkProcessing.decode(data: artSlice)
                        out.append(BridgeMessage(info: obj, artwork: decoded, artworkLength: artSlice.count, artworkHash: Self.fastHash(artSlice)))
                    } else {
                        out.append(BridgeMessage(info: obj, artwork: nil, artworkLength: 0, artworkHash: 0))
                    }
                }
            } else if buffer[readOffset] == 0x7B { // '{' — newline-delimited JSON fallback
                let sub = buffer[readOffset...]
                guard let nl = sub.firstIndex(of: 0x0A) else { break }
                let line = buffer[readOffset..<nl]
                readOffset = nl + 1
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    if let b64 = obj["ArtworkData"] as? String, let data = Data(base64Encoded: b64) {
                        let decoded = ArtworkProcessing.decode(data: data)
                        out.append(BridgeMessage(info: obj, artwork: decoded, artworkLength: data.count, artworkHash: Self.fastHash(data)))
                    } else {
                        out.append(BridgeMessage(info: obj, artwork: nil, artworkLength: 0, artworkHash: 0))
                    }
                }
            } else {
                // resync forward to next VLV1 magic header
                let searchRange = (readOffset + 1)..<buffer.count
                if let found = buffer.range(of: Self.magicBytes, in: searchRange) {
                    readOffset = found.lowerBound
                } else {
                    // keep last 3 bytes in case VLV1 spans chunks
                    readOffset = max(readOffset, buffer.count - 3)
                    break
                }
            }
        }

        if readOffset > 65536 {
            buffer.removeSubrange(0..<readOffset)
            readOffset = 0
        } else if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        return out
    }

    private func readU32(at offset: Int) -> UInt32 {
        buffer.withUnsafeBytes { raw in
            let p = raw.baseAddress!.advanced(by: offset)
            return UInt32(p.load(as: UInt8.self))
                | (UInt32(p.load(fromByteOffset: 1, as: UInt8.self)) << 8)
                | (UInt32(p.load(fromByteOffset: 2, as: UInt8.self)) << 16)
                | (UInt32(p.load(fromByteOffset: 3, as: UInt8.self)) << 24)
        }
    }

    private static func fastHash(_ data: Data) -> UInt64 {
        var h: UInt64 = 14695981039346656037 ^ UInt64(data.count)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let n = data.count
            let words = n / 8
            for i in 0..<words {
                let w = base.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)
                h ^= w
                h &*= 1099511628211
            }
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in (words * 8)..<n {
                h ^= UInt64(bytes[i])
                h &*= 1099511628211
            }
        }
        return h
    }
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite else { return "0:00" }
    let s = Int(t.rounded(.down))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}
