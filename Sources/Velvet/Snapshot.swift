import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

/// dev harness: renders a surface into a window parked beneath the desktop picture
/// (so it never shows up on screen), captures it by window id, then quits.
/// usage: Velvet --snapshot <lock|lyrics|desktop|desktop-lyrics|popover|popover-lyrics|settings|menu> <out.png> [wallpaper.png]
@MainActor
enum Snapshot {
    private static var window: NSWindow?
    private static let popoverState = PopoverState()
    private static var recorder: WindowRecorder?

    /// dev: record a surface as real video. usage: Velvet --record <kind> <out.mov> <seconds> [wallpaper.png]
    /// VELVET_REC_FLIP=<s> toggles that surface's lyrics after s seconds; VELVET_DEMO_AUDIO drives the waveform.
    static func record(_ args: [String]) {
        NSApp.setActivationPolicy(.prohibited)
        let kind = args[0], out = args[1], seconds = Double(args[2]) ?? 4
        let wallpaper = args.count > 3 ? NSImage(contentsOfFile: args[3]) : nil
        if let audio = ProcessInfo.processInfo.environment["VELVET_DEMO_AUDIO"] {
            AudioLevels.shared.feed(file: URL(fileURLWithPath: audio))
        } else {
            Waveform.preview = [1.0, 0.75, 0.55, 0.45, 0.3]
        }
        let (size, view) = surface(kind, wallpaper: wallpaper)
        let w = makeWindow(size: size, view: view)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            let r = WindowRecorder(window: w, out: URL(fileURLWithPath: out), scale: 2)
            recorder = r
            Task {
                await r.start()
                if let flip = Double(ProcessInfo.processInfo.environment["VELVET_REC_FLIP"] ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + flip) {
                        withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) {
                            switch kind {
                            case "popover", "popover-lyrics": popoverState.showLyrics.toggle()
                            case "desktop", "desktop-lyrics": Prefs.shared.desktopLyrics.toggle()
                            default: Prefs.shared.lockLyrics.toggle()
                            }
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(seconds))
                await r.stop()
                exit(0)
            }
        }
    }

    private static func makeWindow(size: NSSize, view: AnyView) -> NSWindow {
        let screen = NSScreen.screens.max { $0.backingScaleFactor < $1.backingScaleFactor } ?? NSScreen.screens[0]
        let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: screen.frame.minX + 20, y: screen.frame.minY + 20), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.ignoresMouseEvents = true
        w.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        w.orderFront(nil)
        window = w
        return w
    }

    static func run(_ args: [String]) {
        NSApp.setActivationPolicy(.prohibited)
        Waveform.preview = [1.0, 0.75, 0.55, 0.45, 0.3]
        let kind = args[0], out = args[1]
        let wallpaper = args.count > 2 ? NSImage(contentsOfFile: args[2]) : nil
        let (size, view) = surface(kind, wallpaper: wallpaper)

        let screen = NSScreen.screens.max { $0.backingScaleFactor < $1.backingScaleFactor } ?? NSScreen.screens[0]
        let origin = NSPoint(x: screen.frame.minX + 20, y: screen.frame.minY + 20)
        let w = NSWindow(contentRect: NSRect(origin: origin, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.ignoresMouseEvents = true
        w.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        w.orderFront(nil)
        window = w

        // VELVET_SNAP_WAIT holds the surface up longer, e.g. to let motion artwork load or to profile it
        let wait = Double(ProcessInfo.processInfo.environment["VELVET_SNAP_WAIT"] ?? "") ?? 3.5
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-o", "-l\(w.windowNumber)", out]
            try? p.run()
            p.waitUntilExit()
            exit(0)
        }
    }

    private static func surface(_ kind: String, wallpaper: NSImage?) -> (NSSize, AnyView) {
        let bg = ZStack {
            Color(white: 0.4)
            if let wallpaper { Color.clear.overlay(Image(nsImage: wallpaper).resizable().scaledToFill()).clipped() }
        }
        // VELVET_SNAP_H lets the lock/desktop renders match a reference frame exactly
        let H = CGFloat(Double(ProcessInfo.processInfo.environment["VELVET_SNAP_H"] ?? "") ?? 982)
        let chrome = ProcessInfo.processInfo.environment["VELVET_SNAP_CHROME"] == "1"
        DesktopArtworkView.screenWidth = 1512
        switch kind {
        case "lock", "lyrics", "lock-secondary":
            Prefs.shared.lockLyrics = kind == "lyrics"
            return (NSSize(width: 1512, height: H), AnyView(ZStack(alignment: .top) {
                LockScreenView(isMain: kind != "lock-secondary", onDismiss: {})
                if chrome { MacChrome(isLock: true) }
            }))
        case "desktop", "desktop-lyrics":
            Prefs.shared.desktopLyrics = kind == "desktop-lyrics"
            return (NSSize(width: 1512, height: H), AnyView(ZStack(alignment: .topLeading) {
                BackdropRep(animated: true).ignoresSafeArea()
                DesktopArtworkView().frame(width: DesktopArtworkView.windowSize.width, height: DesktopArtworkView.windowSize.height).position(x: 756, y: H / 2)
                if chrome { MacChrome(isLock: false) }
            }))
        case "menu":
            return (NSSize(width: 244, height: 72), AnyView(ZStack { Color(nsColor: .windowBackgroundColor); MenuToggles() }))
        case "popover", "popover-lyrics":
            popoverState.showLyrics = kind == "popover-lyrics"
            return (NSSize(width: 560, height: 760), AnyView(ZStack {
                bg
                PopoverHarness(state: popoverState)
            }.clipped()))
        default:
            return (NSSize(width: 400, height: 420), AnyView(SettingsView()))
        }
    }
}

