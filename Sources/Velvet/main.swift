import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?

    let settings = SettingsWindowController()
    private(set) var lockScreen: LockScreenController!
    private var menuBar: MenuBarController!
    private var desktop: DesktopController!

    func applicationDidFinishLaunching(_ note: Notification) {
        AppDelegate.shared = self
        if let i = CommandLine.arguments.firstIndex(of: "--record") {
            NowPlaying.shared.start()
            Snapshot.record(Array(CommandLine.arguments[(i + 1)...]))
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--snapshot") {
            NowPlaying.shared.start()
            Snapshot.run(Array(CommandLine.arguments[(i + 1)...]))
            return
        }
        Prefs.shared.applyDockPolicy()
        LoginItem.migrate()
        NSApp.mainMenu = buildMainMenu()

        NowPlaying.shared.start()
        // only listen to system audio while something is actually playing
        track {
            let np = NowPlaying.shared
            AudioLevels.shared.setActive(np.hasTrack && np.isPlaying && WaveformDemand.shared.any)
        }
        lockScreen = LockScreenController()
        desktop = DesktopController()
        menuBar = MenuBarController()
        menuBar.openSettings = { [weak self] in self?.settings.show() }
        Task { await UpdateChecker.shared.checkForUpdates() }

        if CommandLine.arguments.contains("--preview-lock") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.lockScreen.showPreview() }
        }
        if CommandLine.arguments.contains("--settings") { settings.show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        settings.show()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc func openSettings() { settings.show() }

    @objc func checkForUpdates() {
        Task { await UpdateChecker.shared.checkForUpdates(userInitiated: true) }
    }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let app = NSMenu()
        app.addItem(withTitle: "About Velvet", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(withTitle: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide Velvet", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit Velvet", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = app
        main.addItem(appItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = window
        main.addItem(windowItem)
        return main
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
