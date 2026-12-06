import AppKit
import AVFoundation
import Collaboration
import IOKit.pwr_mgt
import SwiftUI

/// private SkyLight calls that put a window in a space ordered above the lock screen.
enum SkyLight {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SpaceCreate = @convention(c) (Int32, Int32, UnsafeRawPointer?) -> UInt64
    private typealias SpaceSetAbsoluteLevel = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias ShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindows = @convention(c) (Int32, UInt64, CFArray, Int32) -> Int32

    private static let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)

    private static func fn<T>(_ name: String, as: T.Type) -> T? {
        guard let handle, let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    private static var space: UInt64 = 0
    private static var connection: Int32 = 0

    /// moves the window into our above-lock-screen space. returns false if SkyLight isn't cooperating.
    @discardableResult
    static func promote(_ window: NSWindow) -> Bool {
        guard let main = fn("SLSMainConnectionID", as: MainConnection.self),
              let create = fn("SLSSpaceCreate", as: SpaceCreate.self),
              let level = fn("SLSSpaceSetAbsoluteLevel", as: SpaceSetAbsoluteLevel.self),
              let show = fn("SLSShowSpaces", as: ShowSpaces.self),
              let add = fn("SLSSpaceAddWindowsAndRemoveFromSpaces", as: AddWindows.self) else { return false }
        if space == 0 {
            connection = main()
            space = create(connection, 1, nil)
            // 400 = kSLSSpaceAbsoluteLevelNotificationCenterAtScreenLock, above the lock screen shield
            _ = level(connection, space, 400)
            _ = show(connection, [NSNumber(value: space)] as CFArray)
        }
        _ = add(connection, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)
        return true
    }
}

@MainActor
final class LockScreenController {
    private let prefs = Prefs.shared
    private let np = NowPlaying.shared
    private var panels: [OverlayPanel] = []
    private var preview = false
    private(set) var locked = false
    private var wakeAssertion: IOPMAssertionID = 0
    private var wakeTimer: Timer?

