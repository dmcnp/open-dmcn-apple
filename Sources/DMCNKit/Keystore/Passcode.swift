import Crypto
import Foundation

/// The code that opens an exported key file, matching the browser's src/lib/crypto/passcode.ts.
///
/// It is generated, never chosen: 25 Crockford base32 characters, 125 bits, shown in five groups
/// of five in lowercase. At that entropy a memory-hard KDF buys nothing, so the file key is
/// HKDF-SHA256 of the code under a salt the file carries.
public enum Passcode {
    /// Crockford base32: no i, l, o or u, so a code survives being read aloud or written down.
    private static let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")
    private static let groupLength = 5
    public static let length = 25

    /// Keeps this key from ever being the same as another derivation of the same bytes.
    private static let info = Data("dmcn-key-export-passcode-v1".utf8)

    /// What a code looks like, for a placeholder or an error.
    public static let example = format(String(repeating: "x", count: length))

    /// A fresh code, grouped for display.
    public static func generate() -> String {
        var generator = SystemRandomNumberGenerator()
        // 256 is a multiple of 32, so masking a random byte is uniform.
        return format(
            String((0..<length).map { _ in alphabet[Int(UInt8.random(in: .min ... .max, using: &generator) & 31)] }))
    }

    /// The canonical 25 lowercase characters from whatever was typed or pasted. Case, spaces and
    /// dashes don't matter, and the letters Crockford folds onto digits are folded: o to 0, i and
    /// l to 1. Throws `KeystoreError.notAPasscode` when what is left isn't a code.
    public static func normalize(_ input: String) throws -> String {
        let folded = input.lowercased().unicodeScalars.compactMap { scalar -> Character? in
            if scalar == "-" || scalar.properties.isWhitespace { return nil }
            switch scalar {
            case "o": return "0"
            case "i", "l": return "1"
            default: return Character(scalar)
            }
        }
        guard folded.count == length, folded.allSatisfy(alphabet.contains) else { throw KeystoreError.notAPasscode }
        return String(folded)
    }

    public static func format(_ code: String) -> String {
        let characters = Array(code)
        return stride(from: 0, to: characters.count, by: groupLength)
            .map { String(characters[$0..<min($0 + groupLength, characters.count)]) }
            .joined(separator: "-")
    }

    /// The AES-256-GCM key a code opens, in any form `normalize` accepts.
    static func key(_ code: String, salt: Data) throws -> SymmetricKey {
        var material = Data(try normalize(code).utf8)
        defer { secureZero(&material) }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: material), salt: salt, info: info, outputByteCount: 32)
    }
}
