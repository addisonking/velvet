import SwiftUI

// all measurements taken from the reference at 2x and converted to points.
enum M {
    static let width: CGFloat = 342
    static let titleSize: CGFloat = 15
    static let timeSize: CGFloat = 11
}

// MARK: building blocks

struct PressableStyle: ButtonStyle {
    var circle: CGFloat = 34

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: circle, height: circle)
            .background {
                Circle().fill(.white.opacity(configuration.isPressed ? 0.14 : 0))
            }
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

struct GlyphButton: View {
    var symbol: String
    var size: CGFloat
    var opacity: Double = 1
    var tint: Color = .white
    var hit: CGFloat = 44
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(tint.opacity(opacity))
                .contentTransition(.symbolEffect(.replace.downUp.byLayer))
        }
        .buttonStyle(PressableStyle(circle: hit))
    }
}

struct PlayPauseButton: View {
    var size: CGFloat
    let np = NowPlaying.shared

    var body: some View {
        GlyphButton(symbol: np.isPlaying ? "pause.fill" : "play.fill", size: size, hit: size * 1.35) {
            np.togglePlayPause()
        }
    }
}

struct ControlButton: View {
    var control: PlayerControl
    var size: CGFloat = 16
    var onLyrics: (() -> Void)?
    var lyricsActive = false
    let np = NowPlaying.shared
    @State private var showOutput = false

    var body: some View {
        switch control {
        case .lyrics:
            // keep the button visible if lyrics are already open so the user can always close them on instrumentals
            if Lyrics.shared.available || lyricsActive {
                GlyphButton(symbol: lyricsActive ? "quote.bubble.fill" : "quote.bubble", size: size, opacity: lyricsActive ? 1 : 0.88, tint: np.palette.tint, hit: size * 2.4) { onLyrics?() }
                    .help("Lyrics")
                    .transition(.opacity)
            } else {
                Color.clear.frame(width: size * 2.4, height: size * 2.4)
            }
        case .output:
            GlyphButton(symbol: AudioOutputs.shared.currentSymbol, size: size, opacity: 0.88, tint: np.palette.tint, hit: size * 2.4) {
                AudioOutputs.shared.reload()
                showOutput.toggle()
            }
            .popover(isPresented: $showOutput, arrowEdge: .bottom) { AudioOutputPanel() }
            .help("Output")
        }
    }
}

/// thin capsule scrubber. grows a touch while dragging, like apple's.
struct ScrubTrack: View {
    var fraction: Double
    var thickness: CGFloat
    var dragging: Bool

    var body: some View {
        GeometryReader { g in
            let h = dragging ? thickness * 1.5 : thickness
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.28))
                Capsule().fill(.white.opacity(0.92))
                    .frame(width: max(h, g.size.width * min(max(fraction, 0), 1)))
            }
            .frame(height: h)
            .frame(maxHeight: .infinity)
        }
    }
}

/// reads the playback clock and handles scrubbing
struct Scrubber<Content: View>: View {
    @ViewBuilder var content: (_ position: Double, _ fraction: Double, _ dragging: Bool, _ onDrag: @escaping (Double?) -> Void) -> Content
    let np = NowPlaying.shared
    @State private var drag: Double?

    var body: some View {
        let _ = (np.elapsed, np.timestamp, np.duration, np.trackKey)
        if np.isPlaying {
            TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                row(at: ctx.date)
            }
        } else {
            row(at: .now)
        }
    }

    private func row(at date: Date) -> some View {
        let pos = drag.map { $0 * np.duration } ?? np.position(at: date)
        let frac = np.duration > 0 ? pos / np.duration : 0
        return content(pos, frac, drag != nil) { f in
            if let f {
                withAnimation(.spring(response: 0.25)) { drag = f }
            } else {
                if let d = drag, np.duration > 0 { np.seek(to: d * np.duration) }
                withAnimation(.spring(response: 0.3)) { drag = nil }
            }
        }
    }
}

private struct DragArea: ViewModifier {
    var onDrag: (Double?) -> Void
    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .overlay {
                GeometryReader { g in
                    Color.clear.contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { onDrag(min(max($0.location.x / g.size.width, 0), 1)) }
                            .onEnded { _ in onDrag(nil) })
                }
                .padding(.vertical, -8)
            }
    }
}

private extension View {
    @ViewBuilder func scrubbable(_ onDrag: @escaping (Double?) -> Void) -> some View {
        if NowPlaying.shared.canSeek { modifier(DragArea(onDrag: onDrag)) } else { self }
    }
}

private struct TimeLabel: View {
    var text: String
    var body: some View {
        Text(text)
            .font(.system(size: M.timeSize, weight: .semibold).monospacedDigit())
            .foregroundStyle(NowPlaying.shared.palette.tint.opacity(0.7))
            .fixedSize()
    }
}

/// time · bar · remaining in one row (regular + lock screen)
struct InlineScrubber: View {
    var thickness: CGFloat = 6
    let np = NowPlaying.shared