    init() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didLock() }
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didUnlock() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.locked, !self.panels.isEmpty else { return }
                self.updateDisplayWake(resetTimer: true)
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                LockArtworkCache.clear()
                self.prerender()
                guard !self.panels.isEmpty else { return }
                self.show(preview: self.preview)
            }
        }
        track { [weak self] in
            guard let self else { return }
            _ = (self.np.artwork, self.prefs.lockScreen, self.prefs.lockDisplay)
            self.prerender()
        }
        track { [weak self] in
            guard let self else { return }
            _ = (self.np.hasTrack, self.np.isPlaying, self.prefs.lockLinger)
            self.updateDisplayWake(resetTimer: false)
        }
    }

    deinit {
        if wakeAssertion != 0 { IOPMAssertionRelease(wakeAssertion) }
    }

    private func updateDisplayWake(resetTimer: Bool) {
        let shouldHold = locked && !preview && !panels.isEmpty && np.hasTrack && np.isPlaying && prefs.lockLinger != .off
        guard shouldHold else {
            releaseDisplayWake()
            return
        }
        if wakeAssertion == 0 {
            var id: IOPMAssertionID = 0
            let res = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Velvet lock screen artwork" as CFString,
                &id
            )
            if res == kIOReturnSuccess { wakeAssertion = id }
        }
        let seconds = prefs.lockLinger.rawValue
        if seconds <= 0 {
            wakeTimer?.invalidate()
            wakeTimer = nil
        } else if resetTimer || wakeTimer == nil {
            wakeTimer?.invalidate()
            wakeTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(seconds), repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseDisplayWake() }
            }
        }
    }

    private func releaseDisplayWake() {
        wakeTimer?.invalidate()
        wakeTimer = nil
        if wakeAssertion != 0 {
            IOPMAssertionRelease(wakeAssertion)
            wakeAssertion = 0
        }
    }

    private var prerenderTask: Task<Void, Never>?

    /// renders the lock artwork ahead of time, so locking only has to put up a finished image
    private func prerender() {
        prerenderTask?.cancel()
        guard prefs.lockScreen, let art = np.artwork, let screen = NSScreen.lockArtwork else { return }
        let size = screen.frame.size, scale = screen.backingScaleFactor
        prerenderTask = Task { _ = await LockArtworkCache.render(art, size: size, scale: scale) }
    }

    private func didLock() {
        locked = true
        guard prefs.lockScreen, np.hasTrack else { return }
        show(preview: false)
    }

    private func didUnlock() {
        locked = false
        releaseDisplayWake()
        hide()
    }

    /// shows the lock screen layout on the desktop, so you can see it without locking
    func showPreview() {
        guard np.hasTrack else { NSSound.beep(); return }
        show(preview: true)
    }

    private func show(preview: Bool) {
        panels.forEach { $0.orderOut(nil) }
        panels = []
        self.preview = preview
        for screen in NSScreen.screens {
            let p = OverlayPanel(frame: screen.frame)
            p.allowsKey = preview
            p.level = preview ? .screenSaver : NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            p.contentView = FirstMouseHostingView(rootView: LockScreenView(isMain: screen == NSScreen.lockArtwork, onDismiss: { [weak self] in self?.hide() }))
            p.setFrame(screen.frame, display: true)
            p.alphaValue = 0
            if !preview { SkyLight.promote(p) }
            p.orderFrontRegardless()
            if preview { p.makeKey() }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.45; p.animator().alphaValue = 1 }
            panels.append(p)
        }
        WaveformDemand.shared.lockScreen = true
        updateDisplayWake(resetTimer: true)
    }

    func hide() {
        WaveformDemand.shared.lockScreen = false
        releaseDisplayWake()
        let old = panels
        panels = []
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            old.forEach { $0.animator().alphaValue = 0 }
        }, completionHandler: {
            old.forEach {
                $0.orderOut(nil)
                $0.contentView = nil
            }
        })
    }
}

// layout measured from the reference at 1512 × 949 and kept proportional
struct LockScreenView: View {
    var isMain: Bool
    var onDismiss: () -> Void
    let np = NowPlaying.shared
    let prefs = Prefs.shared

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let s = min(w / 1512, h / 949)
            let art = max(min((w * 0.255).rounded(), (h * 0.40).rounded()), M.width)
            let playerGap: CGFloat = 22 * s
            let playerH: CGFloat = 145
            let leftH = art + playerGap + playerH
            let colGap = w * 0.055
            let lyricsW = w * 0.43
            let totalW = art + colGap + lyricsW
            let leftX = (w - totalW) / 2 + art / 2
            let lyricsX = (w - totalW) / 2 + art + colGap + lyricsW / 2
            let midY = h * 0.47
            let artY = midY - leftH / 2 + art / 2
            let lyricsPlayerY = midY + leftH / 2 - playerH / 2
            let defaultPlayerY = h * (680 / 949) + playerH / 2

