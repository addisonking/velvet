import CryptoKit
import Foundation
import Testing
@testable import Velvet

@MainActor
struct UpdateCheckerTests {
    @Test func parsesNewerReleaseAndIgnoresCurrent() {
        let json = """
        {
          "tag_name": "v1.1.0",
          "html_url": "https://github.com/addisonking/velvet/releases/tag/v1.1.0",
          "assets": [
            {
              "name": "Velvet.dmg",
              "browser_download_url": "https://github.com/addisonking/velvet/releases/download/v1.1.0/Velvet.dmg"
            },
            {
              "name": "Velvet.zip",
              "browser_download_url": "https://github.com/addisonking/velvet/releases/download/v1.1.0/Velvet.zip"
            },
            {
              "name": "Velvet.zip.sig",
              "browser_download_url": "https://github.com/addisonking/velvet/releases/download/v1.1.0/Velvet.zip.sig"
            }
          ]
        }
        """.data(using: .utf8)!

        let newer = UpdateChecker.parseRelease(from: json, currentVersion: "1.0.0")
        #expect(newer?.version == "1.1.0")
        #expect(newer?.downloadURL.lastPathComponent == "Velvet.zip")
        #expect(newer?.signatureURL.lastPathComponent == "Velvet.zip.sig")

        // unsigned releases are never offered
        let unsigned = String(data: json, encoding: .utf8)!
            .replacingOccurrences(of: "\"Velvet.zip.sig\"", with: "\"other.txt\"")
            .data(using: .utf8)!
        #expect(UpdateChecker.parseRelease(from: unsigned, currentVersion: "1.0.0") == nil)

        // same or older version should not offer an update
        #expect(UpdateChecker.parseRelease(from: json, currentVersion: "1.1.0") == nil)
        #expect(UpdateChecker.parseRelease(from: json, currentVersion: "1.2.0") == nil)
        #expect(UpdateChecker.isNewerVersion("1.10.0", than: "1.2.0"))
        #expect(!UpdateChecker.isNewerVersion("1.0.0", than: "1.0.0"))
    }

    @Test func unpacksClearsQuarantineAndAtomicallySwapsLocalBuild() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("velvet-updater-test-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: sandbox) }

        let oldApp = sandbox.appendingPathComponent("target/Velvet.app")
        let srcApp = sandbox.appendingPathComponent("release/Velvet.app")
        try fm.createDirectory(at: oldApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try fm.createDirectory(at: srcApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try "1.0.0".write(to: oldApp.appendingPathComponent("Contents/version.txt"), atomically: true, encoding: .utf8)
        try "1.1.0".write(to: srcApp.appendingPathComponent("Contents/version.txt"), atomically: true, encoding: .utf8)

        // package zip identically to package-release.sh (`ditto -c -k --sequesterRsrc --keepParent`)
        let zipURL = sandbox.appendingPathComponent("Velvet.zip")
        let pack = Process()
        pack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        pack.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", srcApp.path, zipURL.path]
        try pack.run()
        pack.waitUntilExit()
        #expect(pack.terminationStatus == 0)

        // unpack + strip quarantine via UpdateChecker
        let workDir = sandbox.appendingPathComponent("work")
        let stagedApp = try UpdateChecker.unpackAndPrepareApp(fromZip: zipURL, into: workDir)
        #expect(fm.fileExists(atPath: stagedApp.path))

        // verify atomic swap replaces the existing build cleanly (without launching open)
        let script = UpdateChecker.atomicSwapScript(pid: 999_999, stagedApp: stagedApp, targetApp: oldApp)
            .replacingOccurrences(of: "open '\(oldApp.path)'", with: "true")
        let swap = Process()
        swap.executableURL = URL(fileURLWithPath: "/bin/zsh")
        swap.arguments = ["-c", script]
        try swap.run()
        swap.waitUntilExit()
        #expect(swap.terminationStatus == 0)

        let updatedVersion = try String(contentsOf: oldApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        #expect(updatedVersion == "1.1.0")
        #expect(!fm.fileExists(atPath: oldApp.path + ".velvet-backup"))
    }

    @Test func stagedUpdateMustMatchBundleAndBeNewer() throws {
        let fm = FileManager.default
        let app = fm.temporaryDirectory.appendingPathComponent("velvet-staged-\(UUID().uuidString)/Velvet.app")
        defer { try? fm.removeItem(at: app.deletingLastPathComponent()) }
        try fm.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)

        func writeInfo(id: String, version: String) throws {
            let info: NSDictionary = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version]
            try info.write(to: app.appendingPathComponent("Contents/Info.plist"))
        }

        try writeInfo(id: "com.velvet.app", version: "1.2.0")
        #expect(throws: Never.self) {
            try UpdateChecker.validateStagedApp(app, bundleIdentifier: "com.velvet.app", currentVersion: "1.1.5")
        }
        // signed-but-older zip served under a newer tag is a downgrade
        #expect(throws: (any Error).self) {
            try UpdateChecker.validateStagedApp(app, bundleIdentifier: "com.velvet.app", currentVersion: "1.2.0")
        }
        try writeInfo(id: "com.example.other", version: "9.0.0")
        #expect(throws: (any Error).self) {
            try UpdateChecker.validateStagedApp(app, bundleIdentifier: "com.velvet.app", currentVersion: "1.1.5")
        }
    }

    @Test func signatureVerification() throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation.base64EncodedString()
        let zip = Data("velvet release".utf8)
        let sig = try key.signature(for: zip).base64EncodedString()

        #expect(UpdateChecker.isValidSignature(sig + "\n", for: zip, publicKey: pub))
        #expect(!UpdateChecker.isValidSignature(sig, for: Data("tampered".utf8), publicKey: pub))
        #expect(!UpdateChecker.isValidSignature(sig, for: zip))
        #expect(!UpdateChecker.isValidSignature("garbage", for: zip, publicKey: pub))
    }
}
