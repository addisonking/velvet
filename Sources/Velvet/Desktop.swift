import AppKit
import QuartzCore
import SwiftUI

// MARK: backdrop

/// slowly drifting blotches of the artwork's colors under a glassy sheen.
/// renders the animated blobs inside a compact low-res rasterized container (~240px)
/// scaled smoothly by WindowServer so 5K/multi-monitor GPU fill rate drops ~50-100x.
final class BackdropView: NSView {
    private let field = CALayer()
    private let base = CALayer()
    private let blobs = (0..<4).map { _ in CALayer() }
    private let glint = CAGradientLayer()
    private let overlay = CALayer()
    private let grain = CALayer()
    private var sleepObservers: [NSObjectProtocol] = []
    private var fieldSize = CGSize(width: 240, height: 135)

    /// center, size (fraction of the long side), corner of the field it carries, drift radius, spin and drift periods
    private static let blobSpecs: [(center: CGPoint, size: CGFloat, patch: CGPoint, drift: CGFloat, spin: CFTimeInterval, wander: CFTimeInterval)] = [
        (CGPoint(x: 0.22, y: 0.75), 0.85, CGPoint(x: 0, y: 0.5), 0.2, 34, 19),
        (CGPoint(x: 0.8, y: 0.28), 0.8, CGPoint(x: 0.5, y: 0), 0.22, 41, 23),
        (CGPoint(x: 0.6, y: 0.62), 0.7, CGPoint(x: 0.5, y: 0.5), 0.18, 29, 17),
        (CGPoint(x: 0.3, y: 0.25), 0.65, CGPoint(x: 0, y: 0), 0.24, 47, 26),
    ]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        // low-res rasterized container for all animated color blotches (bilinear-upscaled on GPU)
        field.shouldRasterize = true
        field.rasterizationScale = 1
        field.magnificationFilter = .linear
        field.masksToBounds = true
        layer?.addSublayer(field)

