// Release tool: Ed25519 keys and signatures for Rex Float updates (the app checks them with the public key in
// Sources/App/Updates.swift). The private key comes on stdin as base64, never as an argument or in a file.
//   sign-update generate        prints a new private key (base64)
//   sign-update public          private key on stdin → public key (base64)
//   sign-update sign FILE       private key on stdin → signature of FILE (base64)
//   sign-update verify FILE SIG PUBLIC   exits 0 when SIG is FILE's signature for PUBLIC
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func privateKeyFromStdin() -> Curve25519.Signing.PrivateKey {
    let text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let raw = Data(base64Encoded: text), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
        fail("no valid private key on stdin")
    }
    return key
}

func contents(_ path: String) -> Data {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return data
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "generate":
    print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
case "public":
    print(privateKeyFromStdin().publicKey.rawRepresentation.base64EncodedString())
case "sign" where args.count == 2:
    let key = privateKeyFromStdin()
    guard let signature = try? key.signature(for: contents(args[1])) else { fail("signing failed") }
    print(signature.base64EncodedString())
case "verify" where args.count == 4:
    guard let signature = Data(base64Encoded: args[2]), let raw = Data(base64Encoded: args[3]),
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { fail("bad signature or key") }
    exit(key.isValidSignature(signature, for: contents(args[1])) ? 0 : 1)
default:
    fail("usage: sign-update generate | public | sign FILE | verify FILE SIGNATURE PUBLIC")
}