            ZStack(alignment: .topLeading) {
                Color.black

                // artwork only on the main display, like the desktop; other displays get the gradient
                if isMain {
                    LockArtwork(image: np.artwork, motion: np.motionArtwork, playing: !prefs.lockLyrics, size: geo.size)
                        .frame(width: w, height: h)
                        .clipped()
                        .opacity(prefs.lockLyrics ? 0 : 1)
                        .contentShape(Rectangle())
                        .onTapGesture { onDismiss() }
                }

                // gentle top/bottom scrims so the clock and unlock prompt stay legible over bright covers
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(0.10), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: h * 0.18)
                    Spacer()
                    LinearGradient(colors: [.clear, .black.opacity(0.18)], startPoint: .top, endPoint: .bottom)
                        .frame(height: h * 0.18)
                }
                .frame(width: w, height: h)
                .opacity(prefs.lockLyrics ? 0 : 1)
                .allowsHitTesting(false)

                if prefs.lockLyrics || !isMain {
                    BackdropRep(animated: prefs.animatedArtwork)
                        .frame(width: w, height: h)
                        .clipped()
                        .contentShape(Rectangle())
                        .onTapGesture { onDismiss() }
                        .transition(.opacity)
                }

                if prefs.lockLyrics && isMain {
                    let shape = RoundedRectangle(cornerRadius: art * 0.052, style: .continuous)
                    let rim = LinearGradient(
                        colors: [.white.opacity(0.24), .white.opacity(0.08), .white.opacity(0.04)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    ArtworkImage(image: np.artwork)
                        .frame(width: art, height: art)
                        .clipShape(shape)
                        .overlay(shape.strokeBorder(rim, lineWidth: 1))
                        .shadow(color: .black.opacity(0.4), radius: 32, y: 16)
                        .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
                        .position(x: leftX, y: artY)
                        .transition(.opacity.combined(with: .scale(scale: 0.94)))

                    LyricsView(fontSize: 34 * s, anchor: 0.36)
                        .frame(width: lyricsW, height: h * 0.72)
                        .position(x: lyricsX, y: midY)
                        .transition(.opacity.combined(with: .offset(x: 24)))
                }

                // the clock only goes with the artwork; other displays just get the backdrop
                if SystemClock.available && isMain {
                    SystemClockRep().fixedSize()
                    .frame(width: w)
                    .offset(y: h * (56 / 949))
                    .opacity(prefs.lockLyrics ? 0 : 1)
                    .allowsHitTesting(false)
                }

                if isMain {
                    LockPlayerView()
                        .position(
                            x: prefs.lockLyrics ? leftX : w / 2,
                            y: prefs.lockLyrics ? lyricsPlayerY : defaultPlayerY
                        )
                }

                Text("Touch ID or Enter Password")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                    .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                    .position(x: w / 2, y: h * (885 / 949))
                    .opacity(isMain ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .animation(.spring(response: 0.55, dampingFraction: 0.88), value: prefs.lockLyrics)
        }
        .ignoresSafeArea()
        .onExitCommand { onDismiss() }
    }
}

/// artwork fit to screen height (+4% like Canapé) in the middle, rendered at the display's native
/// pixel size through a true per-pixel CIMaskedVariableBlur on the mirrored sides.
private struct LockArtwork: View {
    var image: NSImage?
    var motion: URL?
    var playing: Bool
    var size: CGSize
    @Environment(\.displayScale) private var scale
    @State private var rendered: CGImage?

    var body: some View {
        let w = size.width, h = size.height
        let key = image.map { LockArtworkCache.key($0, size, scale) } ?? ""
        let shown = image.flatMap { LockArtworkCache.cached(for: $0, size: size, scale: scale) } ?? rendered

        ZStack {
            if let shown {
                Image(decorative: shown, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: w, height: h)
                    .clipped()
                    .transition(.opacity)
                    .id(ObjectIdentifier(shown))
            } else {
                ArtworkImage(image: image)
                    .frame(width: w, height: h)
                    .clipped()
            }

            // the still stays underneath, so the loop fades in over it once its first frame is up
            if let motion {
                MotionArtworkView(url: motion, size: size, scale: scale, playing: playing)
                    .frame(width: w, height: h)
                    .id(motion)
                    .transition(.opacity)
            }

            Color.black.opacity(0.06)
        }
        .frame(width: w, height: h)
        .clipped()
        .animation(.easeInOut(duration: 0.45), value: shown.map(ObjectIdentifier.init))
        .animation(.easeInOut(duration: 0.6), value: motion)
        .task(id: key) {
            guard let image, w > 0, h > 0 else { self.rendered = nil; return }
            let result = await LockArtworkCache.render(image, size: size, scale: scale)
            guard !Task.isCancelled else { return }
            self.rendered = result
        }
    }
}

