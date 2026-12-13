import AppKit
import CryptoKit
import Foundation
import Observation
import os

private let updateLog = Logger(subsystem: "com.velvet.app", category: "update")

struct ReleaseInfo: Sendable, Equatable {
    let version: String
    let downloadURL: URL
    let signatureURL: URL
    let releaseURL: URL
}

@Observable
@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()
    static let repo = "addisonking/velvet"
    // ed25519 public key; the private key lives only in the maintainer's keychain (scripts/sign-release.sh)
    nonisolated static let updatePublicKey = "NlnYjkUafYCk3xSybSmo1A/bvrK7dEhcf27V50EvsKQ="

    private(set) var availableRelease: ReleaseInfo?
    private(set) var isChecking = false
    private(set) var isUpdating = false
    private(set) var statusMessage: String?

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    func checkForUpdates(userInitiated: Bool = false) async {
        guard !isChecking else { return }
        isChecking = true
        statusMessage = nil
        defer { isChecking = false }

        guard let url = URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest") else { return }
        var req = URLRequest(url: url)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Velvet/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 {
                availableRelease = nil
                if userInitiated { statusMessage = "Up to date" }
                return
            }
            guard code == 200 else {
                updateLog.error("latest release check returned \(code, privacy: .public)")
                if userInitiated { statusMessage = "Couldn't check" }
                return
            }

            if let release = Self.parseRelease(from: data, currentVersion: currentVersion) {
                availableRelease = release
            } else {
                availableRelease = nil
                if userInitiated { statusMessage = "Up to date" }
            }
        } catch {
            updateLog.error("update check failed: \(error.localizedDescription, privacy: .public)")
            if userInitiated { statusMessage = "Offline" }
        }
    }

    static func parseRelease(from data: Data, currentVersion: String) -> ReleaseInfo? {
        guard let payload = try? JSONDecoder().decode(GitHubRelease.self, from: data) else {
            return nil
        }
        let remoteVersion = payload.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        guard isNewerVersion(remoteVersion, than: currentVersion),
              let asset = payload.assets.first(where: { $0.name.hasSuffix(".zip") }),
              let sigAsset = payload.assets.first(where: { $0.name == asset.name + ".sig" }),
              let downloadURL = URL(string: asset.browserDownloadUrl),
              let signatureURL = URL(string: sigAsset.browserDownloadUrl),
              let releaseURL = URL(string: payload.htmlUrl) else {
            return nil
        }
        return ReleaseInfo(version: remoteVersion, downloadURL: downloadURL, signatureURL: signatureURL, releaseURL: releaseURL)
    }

    nonisolated static func isValidSignature(_ signatureBase64: String, for zip: Data, publicKey: String = updatePublicKey) -> Bool {
        guard let keyData = Data(base64Encoded: publicKey),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = Data(base64Encoded: signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        return key.isValidSignature(signature, for: zip)
    }

    nonisolated static func isNewerVersion(_ remote: String, than current: String) -> Bool {
        remote.compare(current, options: .numeric) == .orderedDescending
    }

    nonisolated static func unpackAndPrepareApp(fromZip zipURL: URL, into workDir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-xk", zipURL.path, workDir.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0 else {
            throw UpdateError.unpackFailed
        }

        let newApp = workDir.appendingPathComponent("Velvet.app")
        guard FileManager.default.fileExists(atPath: newApp.path) else {
            throw UpdateError.appMissing
        }

        let xattr = Process()
        xattr.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        xattr.arguments = ["-cr", newApp.path]
        xattr.standardOutput = FileHandle.nullDevice
        xattr.standardError = FileHandle.nullDevice
        try? xattr.run()
        xattr.waitUntilExit()

        if FileManager.default.fileExists(atPath: newApp.appendingPathComponent("Contents/Info.plist").path) {
            let sign = Process()
            sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            sign.arguments = [
                "--force", "--deep", "--sign", "-",
                "--preserve-metadata=entitlements,requirements,flags,runtime",
                newApp.path,
            ]
            sign.standardOutput = FileHandle.nullDevice
            sign.standardError = FileHandle.nullDevice
            try sign.run()
            sign.waitUntilExit()
            guard sign.terminationStatus == 0 else {
                throw UpdateError.signFailed
            }
        }

        return newApp
    }

    // the zip signature covers Info.plist, so trust the bundled version over the unsigned release tag
    nonisolated static func validateStagedApp(_ app: URL, bundleIdentifier: String?, currentVersion: String) throws {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let stagedID = info["CFBundleIdentifier"] as? String,
              let stagedVersion = info["CFBundleShortVersionString"] as? String else {
            throw UpdateError.appMissing
        }
        guard stagedID == bundleIdentifier, isNewerVersion(stagedVersion, than: currentVersion) else {
            throw UpdateError.notNewer
        }
    }

    private nonisolated static func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    nonisolated static func atomicSwapScript(pid: Int32, stagedApp: URL, targetApp: URL) -> String {
        let backup = shellQuote(targetApp.path + ".velvet-backup")
        let target = shellQuote(targetApp.path)
        let staged = shellQuote(stagedApp.path)
        let workDir = shellQuote(stagedApp.deletingLastPathComponent().path)
        return """
        i=0
        while kill -0 \(pid) 2>/dev/null && [ $i -lt 150 ]; do sleep 0.2; i=$((i + 1)); done
        rm -rf \(backup)
        mv \(target) \(backup) || exit 1
        if mv \(staged) \(target); then
          rm -rf \(backup) \(workDir)
          open \(target)
        else
          mv \(backup) \(target)
          open \(target)
          exit 1
        fi
        """
    }

    func installAvailableUpdate() async {
        guard let release = availableRelease, !isUpdating else { return }
        let currentApp = Bundle.main.bundleURL
        guard currentApp.pathExtension == "app" else {
            statusMessage = "Move Velvet to /Applications to update"
            return
        }
        let parentDir = currentApp.deletingLastPathComponent().path
        guard FileManager.default.isWritableFile(atPath: parentDir) else {
            statusMessage = parentDir == "/Applications"
                ? "Need write permission in /Applications"
                : "Move Velvet to /Applications to update"
            return
        }

        isUpdating = true
        statusMessage = "Downloading v\(release.version)…"

        do {
            let (tmpZip, response) = try await URLSession.shared.download(from: release.downloadURL)
            defer { try? FileManager.default.removeItem(at: tmpZip) }

            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                throw UpdateError.downloadFailed
            }

            let (sigData, sigResponse) = try await URLSession.shared.data(from: release.signatureURL)
            guard (sigResponse as? HTTPURLResponse)?.statusCode == 200,
                  let sig = String(data: sigData, encoding: .utf8),
                  Self.isValidSignature(sig, for: try Data(contentsOf: tmpZip)) else {
                throw UpdateError.badSignature
            }

            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("velvet-update-\(UUID().uuidString)")
            let bundleID = Bundle.main.bundleIdentifier
            let current = currentVersion
            let newApp = try await Task.detached(priority: .userInitiated) {
                let app = try Self.unpackAndPrepareApp(fromZip: tmpZip, into: workDir)
                try Self.validateStagedApp(app, bundleIdentifier: bundleID, currentVersion: current)
                return app
            }.value

            let script = Self.atomicSwapScript(
                pid: ProcessInfo.processInfo.processIdentifier,
                stagedApp: newApp,
                targetApp: currentApp
            )

            let updater = Process()
            updater.executableURL = URL(fileURLWithPath: "/bin/zsh")
            updater.arguments = ["-c", script]
            try updater.run()

            NSApplication.shared.terminate(nil)
        } catch UpdateError.badSignature {
            updateLog.error("update signature invalid")
            statusMessage = "Update signature invalid"
            isUpdating = false
        } catch {
            updateLog.error("update install failed: \(error.localizedDescription, privacy: .public)")
            statusMessage = "Update failed"
            isUpdating = false
        }
    }

    enum UpdateError: Error {
        case downloadFailed
        case unpackFailed
        case appMissing
        case signFailed
        case badSignature
        case notNewer
    }

    private struct GitHubRelease: Decodable {
        let tagName: String
        let htmlUrl: String
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlUrl = "html_url"
            case assets
        }

        struct Asset: Decodable {
            let name: String
            let browserDownloadUrl: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadUrl = "browser_download_url"
            }
        }
    }
}
