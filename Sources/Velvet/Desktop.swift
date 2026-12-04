import AppKit
import QuartzCore
import SwiftUI

// MARK: backdrop

/// slowly drifting blurred artwork, animated entirely by core animation so it costs ~nothing
final class BackdropView: NSView {
    private let base = CALayer()
    private let blobs = (0..<3).map { _ in CALayer() }
    private let dim = CALayer()
    private let vignette = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        base.contentsGravity = .resizeAspectFill
        layer?.addSublayer(base)
        for b in blobs {
            b.contentsGravity = .resizeAspectFill
            b.opacity = 0.5
            let mask = CAGradientLayer()
            mask.type = .radial
            mask.colors = [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0.6).cgColor, NSColor.clear.cgColor]
            mask.locations = [0, 0.45, 1]
            mask.startPoint = CGPoint(x: 0.5, y: 0.5)
            mask.endPoint = CGPoint(x: 1, y: 1)
            b.mask = mask
            layer?.addSublayer(b)
        }
        dim.backgroundColor = NSColor.black.withAlphaComponent(0.42).cgColor
        layer?.addSublayer(dim)
        vignette.type = .radial
        vignette.colors = [NSColor.clear.cgColor, NSColor.black.withAlphaComponent(0.22).cgColor]
        vignette.locations = [0.45, 1.0]
        vignette.startPoint = CGPoint(x: 0.5, y: 0.5)
        vignette.endPoint = CGPoint(x: 1, y: 1)
        layer?.addSublayer(vignette)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        base.frame = bounds
        dim.frame = bounds
        vignette.frame = bounds
        let side = max(bounds.width, bounds.height) * 1.25
        let centers = [CGPoint(x: 0.22, y: 0.75), CGPoint(x: 0.8, y: 0.3), CGPoint(x: 0.55, y: 0.55)]
        for (i, b) in blobs.enumerated() {
            b.bounds = CGRect(x: 0, y: 0, width: side * (1 - CGFloat(i) * 0.15), height: side * (1 - CGFloat(i) * 0.15))
            b.position = CGPoint(x: bounds.width * centers[i].x, y: bounds.height * centers[i].y)
            b.mask?.frame = b.bounds
        }
        CATransaction.commit()
    }

    func update(image: CGImage?, animated: Bool) {
        let fade = CATransition()
        fade.duration = 1.2
        fade.type = .fade
        for l in [base] + blobs { l.add(fade, forKey: "contents") }
        base.contents = image
        for b in blobs { b.contents = animated ? image : nil }

        let durations: [CFTimeInterval] = [70, 95, 120]
        for (i, b) in blobs.enumerated() {
            if animated, b.animation(forKey: "spin") == nil {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = (i % 2 == 0 ? 1 : -1) * Double.pi * 2
                spin.duration = durations[i]
                spin.repeatCount = .infinity
                b.add(spin, forKey: "spin")
            } else if !animated {
                b.removeAllAnimations()
            }
        }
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
            let img = self.np.blurredArtwork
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
                self.updateBackdrops(on: self.prefs.desktop && self.np.isSettled, image: self.np.blurredArtwork, animated: self.prefs.animatedArtwork)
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
                    .shadow(color: .black.opacity(0.2), radius: 10)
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
        BackdropNSView(image: np.blurredArtwork, animated: animated)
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