        base.contentsGravity = .resize
        field.addSublayer(base)
        for (b, spec) in zip(blobs, Self.blobSpecs) {
            b.contentsGravity = .resize
            b.opacity = 0.9
            // each blob carries one corner of the field, so it's a distinct patch of color drifting over the rest
            b.contentsRect = CGRect(origin: spec.patch, size: CGSize(width: 0.5, height: 0.5))
            let mask = CAGradientLayer()
            mask.type = .radial
            mask.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.55).cgColor, NSColor.clear.cgColor]
            mask.locations = [0, 0.4, 1]
            mask.startPoint = CGPoint(x: 0.5, y: 0.5)
            mask.endPoint = CGPoint(x: 1, y: 1)
            b.mask = mask
            field.addSublayer(b)
        }

        // a faint pool of light that drifts across slowly, like a reflection moving over glass
        glint.type = .radial
        glint.colors = [NSColor.white.withAlphaComponent(0.12).cgColor, NSColor.white.withAlphaComponent(0.04).cgColor, NSColor.clear.cgColor]
        glint.locations = [0, 0.4, 1]
        glint.startPoint = CGPoint(x: 0.5, y: 0.5)
        glint.endPoint = CGPoint(x: 1, y: 1)
        field.addSublayer(glint)

        // single pre-baked static overlay combining dim + top sheen + vignette (1 quad instead of 3 gradient layers)
        overlay.contents = Self.staticOverlay
        overlay.contentsGravity = .resize
        layer?.addSublayer(overlay)

        // fine grain gives the glass some tooth and hides banding in the big gradients
        if let noise = Self.noise {
            grain.backgroundColor = NSColor(patternImage: noise).cgColor
        }
        grain.opacity = 0.04
        layer?.addSublayer(grain)

        // freeze animations while displays are asleep so dark screens draw 0W GPU
        let ws = NSWorkspace.shared.notificationCenter
        for (name, speed) in [(NSWorkspace.screensDidSleepNotification, Float(0)), (NSWorkspace.screensDidWakeNotification, Float(1))] {
            sleepObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.field.speed = speed
                }
            })
        }
    }

    deinit {
        sleepObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// pre-baked 256x256 static dim (0.20) + top-down glass sheen + radial vignette
    private static let staticOverlay: CGImage? = {
        let s = 256
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: s * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: s, height: s)
        // dim
        ctx.setFillColor(CGColor(colorSpace: space, components: [0, 0, 0, 0.20])!)
        ctx.fill(rect)
        // sheen (top-left to lower-mid; CGContext y=0 is bottom, matching CALayer)
        if let grad = CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(colorSpace: space, components: [1, 1, 1, 0.09])!,
                CGColor(colorSpace: space, components: [1, 1, 1, 0.02])!,
                CGColor(colorSpace: space, components: [1, 1, 1, 0])!,
            ] as CFArray,
            locations: [0, 0.35, 0.7]
        ) {
            ctx.drawLinearGradient(
                grad,
                start: CGPoint(x: CGFloat(s) * 0.3, y: CGFloat(s)),
                end: CGPoint(x: CGFloat(s) * 0.5, y: 0),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        // radial vignette
        if let vig = CGGradient(
            colorsSpace: space,
            colors: [
                CGColor(colorSpace: space, components: [0, 0, 0, 0])!,
                CGColor(colorSpace: space, components: [0, 0, 0, 0.28])!,
            ] as CFArray,
            locations: [0.4, 1.0]
        ) {
            let c = CGPoint(x: CGFloat(s) / 2, y: CGFloat(s) / 2)
            ctx.drawRadialGradient(
                vig,
                startCenter: c, startRadius: 0,
                endCenter: c, endRadius: CGFloat(s) * 0.7071,
                options: [.drawsAfterEndLocation]
            )
        }
        return ctx.makeImage()
    }()

    private static let noise: NSImage? = {
        let side = 192
        var bytes = [UInt8](repeating: 0, count: side * side)
        arc4random_buf(&bytes, bytes.count)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(
                  width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return nil }
        // half point size so each noise pixel lands on one retina pixel
        return NSImage(cgImage: cg, size: NSSize(width: side / 2, height: side / 2))
    }()

    override func layout() {
        super.layout()
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // keep the animated color field compact (~240px on the long side) and scale on GPU
        let targetLong: CGFloat = 240
        let scaleDown = targetLong / max(bounds.width, bounds.height)
        let fw = max(64, (bounds.width * scaleDown).rounded())
        let fh = max(64, (bounds.height * scaleDown).rounded())
        fieldSize = CGSize(width: fw, height: fh)
        let long = max(fw, fh)

        field.transform = CATransform3DIdentity
        field.bounds = CGRect(x: 0, y: 0, width: fw, height: fh)
        field.position = CGPoint(x: bounds.midX, y: bounds.midY)
        field.transform = CATransform3DMakeScale(bounds.width / fw, bounds.height / fh, 1)

        // the field is square, so overscan it to cover the screen without stretching
        base.frame = CGRect(x: fw / 2 - long / 2, y: fh / 2 - long / 2, width: long, height: long)
        glint.bounds = CGRect(x: 0, y: 0, width: long * 0.8, height: long * 0.55)
        glint.position = CGPoint(x: fw * 0.3, y: fh * 0.85)
        for (b, spec) in zip(blobs, Self.blobSpecs) {
            let side = long * spec.size
            b.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            b.position = CGPoint(x: fw * spec.center.x, y: fh * spec.center.y)
            b.mask?.frame = b.bounds
        }

        overlay.frame = bounds
        grain.frame = bounds
        CATransaction.commit()
        if blobs.first?.animation(forKey: "spin") != nil { startMotion() }
    }

    func update(image: CGImage?, animated: Bool) {
        let sameImage = (base.contents as AnyObject?) === (image as AnyObject?)
        if !sameImage {
            if base.contents != nil {
                let fade = CATransition()
                fade.duration = 0.85
                fade.type = .fade
                for l in [base] + blobs { l.add(fade, forKey: "contents") }
            }
            base.contents = image
        }
        for b in blobs {
            let target: CGImage? = animated ? image : nil
            if (b.contents as AnyObject?) !== (target as AnyObject?) {
                if sameImage {
                    let fade = CATransition()
                    fade.duration = 0.45
                    fade.type = .fade
                    b.add(fade, forKey: "contents")
                }
                b.contents = target
            }
        }

        if !animated {
            (blobs + [glint]).forEach { $0.removeAllAnimations() }
        } else if blobs.first?.animation(forKey: "spin") == nil {
            startMotion()
        }
    }

    /// slow spin, a lazy elliptical wander and a gentle breath per blob, all out of phase
    private func startMotion() {
        let fw = fieldSize.width, fh = fieldSize.height
        let long = max(fw, fh)
        for (i, (b, spec)) in zip(blobs, Self.blobSpecs).enumerated() {
            if b.animation(forKey: "spin") == nil {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = (i % 2 == 0 ? 1 : -1) * Double.pi * 2
                spin.duration = spec.spin
                spin.repeatCount = .infinity
                spin.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
                b.add(spin, forKey: "spin")

                let breathe = CABasicAnimation(keyPath: "transform.scale")
                breathe.fromValue = 0.85
                breathe.toValue = 1.2
                breathe.duration = spec.wander * 0.45
                breathe.autoreverses = true
                breathe.repeatCount = .infinity
                breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                breathe.timeOffset = Double(i) * 3
                breathe.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
                b.add(breathe, forKey: "breathe")
            }

            // the wander path depends on the field size, so it's rebuilt on layout
            let r = long * spec.drift
            let path = CGPath(ellipseIn: CGRect(x: b.position.x - r, y: b.position.y - r * 0.7, width: r * 2, height: r * 1.4), transform: nil)
            let wander = CAKeyframeAnimation(keyPath: "position")
            wander.path = path
            wander.calculationMode = .paced
            wander.duration = spec.wander
            wander.repeatCount = .infinity
            wander.timeOffset = Double(i) * 5
            wander.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
            b.add(wander, forKey: "wander")
        }

        let sweep = CABasicAnimation(keyPath: "position")
        sweep.fromValue = CGPoint(x: fw * 0.2, y: fh * 0.88)
        sweep.toValue = CGPoint(x: fw * 0.8, y: fh * 0.7)
        sweep.duration = 16
        sweep.autoreverses = true
        sweep.repeatCount = .infinity
        sweep.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 24, preferred: 20)
        glint.add(sweep, forKey: "sweep")
    }
}