/// apple music motion artwork, looped, with the same mirrored and blurred sides as the still
/// composited onto every frame, so the reflections move with the video
private struct MotionArtworkView: NSViewRepresentable {
    var url: URL
    var size: CGSize
    var scale: CGFloat
    var playing: Bool

    func makeNSView(context: Context) -> MotionPlayerView {
        let v = MotionPlayerView()
        v.load(url, aspect: size.width / max(size.height, 1), pixelHeight: size.height * scale)
        return v
    }

    func updateNSView(_ v: MotionPlayerView, context: Context) {
        v.setPlaying(playing)
    }

    static func dismantleNSView(_ v: MotionPlayerView, coordinator: ()) {
        v.stop()
    }
}

final class MotionPlayerView: NSView {
    private let player = AVQueuePlayer()
    private let playerLayer = AVPlayerLayer()
    private var looper: AVPlayerLooper?
    private var ready: NSKeyValueObservation?
    private var sleepObservers: [NSObjectProtocol] = []
    private var playing = true
    /// a locked mac's display goes dark long before anyone unlocks it; no point decoding for nobody
    private var screensAsleep = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        player.isMuted = true
        // the lock screen's own keep-awake setting decides this, not the video
        player.preventsDisplaySleepDuringVideoPlayback = false
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.opacity = 0
        layer?.addSublayer(playerLayer)
        let ws = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false)] {
            sleepObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.screensAsleep = asleep
                    self?.applyRate()
                }
            })
        }
        ready = playerLayer.observe(\.isReadyForDisplay) { layer, _ in
            DispatchQueue.main.async {
                guard layer.isReadyForDisplay, layer.opacity == 0 else { return }
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = 0.8
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.opacity = 1
                layer.add(fade, forKey: "fade")
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func load(_ url: URL, aspect: CGFloat, pixelHeight: CGFloat) {
        Task { @MainActor in
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let natural = try? await track.load(.naturalSize) else { return }
            // never composite bigger than the video itself; the layer scales the rest
            let videoSide = min(natural.width, natural.height)
            let composer = LockComposer(aspect: aspect, pixelHeight: min(pixelHeight, videoSide / 1.04))
            guard let composition = try? await AVMutableVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
                request.finish(with: composer.compose(request.sourceImage), context: nil)
            }) else { return }
            composition.renderSize = composer.bounds.size
            let item = AVPlayerItem(asset: asset)
            item.videoComposition = composition
            looper = AVPlayerLooper(player: player, templateItem: item)
            applyRate()
        }
    }

    func setPlaying(_ on: Bool) {
        guard on != playing else { return }
        playing = on
        applyRate()
    }

    private func applyRate() {
        if playing && !screensAsleep && looper != nil { player.play() } else { player.pause() }
    }

    func stop() {
        looper?.disableLooping()
        looper = nil
        player.pause()
        player.removeAllItems()
        ready = nil
        sleepObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        sleepObservers = []
    }
}

/// recent lock artworks kept ready in a true 2-entry LRU keyed by strong NSImage identity
@MainActor
enum LockArtworkCache {
    private struct Entry {
        let key: String
        let source: NSImage
        let rendered: CGImage
    }
    private static var entries: [Entry] = []
    private static var inflight: [String: Task<CGImage?, Never>] = [:]
    private static let renderQueue = DispatchQueue(label: "velvet.lock.render", qos: .userInitiated)
    private static let limit = 2

    static func key(_ image: NSImage, _ size: CGSize, _ scale: CGFloat) -> String {
        "\(ObjectIdentifier(image).hashValue)-\(Int(size.width))x\(Int(size.height))@\(scale)"
    }

    static func clear() {
        entries.removeAll()
    }

    static func cached(_ key: String) -> CGImage? {
        entries.first { $0.key == key }?.rendered
    }

