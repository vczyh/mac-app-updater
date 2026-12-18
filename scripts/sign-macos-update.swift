import CryptoKit
import Foundation

// Pass the signing key only to this release step, never to the compiler or the app.
let env = ProcessInfo.processInfo.environment
let args = CommandLine.arguments
guard args.count == 6, ["arm64", "amd64"].contains(args[4]),
      let raw = Data(base64Encoded: env["APP_UPDATE_PRIVATE_KEY"] ?? ""),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw),
      key.publicKey.rawRepresentation.base64EncodedString() == env["APP_UPDATE_PUBLIC_KEY"] else {
    fputs("Expected ZIP, version, build, arch, output and matching Ed25519 signing keys.\n", stderr)
    exit(1)
}
let archive = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
let payload = try JSONSerialization.data(withJSONObject: [
    "version": args[2], "build": args[3], "os": "darwin", "arch": args[4], "minimumOS": 15,
    "bytes": archive.count, "digest": Data(SHA256.hash(data: archive)).base64EncodedString()
], options: .sortedKeys)
let envelope = try JSONSerialization.data(withJSONObject: [
    "payload": payload.base64EncodedString(),
    "signature": try key.signature(for: payload).base64EncodedString()
], options: .sortedKeys)
try envelope.write(to: URL(fileURLWithPath: args[5]), options: .atomic)