@MainActor
final class DesktopController {
    private let prefs = Prefs.shared
    private let np = NowPlaying.shared
    private var backdrops: [NSWindow] = []
    private var artwork: OverlayPanel?

    init() {
        track { [weak self] in
            guard let self else { return }
            let on = self.prefs.desktop && self.np.isSettled
            let img = self.np.backdropArtwork
            let animated = self.prefs.animatedArtwork
            self.updateBackdrops(on: on, image: img, animated: animated)
        }
        track { [weak self] in
            guard let self else { return }
            _ = self.prefs.desktopDisplay // move the artwork when the chosen display changes
            self.updateArtwork(on: self.prefs.desktop && self.np.isSettled)
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backdrops.forEach { $0.orderOut(nil) }
                self.backdrops = []
                self.updateBackdrops(on: self.prefs.desktop && self.np.isSettled, image: self.np.backdropArtwork, animated: self.prefs.animatedArtwork)
                self.artwork?.setFrame(Self.artworkFrame(), display: true)
            }
        }
    }

    private func updateBackdrops(on: Bool, image: CGImage?, animated: Bool) {
        guard on else {
            let old = backdrops
            backdrops = []
            guard !old.isEmpty else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                old.forEach { $0.animator().alphaValue = 0 }
            }, completionHandler: {
                old.forEach { $0.orderOut(nil) }
            })
            return
        }
        if backdrops.isEmpty {
            backdrops = NSScreen.screens.map { screen in
                let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
                w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
                w.ignoresMouseEvents = true
                w.isReleasedWhenClosed = false
                w.alphaValue = 0
                w.contentView = BackdropView(frame: NSRect(origin: .zero, size: screen.frame.size))
                w.setFrame(screen.frame, display: true)
                w.orderFront(nil)
                NSAnimationContext.runAnimationGroup { $0.duration = 0.45; w.animator().alphaValue = 1 }
                return w
            }
        }
        for w in backdrops { (w.contentView as? BackdropView)?.update(image: image, animated: animated) }
    }

    private func updateArtwork(on: Bool) {
        guard on else {
            guard let w = artwork, w.isVisible else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.28
                w.animator().alphaValue = 0
            }, completionHandler: {
                if w.alphaValue == 0 { w.orderOut(nil) }
            })
            return
        }
        let w = artwork ?? makeArtwork()
        let target = Self.artworkFrame()
        if w.frame != target { w.setFrame(target, display: true) }
        if !w.isVisible || w.alphaValue < 1 {
            if !w.isVisible {
                w.alphaValue = 0
                w.orderFront(nil)
            }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.4; w.animator().alphaValue = 1 }
        }
    }

    /// fixed centered window big enough for artwork + lyrics so toggling lyrics never resizes the NSWindow
    private static func artworkFrame() -> NSRect {
        let screen = NSScreen.desktopArtwork?.frame ?? .zero
        let size = DesktopArtworkView.windowSize
        return NSRect(
            x: screen.midX - size.width / 2,
            y: screen.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    private func makeArtwork() -> OverlayPanel {
        let p = OverlayPanel(frame: Self.artworkFrame())
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.allowsKey = false
        p.contentView = FirstMouseHostingView(rootView: DesktopArtworkView())
        artwork = p
        return p
    }
}

// MARK: artwork

/// big artwork card on the desktop. measured at 511pt on a 1512pt wide display, so it scales with the screen.
struct DesktopArtworkView: View {
    /// snapshot harness can pretend to be a different display
    static var screenWidth: CGFloat?
    static var art: CGFloat { min(((screenWidth ?? NSScreen.desktopArtwork?.frame.width ?? 1512) * 0.338).rounded(), 600) }
    static var radius: CGFloat { art * 0.049 }
    /// room for the card's 32pt shadow (offset 16 down) so the window edge never clips it
    static let pad: CGFloat = 96
    static var gap: CGFloat { (art * 0.095).rounded() }
    static var lyricsWidth: CGFloat { (art * 0.92).rounded() }

    static var windowSize: NSSize {
        NSSize(width: art + gap + lyricsWidth + pad * 2, height: art + pad * 2)
    }

    var forceHover = false
    let np = NowPlaying.shared
    let prefs = Prefs.shared
    @State private var hover = false

    var body: some View {
        // artwork size follows the chosen display's width, so re-render when it changes
        let _ = prefs.desktopDisplay
        ZStack {
            if prefs.desktopLyrics {
                LyricsView(fontSize: (Self.art * 0.056).rounded(), anchor: 0.32)
                    .frame(width: Self.lyricsWidth, height: Self.art)
                    .offset(x: (Self.art + Self.gap) / 2)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(x: 24)),
                        removal: .opacity.combined(with: .offset(x: 16))
                    ))
            }

            card
                .offset(x: prefs.desktopLyrics ? -(Self.gap + Self.lyricsWidth) / 2 : 0)
                .zIndex(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.spring(response: 0.55, dampingFraction: 0.88), value: prefs.desktopLyrics)
        .environment(\.colorScheme, .dark)
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let rim = LinearGradient(
            colors: [.white.opacity(0.24), .white.opacity(0.08), .white.opacity(0.04)],
            startPoint: .top,
            endPoint: .bottom
        )
        return ZStack(alignment: .bottom) {
            ArtworkImage(image: np.artwork)
                .frame(width: Self.art, height: Self.art)
                .clipShape(shape)

            // subtle bottom scrim on hover so the glass player stays crisp over bright covers
            LinearGradient(colors: [.clear, .black.opacity(0.26)], startPoint: .center, endPoint: .bottom)
                .clipShape(shape)
                .opacity(hover || forceHover ? 1 : 0)
                .allowsHitTesting(false)

            if hover || forceHover {
                PlayerCard(lyricsActive: prefs.desktopLyrics) {
                    prefs.desktopLyrics.toggle()
                }
                .padding(.bottom, (Self.art - M.width) / 2)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .frame(width: Self.art, height: Self.art)
        .overlay(shape.strokeBorder(rim, lineWidth: 1))
        .shadow(color: .black.opacity(0.38), radius: 32, y: 16)
        .shadow(color: .black.opacity(0.2), radius: 6, y: 3)
        .scaleEffect(hover ? 1.008 : 1)
        .contentShape(shape)
        .onHover { h in withAnimation(.spring(response: 0.35, dampingFraction: 0.88)) { hover = h } }
    }
}

struct BackdropRep: View {
    var animated: Bool
    let np = NowPlaying.shared

    var body: some View {
        BackdropNSView(image: np.backdropArtwork, animated: animated)
    }
}

private struct BackdropNSView: NSViewRepresentable {
    var image: CGImage?
    var animated: Bool

    func makeNSView(context: Context) -> BackdropView { BackdropView(frame: .zero) }
    func updateNSView(_ v: BackdropView, context: Context) {
        v.update(image: image, animated: animated)
    }
}
