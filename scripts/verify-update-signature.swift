import CryptoKit
import Foundation

// Verify using the public key embedded in the application, independently of
// the signing key supplied to generate_appcast.
guard CommandLine.arguments.count == 4,
      let key = Data(base64Encoded: CommandLine.arguments[1]),
      let signature = Data(base64Encoded: CommandLine.arguments[2]) else {
    fputs("Usage: verify-update-signature PUBLIC_KEY SIGNATURE ARCHIVE\n", stderr)
    exit(2)
}
do {
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key)
    let archive = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]), options: .mappedIfSafe)
    guard publicKey.isValidSignature(signature, for: archive) else {
        fputs("Update archive signature verification failed.\n", stderr)
        exit(1)
    }
    print("Update archive Ed25519 signature verified.")
} catch {
    fputs("Could not verify update archive: \(error.localizedDescription)\n", stderr)
    exit(1)
}