    static func cached(for image: NSImage, size: CGSize, scale: CGFloat) -> CGImage? {
        let k = key(image, size, scale)
        return entries.first { $0.key == k && $0.source === image }?.rendered
    }

    static func render(_ image: NSImage, size: CGSize, scale: CGFloat) async -> CGImage? {
        let k = key(image, size, scale)
        if let idx = entries.firstIndex(where: { $0.key == k && $0.source === image }) {
            let hit = entries.remove(at: idx)
            entries.append(hit)
            return hit.rendered
        }
        if let running = inflight[k] { return await running.value }
        guard size.width > 0, size.height > 0 else { return nil }
        let aspect = size.width / size.height
        let pixelHeight = size.height * scale
        // run Metal waitUntilCompleted on a dedicated GCD queue so Swift cooperative threads never block
        let task = Task<CGImage?, Never> {
            await withCheckedContinuation { cont in
                renderQueue.async {
                    cont.resume(returning: ArtworkProcessing.lockScreen(image, aspect: aspect, pixelHeight: pixelHeight))
                }
            }
        }
        inflight[k] = task
        let result = await task.value
        inflight[k] = nil
        if let result {
            entries.removeAll { $0.key == k }
            entries.append(Entry(key: k, source: image, rendered: result))
            if entries.count > limit { entries.removeFirst() }
        }
        return result
    }
}

/// apple's own lock screen clock (LoginUIKit), with the user's clock font, weight and 24h settings
@MainActor
enum SystemClock {
    static let available: Bool = {
        guard dlopen("/System/Library/PrivateFrameworks/LoginUIKit.framework/LoginUIKit", RTLD_NOW) != nil else { return false }
        return ["LUIClockSettingsManager", "LUI2DateViewController", "LUI2BigTimeViewController"].allSatisfy { NSClassFromString($0) != nil }
    }()

    static func settings() -> NSObject? {
        guard let managerClass = NSClassFromString("LUIClockSettingsManager") as? NSObject.Type else { return nil }
        let manager = managerClass.init()
        let sel = NSSelectorFromString("clockSettingsForUserWithGUID:")
        if let guid = CBUserIdentity(posixUID: getuid(), authority: .default())?.uniqueIdentifier.uuidString, manager.responds(to: sel),
           let s = manager.perform(sel, with: guid)?.takeUnretainedValue() as? NSObject {
            return s
        }
        return manager.value(forKey: "defaultClockSettings") as? NSObject
    }

    static func controller(_ name: String, settings: NSObject?) -> NSViewController? {
        guard let cls = NSClassFromString(name) as? NSViewController.Type else { return nil }
        let vc = cls.init()
        if let settings { vc.setValue(settings, forKey: "clockSettings") }
        return vc
    }
}

final class SystemClockView: NSView {
    private var controllers: [NSViewController] = []

    init() {
        super.init(frame: .zero)
        let settings = SystemClock.settings()
        guard let date = SystemClock.controller("LUI2DateViewController", settings: settings),
              let time = SystemClock.controller("LUI2BigTimeViewController", settings: settings) else { return }
        controllers = [date, time]
        let dv = date.view, tv = time.view
        for v in [dv, tv] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            dv.topAnchor.constraint(equalTo: topAnchor),
            dv.centerXAnchor.constraint(equalTo: centerXAnchor),
            tv.topAnchor.constraint(equalTo: dv.bottomAnchor),
            tv.centerXAnchor.constraint(equalTo: centerXAnchor),
            tv.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(greaterThanOrEqualTo: dv.widthAnchor),
            widthAnchor.constraint(greaterThanOrEqualTo: tv.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

struct SystemClockRep: NSViewRepresentable {
    func makeNSView(context: Context) -> SystemClockView { SystemClockView() }
    func updateNSView(_ v: SystemClockView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SystemClockView, context: Context) -> CGSize? { nsView.fittingSize }
}
