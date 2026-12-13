// signs a release zip with the ed25519 update key
// usage: VELVET_UPDATE_PRIVATE_KEY=<base64> [VELVET_UPDATE_PUBLIC_KEY=<base64>] swift scripts/sign-update.swift Velvet.zip > Velvet.zip.sig
import CryptoKit
import Foundation

guard let keyB64 = ProcessInfo.processInfo.environment["VELVET_UPDATE_PRIVATE_KEY"],
      let keyData = Data(base64Encoded: keyB64),
      CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("missing VELVET_UPDATE_PRIVATE_KEY or zip path\n".utf8))
    exit(1)
}

let key = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
// refuse to sign with a key the shipped app won't trust, or every client's updater breaks
if let expected = ProcessInfo.processInfo.environment["VELVET_UPDATE_PUBLIC_KEY"],
   key.publicKey.rawRepresentation.base64EncodedString() != expected {
    FileHandle.standardError.write(Data("private key doesn't match the app's embedded public key\n".utf8))
    exit(1)
}
let zip = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let signature = try key.signature(for: zip)
guard key.publicKey.isValidSignature(signature, for: zip) else { exit(1) }
print(signature.base64EncodedString())