    var body: some View {
        Scrubber { pos, frac, dragging, onDrag in
            HStack(spacing: 0) {
                TimeLabel(text: formatTime(pos))
                ScrubTrack(fraction: frac, thickness: thickness, dragging: dragging)
                    .frame(height: 20)
                    .scrubbable(onDrag)
                    .padding(.leading, 10)
                    .padding(.trailing, 8.5)
                TimeLabel(text: "−" + formatTime(max(np.duration - pos, 0)))
            }
        }
    }
}

/// bar with times underneath (artwork size)
struct StackedScrubber: View {
    var thickness: CGFloat = 7
    let np = NowPlaying.shared

    var body: some View {
        Scrubber { pos, frac, dragging, onDrag in
            VStack(spacing: 0) {
                ScrubTrack(fraction: frac, thickness: thickness, dragging: dragging)
                    .frame(height: 14)
                    .scrubbable(onDrag)
                HStack {
                    TimeLabel(text: formatTime(pos))
                    Spacer()
                    TimeLabel(text: "−" + formatTime(max(np.duration - pos, 0)))
                }
                .padding(.top, 4)
            }
        }
    }
}

struct TrackTitle: View {
    var alignment: HorizontalAlignment = .leading
    var size: CGFloat = M.titleSize
    let np = NowPlaying.shared

    var body: some View {
        VStack(alignment: alignment, spacing: 0) {
            HStack(spacing: 5) {
                Text(np.title)
                    .font(.system(size: size, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if np.isExplicit {
                    Image(systemName: "e.square.fill")
                        .font(.system(size: size * 0.78, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            Text(np.artist)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(np.palette.tint.opacity(0.88))
                .lineLimit(1)
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
    }
}

/// five evenly spaced control slots: side · back · play · forward · side
struct ControlRow: View {
    var slot: CGFloat
    var left: PlayerControl
    var right: PlayerControl
    var scale: CGFloat = 1
    var lyricsActive = false
    var onLyrics: (() -> Void)?
    let np = NowPlaying.shared

    var body: some View {
        HStack(spacing: 0) {
            ControlButton(control: left, size: 17 * scale, onLyrics: onLyrics, lyricsActive: lyricsActive).frame(width: slot)
            GlyphButton(symbol: "backward.fill", size: 23 * scale) { np.previous() }.frame(width: slot)
                .opacity(np.canPrevious ? 1 : 0).disabled(!np.canPrevious)
            PlayPauseButton(size: 36 * scale).frame(width: slot)
            GlyphButton(symbol: "forward.fill", size: 23 * scale) { np.next() }.frame(width: slot)
                .opacity(np.canNext ? 1 : 0).disabled(!np.canNext)
            ControlButton(control: right, size: 20 * scale, onLyrics: onLyrics, lyricsActive: lyricsActive).frame(width: slot)
        }
    }
}

struct PlayerGlass: ViewModifier {
    var radius: CGFloat

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if ClearGlass.supported {
            // the crystal clear, lensing system glass (what the reference uses), with a light scrim for legibility
            content
                .clipShape(shape)
                .background {
                    ZStack {
                        ClearGlass(radius: radius)
                        // warm the glass with the artwork's own color, and tint the rim to match
                        shape.fill(NowPlaying.shared.palette.dark.opacity(0.26))
                        shape.strokeBorder(NowPlaying.shared.palette.light.opacity(0.45), lineWidth: 1)
                    }
                }
                .environment(\.colorScheme, .dark)
        } else {
            content
                .clipShape(shape)
                .glassEffect(.clear, in: shape)
                .environment(\.colorScheme, .dark)
        }
    }
}

/// NSGlassEffectView in its clear lensing variant. SwiftUI's .clear glass is frostier than this.
struct ClearGlass: NSViewRepresentable {
    var radius: CGFloat
    static let variant = 11
    static let supported: Bool = NSGlassEffectView.instancesRespond(to: NSSelectorFromString("set_variant:"))

    func makeNSView(context: Context) -> NSGlassEffectView {
        let g = NSGlassEffectView()
        g.setValue(Self.variant, forKey: "_variant")
        return g
    }

    func updateNSView(_ g: NSGlassEffectView, context: Context) {
        g.cornerRadius = radius
    }
}

// MARK: centered player card (342 × 145) — lock screen + desktop artwork

struct PlayerCard: View {
    var left: PlayerControl = .lyrics
    var right: PlayerControl = .output
    var lyricsActive = false
    var onLyrics: (() -> Void)?

    var body: some View {
        ZStack(alignment: .topLeading) {
            TrackTitle(alignment: .center)
                .frame(width: 230)
                .position(x: 171, y: 38)
            Waveform()
                .position(x: 307, y: 28.5)
            InlineScrubber(thickness: 7)
                .frame(width: 294, height: 20)
                .position(x: 24.5 + 147, y: 74)
            ControlRow(slot: 68, left: left, right: right, lyricsActive: lyricsActive, onLyrics: onLyrics)
                .frame(width: 340, height: 44)
                .position(x: 171, y: 109)
        }
        .frame(width: M.width, height: 145, alignment: .topLeading)
        .modifier(PlayerGlass(radius: 28))
    }
}

struct LockPlayerView: View {
    let prefs = Prefs.shared

    var body: some View {
        PlayerCard(lyricsActive: prefs.lockLyrics) {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) { prefs.lockLyrics.toggle() }
        }
    }
}
