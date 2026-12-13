import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView())
            host.sizingOptions = .preferredContentSize
            let w = NSWindow(contentViewController: host)
            w.title = "Velvet"
            w.styleMask = [.titled, .closable, .fullSizeContentView]
            w.titlebarAppearsTransparent = true
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}

/// one short page: where velvet shows up, and a couple of basics
struct SettingsView: View {
    @Bindable var p = Prefs.shared
    let updater = UpdateChecker.shared
    @State private var launchAtLogin = LoginItem.isEnabled

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $p.lockScreen) {
                    HStack {
                        Text("Lock Screen")
                        Spacer()
                        let playing = NowPlaying.shared.hasTrack
                        Button("Preview") { AppDelegate.shared?.lockScreen.showPreview() }
                            .controlSize(.small)
                            .disabled(!playing)
                            .help(playing ? "Show the Lock Screen layout now" : "Play something to preview")
                    }
                }
                if p.lockScreen {
                    Picker("Keep display awake", selection: $p.lockLinger) {
                        ForEach(LockLinger.allCases) { Text($0.title).tag($0) }
                    }
                    displayPicker("Artwork on", selection: $p.lockDisplay)
                    Toggle("Animated album covers", isOn: $p.motionArtwork)
                        .help("Plays Apple Music's motion artwork when the album has one")
                }
                Toggle("Desktop", isOn: $p.desktop)
                if p.desktop {
                    Toggle("Animate backdrop", isOn: $p.animatedArtwork)
                    displayPicker("Artwork on", selection: $p.desktopDisplay)
                }
                Toggle("Song in menu bar", isOn: $p.menuBar)
            } header: {
                Text("Show Velvet on")
            }

            Section {
                Toggle("Launch at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in
                        LoginItem.set(on)
                        launchAtLogin = LoginItem.isEnabled
                    }
                Toggle("Music only", isOn: $p.musicOnly)
                LabeledContent("Version \(updater.currentVersion)") {
                    if let release = updater.availableRelease {
                        Button(updater.isUpdating ? "Installing…" : "Install v\(release.version)") {
                            Task { await updater.installAvailableUpdate() }
                        }
                        .disabled(updater.isUpdating)
                    } else {
                        Button(updater.isChecking ? "Checking…" : "Check for Updates") {
                            Task { await updater.checkForUpdates(userInitiated: true) }
                        }
                        .disabled(updater.isChecking)
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 14) {
                    if let message = updater.statusMessage {
                        Text(message)
                    }
                    Text("Music only ignores regular videos in your browser and video players.")
                    HStack {
                        Spacer()
                        Text("Lyrics from LRCLIB")
                    }
                    .foregroundStyle(.tertiary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(width: 400)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.smooth(duration: 0.25), value: p.lockScreen)
        .animation(.smooth(duration: 0.25), value: p.desktop)
    }

    @ViewBuilder
    private func displayPicker(_ title: String, selection: Binding<String>) -> some View {
        if NSScreen.screens.count > 1 {
            Picker(title, selection: selection) {
                Text("Main display").tag("")
                ForEach(NSScreen.screens, id: \.self) { screen in
                    Text(screen.localizedName).tag(screen.displayUUID ?? "")
                }
            }
        }
    }
}

/// launch at login. SMAppService first; if macOS refuses (it does when a stale login-item record
/// for another copy of the app is stuck in its database), fall back to a plain per-user LaunchAgent.
@MainActor
enum LoginItem {
    private static let agentURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/LaunchAgents/com.velvet.app.launcher.plist")

    /// rewrite an older agent (which launched through /usr/bin/open and showed up as "open")
    static func migrate() {
        guard FileManager.default.fileExists(atPath: agentURL.path),
              let data = try? Data(contentsOf: agentURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              plist["AssociatedBundleIdentifiers"] == nil else { return }
        writeAgent()
    }

    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled || FileManager.default.fileExists(atPath: agentURL.path)
    }

    static func set(_ on: Bool) {
        if on {
            do {
                try SMAppService.mainApp.register()
            } catch {
                writeAgent()
            }
        } else {
            try? SMAppService.mainApp.unregister()
            try? FileManager.default.removeItem(at: agentURL)
        }
    }

    private static func writeAgent() {
        let plist: [String: Any] = [
            "Label": "com.velvet.app.launcher",
            // launch velvet itself (not /usr/bin/open) and tie it to our bundle id, so login items and
            // the background-activity notice show "Velvet"
            "ProgramArguments": [Bundle.main.executablePath ?? Bundle.main.bundlePath + "/Contents/MacOS/Velvet"],
            "AssociatedBundleIdentifiers": [Bundle.main.bundleIdentifier ?? "com.velvet.app"],
            "RunAtLoad": true,
            "ProcessType": "Interactive",
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
        try? FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: agentURL)
    }
}
