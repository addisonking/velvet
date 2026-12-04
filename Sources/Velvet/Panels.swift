import AppKit
import SwiftUI

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

class OverlayPanel: NSPanel {
    var allowsKey = true
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
    }
}

extension NSScreen {
    /// stable across reboots and unique even for two identical monitors
    var displayUUID: String? {
        guard let n = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// where each surface's artwork goes: the display picked in settings, or the menu bar display
    @MainActor static var desktopArtwork: NSScreen? { screen(for: Prefs.shared.desktopDisplay) }
    @MainActor static var lockArtwork: NSScreen? { screen(for: Prefs.shared.lockDisplay) }

    private static func screen(for id: String) -> NSScreen? {
        screens.first { !id.isEmpty && $0.displayUUID == id } ?? screens.first
    }
}