/// MacBook Pro menu bar + hardware notch overlay for promo snapshots
private struct MacChrome: View {
    var isLock: Bool
    let np = NowPlaying.shared

    var body: some View {
        ZStack(alignment: .top) {
            HStack(spacing: 0) {
                if !isLock {
                    HStack(spacing: 16) {
                        Image(systemName: "apple.logo")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Finder").fontWeight(.semibold)
                        Text("File")
                        Text("Edit")
                        Text("View")
                        Text("Go")
                        Text("Window")
                        Text("Help")
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.leading, 18)
                }

                Spacer()

                HStack(spacing: 14) {
                    if !isLock, np.hasTrack {
                        HStack(spacing: 6) {
                            if let art = np.artwork {
                                Image(nsImage: art)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 16, height: 16)
                                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            }
                            Text(np.title)
                                .font(.system(size: 13, weight: .medium))
                        }
                        .padding(.trailing, 4)
                    }
                    Image(systemName: "wifi")
                        .font(.system(size: 13, weight: .medium))
                    Image(systemName: "battery.100percent")
                        .font(.system(size: 15, weight: .regular))
                    if !isLock {
                        Image(systemName: "switch.2")
                            .font(.system(size: 13, weight: .medium))
                        Text("Mon Nov 30  7:42 PM")
                            .font(.system(size: 13, weight: .medium))
                    }
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.trailing, 18)
            }
            .frame(height: 32)
            .shadow(color: .black.opacity(0.35), radius: 2, y: 1)

            // MacBook Pro hardware notch
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 10,
                bottomTrailingRadius: 10,
                topTrailingRadius: 0,
                style: .continuous
            )
            .fill(.black)
            .frame(width: 184, height: 32)
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .allowsHitTesting(false)
    }
}

private struct PopoverHarness: View {
    @Bindable var state: PopoverState
    var body: some View {
        NowPlayingPopover(showLyrics: state.showLyrics, onToggleLyrics: { state.showLyrics.toggle() }, onSettings: {})
    }
}

/// records one window (even one parked under the desktop) to an h.264 movie with ScreenCaptureKit
final class WindowRecorder: NSObject, SCStreamOutput, @unchecked Sendable {
    private let windowID: CGWindowID
    private let size: CGSize
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var stream: SCStream?
    private var started = false
    private let queue = DispatchQueue(label: "velvet.recorder")

    @MainActor
    init(window: NSWindow, out: URL, scale: CGFloat) {
        windowID = CGWindowID(window.windowNumber)
        size = CGSize(width: window.frame.width * scale, height: window.frame.height * scale)
        try? FileManager.default.removeItem(at: out)
        writer = try! AVAssetWriter(outputURL: out, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000],
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
    }

    func start() async {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              let win = content.windows.first(where: { $0.windowID == windowID }) else {
            print("recorder: window not found"); exit(2)
        }
        let cfg = SCStreamConfiguration()
        cfg.width = Int(size.width)
        cfg.height = Int(size.height)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = false
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: win), configuration: cfg, delegate: nil)
        try? s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        writer.startWriting()
        do { try await s.startCapture() } catch { print("recorder:", error); exit(3) }
        stream = s
    }

    func stop() async {
        try? await stream?.stopCapture()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                self.input.markAsFinished()
                self.writer.finishWriting { c.resume() }
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) == .complete else { return }
        if !started {
            started = true
            writer.startSession(atSourceTime: sb.presentationTimeStamp)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { print(String(format: "recorder: first frame at song time %.3f", NowPlaying.shared.position())) }
            }
        }
        if input.isReadyForMoreMediaData { input.append(sb) }
    }
}
