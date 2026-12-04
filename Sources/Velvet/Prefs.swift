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
    var menuBar: Bool { didSet { d.set(menuBar, forKey: "menuBar") } }
    var musicOnly: Bool { didSet { d.set(musicOnly, forKey: "musicOnly") } }
    /// display UUID for the artwork (desktop + lock screen); empty = the menu bar display
    var artworkDisplay: String { didSet { d.set(artworkDisplay, forKey: "artworkDisplay") } }

    /// transient: lyrics panels currently open
    var lockLyrics = false
    var desktopLyrics = false

    init() {
        d.register(defaults: [
            "lockScreen": true, "lockLinger": LockLinger.fiveMinutes.rawValue,
            "desktop": false, "animatedArtwork": true, "menuBar": true, "musicOnly": true,
        ])
        lockScreen = d.bool(forKey: "lockScreen")
        lockLinger = LockLinger(rawValue: d.integer(forKey: "lockLinger")) ?? .fiveMinutes
        desktop = d.bool(forKey: "desktop")
        animatedArtwork = d.bool(forKey: "animatedArtwork")
        menuBar = d.bool(forKey: "menuBar")
        musicOnly = d.bool(forKey: "musicOnly")
        artworkDisplay = d.string(forKey: "artworkDisplay") ?? ""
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
