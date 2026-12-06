import SwiftUI
import Observation

enum PlayerControl {
    case lyrics, output
}

enum LockLinger: Int, CaseIterable, Identifiable {
    case off = 0
    case twoMinutes = 120
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case whilePlaying = -1

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .off: "Off"
        case .twoMinutes: "2 minutes"
        case .fiveMinutes: "5 minutes"
        case .fifteenMinutes: "15 minutes"
        case .whilePlaying: "While playing"
        }
    }
}

@MainActor @Observable
final class Prefs {
    static let shared = Prefs()
    private let d = UserDefaults.standard

    var lockScreen: Bool { didSet { d.set(lockScreen, forKey: "lockScreen") } }
    var lockLinger: LockLinger { didSet { d.set(lockLinger.rawValue, forKey: "lockLinger") } }
    var desktop: Bool { didSet { d.set(desktop, forKey: "desktop") } }
    var animatedArtwork: Bool { didSet { d.set(animatedArtwork, forKey: "animatedArtwork") } }
    /// apple music's animated album covers on the lock screen, where an album has one
    var motionArtwork: Bool { didSet { d.set(motionArtwork, forKey: "motionArtwork") } }
    var menuBar: Bool { didSet { d.set(menuBar, forKey: "menuBar") } }
    var musicOnly: Bool { didSet { d.set(musicOnly, forKey: "musicOnly") } }
    /// display UUIDs for the desktop and lock screen artwork; empty = the menu bar display.
    /// the desktop keeps the old "artworkDisplay" key so an existing pick carries over
    var desktopDisplay: String { didSet { d.set(desktopDisplay, forKey: "artworkDisplay") } }
    var lockDisplay: String { didSet { d.set(lockDisplay, forKey: "lockDisplay") } }

    /// saved lyrics open state for lock screen and desktop (skipped in snapshot/record runs)
    private static let isHarness = CommandLine.arguments.contains("--snapshot") || CommandLine.arguments.contains("--record")
    var lockLyrics: Bool { didSet { if !Self.isHarness { d.set(lockLyrics, forKey: "lockLyrics") } } }
    var desktopLyrics: Bool { didSet { if !Self.isHarness { d.set(desktopLyrics, forKey: "desktopLyrics") } } }

    init() {
        d.register(defaults: [
            "lockScreen": true, "lockLinger": LockLinger.fiveMinutes.rawValue,
            "desktop": false, "animatedArtwork": true, "motionArtwork": true, "menuBar": true, "musicOnly": true,
            "lockLyrics": false, "desktopLyrics": false,
        ])
        lockScreen = d.bool(forKey: "lockScreen")
        lockLinger = LockLinger(rawValue: d.integer(forKey: "lockLinger")) ?? .fiveMinutes
        desktop = d.bool(forKey: "desktop")
        animatedArtwork = d.bool(forKey: "animatedArtwork")
        motionArtwork = d.bool(forKey: "motionArtwork")
        menuBar = d.bool(forKey: "menuBar")
        musicOnly = d.bool(forKey: "musicOnly")
        desktopDisplay = d.string(forKey: "artworkDisplay") ?? ""
        lockDisplay = d.string(forKey: "lockDisplay") ?? ""
        lockLyrics = d.bool(forKey: "lockLyrics")
        desktopLyrics = d.bool(forKey: "desktopLyrics")
    }

    /// velvet lives in the menu bar, never the dock
    func applyDockPolicy() {
        NSApp.setActivationPolicy(.accessory)
    }
}

/// re-runs `apply` whenever any observable it reads changes
@MainActor
func track(_ apply: @escaping @MainActor () -> Void) {
    withObservationTracking {
        apply()
    } onChange: {
        DispatchQueue.main.async { track(apply) }
    }
}
