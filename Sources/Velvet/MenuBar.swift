import AppKit
import SwiftUI

/// one menu bar item: the song itself. left click drops the glass now playing panel,
/// right click shows the toggles and settings.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let prefs = Prefs.shared
    private let np = NowPlaying.shared
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let panel = NowPlayingPanel()
    private lazy var menu = buildMenu()
    private let updateMenuItem = NSMenuItem()
    var openSettings: () -> Void = {}

    override init() {
        super.init()
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.font = .menuBarFont(ofSize: 0)
        }
        panel.onSettings = { [weak self] in
            self?.panel.hide()
            self?.openSettings()
        }
        track { [weak self] in self?.updateItem() }
    }

    private var lastThumbSource: NSImage?
    private var lastThumb: NSImage?

    private func updateItem() {
        guard let button = item.button else { return }
        if prefs.menuBar && np.hasTrack {
            let title = np.title.count > 24 ? String(np.title.prefix(23)) + "…" : np.title
            let wantedTitle = " " + title
            if button.title != wantedTitle { button.title = wantedTitle }
            if let art = np.artwork {
                if art !== lastThumbSource {
                    lastThumbSource = art
                    lastThumb = ArtworkProcessing.menuBarThumbnail(art) ?? Self.noteIcon
                }
                if button.image !== lastThumb { button.image = lastThumb }
            } else {
                lastThumbSource = nil
                lastThumb = nil
                if button.image !== Self.noteIcon { button.image = Self.noteIcon }
            }
        } else {
            // nothing playing (or title hidden): a quiet note, so everything is still a click away
            if !button.title.isEmpty { button.title = "" }
            lastThumbSource = nil
            lastThumb = nil
            if button.image !== Self.noteIcon { button.image = Self.noteIcon }
        }
    }

    @objc private func clicked() {
        let right = NSApp.currentEvent?.type == .rightMouseUp || NSApp.currentEvent?.modifierFlags.contains(.control) == true
        if right {
            panel.hide()
            item.menu = menu
            item.button?.performClick(nil)
            item.menu = nil
        } else if let button = item.button {
            panel.toggle(below: button)
        }
    }

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        let toggles = NSMenuItem()
        let host = NSHostingView(rootView: MenuToggles())
        host.frame = NSRect(x: 0, y: 0, width: 244, height: 72)
        toggles.view = host
        menu.addItem(toggles)
        menu.addItem(.separator())

        updateMenuItem.target = self
        updateMenuItem.action = #selector(installUpdate)
        updateMenuItem.isHidden = true
        menu.addItem(updateMenuItem)

        let settings = NSMenuItem(title: "Settings…", action: #selector(settings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Velvet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return menu
    }

    @objc private func settings() { openSettings() }

    @objc private func installUpdate() {
        Task { await UpdateChecker.shared.installAvailableUpdate() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        let updater = UpdateChecker.shared
        if let release = updater.availableRelease {
            updateMenuItem.title = updater.isUpdating ? "Updating to v\(release.version)…" : "Install Velvet v\(release.version)"
            updateMenuItem.isEnabled = !updater.isUpdating
            updateMenuItem.isHidden = false
        } else {
            updateMenuItem.isHidden = true
        }
    }

    private static let noteIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "music.note", accessibilityDescription: "Velvet")
        img?.isTemplate = true
        return img
    }()
}

// MARK: glass panel

/// borderless glass panel that drops out of the menu bar like control center's modules
@MainActor
final class NowPlayingPanel {
    var onSettings: () -> Void = {}
    private let panel = OverlayPanel(frame: .zero)
    private var monitors: [Any] = []
    private let state = PopoverState()

    init() {
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        // the glass draws its own shadow; the window shadow gets traced before the glass renders
        // and leaves a stale outline behind it
        panel.hasShadow = false
    }

    /// the view only exists while the panel is open, so a hidden panel costs nothing
    private func makeContent() {
        let host = FirstMouseHostingView(rootView: PanelRoot(state: state, onSettings: { [weak self] in self?.onSettings() }))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
    }

    var isShown: Bool { panel.isVisible }

    func toggle(below button: NSStatusBarButton) {
        isShown ? hide() : show(below: button)
    }

    func show(below button: NSStatusBarButton) {
        guard let anchor = button.window?.frame, let screen = button.window?.screen ?? NSScreen.main else { return }
        makeContent()
        WaveformDemand.shared.panel = true
        let size = panel.contentView?.fittingSize ?? NSSize(width: 344, height: 560)
        let v = screen.visibleFrame
        var x = anchor.midX - size.width / 2
        x = min(max(x, v.minX + 8), v.maxX - size.width - 8)
        let y = anchor.minY - 6 - size.height
        let final = NSRect(x: x, y: y, width: size.width, height: size.height)

        panel.setFrame(final.offsetBy(dx: 0, dy: 8), display: true)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(final, display: true)
        }
        installMonitors()
    }

    func hide() {
        guard panel.isVisible else { return }
        removeMonitors()
        WaveformDemand.shared.panel = false
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.16
            panel.animator().alphaValue = 0
        }, completionHandler: { [panel, state] in
            MainActor.assumeIsolated {
                panel.orderOut(nil)
                panel.contentView = nil
                state.showLyrics = false
            }
        })
    }

    private func installMonitors() {
        removeMonitors()
        // any click in another app or on the desktop closes it
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            guard e.keyCode == 53 else { return e }
            MainActor.assumeIsolated { self?.hide() }
            return nil
        }) { monitors.append(m) }
    }

    private func removeMonitors() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }
}

@MainActor @Observable
final class PopoverState {
    var showLyrics = false
}

private struct PanelRoot: View {
    @Bindable var state: PopoverState
    var onSettings: () -> Void

    var body: some View {
        NowPlayingPopover(showLyrics: state.showLyrics, onToggleLyrics: { state.showLyrics.toggle() }, onSettings: onSettings)
            .padding(14) // room for the glass shadow inside the transparent window
    }
}

/// the panel's content: artwork you can flip to lyrics, the track, a scrubber, transport,
/// and a row of glass buttons. everything sits on one sheet of liquid glass.
struct NowPlayingPopover: View {
    var showLyrics: Bool
    var onToggleLyrics: () -> Void = {}
    var onSettings: () -> Void
    let np = NowPlaying.shared
    @State private var showOutput = false

    private var idle: Bool { !np.hasTrack }
    private let art: CGFloat = 300
    private let radius: CGFloat = 32

    var body: some View {
        VStack(spacing: 0) {
            artwork

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(idle ? "Not Playing" : np.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(idle ? 0.7 : 1))
                    if !idle {
                        Text(np.artist)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.62))
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                Waveform(barWidth: 2.5, spacing: 2, height: 14)
                    .opacity(idle ? 0 : 1)
            }
            .padding(.top, 16)
            .padding(.horizontal, 4)

            StackedScrubber(thickness: 5)
                .opacity(idle ? 0.35 : 1)
                .disabled(idle)
                .padding(.top, 12)
                .padding(.horizontal, 4)

            HStack(spacing: 0) {
                GlyphButton(symbol: "backward.fill", size: 22) { np.previous() }
                    .opacity(np.canPrevious ? 1 : 0.3).disabled(!np.canPrevious)
                    .frame(maxWidth: .infinity)
                PlayPauseButton(size: 32)
                    .frame(maxWidth: .infinity)
                GlyphButton(symbol: "forward.fill", size: 22) { np.next() }
                    .opacity(np.canNext ? 1 : 0.3).disabled(!np.canNext)
                    .frame(maxWidth: .infinity)
            }
            .padding(.top, 2)
            .padding(.horizontal, 30)
            .opacity(idle ? 0.35 : 1)
            .disabled(idle)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    glassButton(showLyrics ? "quote.bubble.fill" : "quote.bubble", active: showLyrics, help: "Lyrics", action: onToggleLyrics)
                        .disabled(!Lyrics.shared.available)
                        .opacity(Lyrics.shared.available ? 1 : 0.4)
                    glassButton(AudioOutputs.shared.currentSymbol, active: false, help: "Output") {
                        AudioOutputs.shared.reload()
                        showOutput.toggle()
                    }
                    .popover(isPresented: $showOutput, arrowEdge: .bottom) { AudioOutputPanel() }
                    Spacer(minLength: 0)
                    glassButton("gearshape", active: false, help: "Settings", action: onSettings)
                }
            }
            // source app, centered on the panel rather than between the buttons
            .overlay {
                if let app = np.appName, !idle {
                    Text(app)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(1)
                        .frame(maxWidth: 150)
                }
            }
            .padding(.top, 10)
        }
        .padding(10)
        .frame(width: art + 20)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        .environment(\.colorScheme, .dark)
    }

    private var artwork: some View {
        let shape = RoundedRectangle(cornerRadius: radius - 10, style: .continuous)
        return ZStack {
            if idle {
                // same footprint as the cover, so the panel never changes shape
                Rectangle().fill(.white.opacity(0.06))
                Image(systemName: "music.note")
                    .font(.system(size: 64, weight: .light))
                    .foregroundStyle(.white.opacity(0.28))
            } else {
            ArtworkImage(image: np.artwork)
                .frame(width: art, height: art)
                .scaleEffect(showLyrics ? 1.15 : 1)
                .blur(radius: showLyrics ? 28 : 0)
                .overlay(Color.black.opacity(showLyrics ? 0.32 : 0))
            if showLyrics {
                LyricsView(fontSize: 21, anchor: 0.3)
                    .padding(.horizontal, 18)
                    .frame(width: art, height: art)
                    .transition(.opacity)
            }
            }
        }
        .frame(width: art, height: art)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
        .animation(.spring(response: 0.45, dampingFraction: 0.9), value: showLyrics)
    }

    private func glassButton(_ symbol: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white.opacity(active ? 1 : 0.85))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .tint(active ? np.palette.light.opacity(0.35) : nil)
        .help(help)
    }
}

// MARK: right-click toggles

/// three compact glass toggles at the top of the right-click menu
struct MenuToggles: View {
    let prefs = Prefs.shared

    var body: some View {
        @Bindable var p = prefs
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 0) {
                Tile(title: "Lock Screen", symbol: "lock.fill", isOn: $p.lockScreen)
                Tile(title: "Desktop", symbol: "menubar.dock.rectangle", isOn: $p.desktop)
                Tile(title: "Menu Bar", symbol: "menubar.rectangle", isOn: $p.menuBar)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .frame(width: 244)
    }

    private struct Tile: View {
        var title: String
        var symbol: String
        @Binding var isOn: Bool

        var body: some View {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { isOn.toggle() }
            } label: {
                VStack(spacing: 5) {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isOn ? Color.white : Color.primary.opacity(0.8))
                        .frame(width: 32, height: 32)
                        .glassEffect(isOn ? .regular.tint(.accentColor).interactive() : .regular.interactive(), in: Circle())
                    Text(title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isOn ? .primary : .secondary)
                }
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }
}
