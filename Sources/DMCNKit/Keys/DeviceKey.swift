import Crypto
import Foundation

// This device's own signing key on one mailbox (SPEC_EXT_DEVICES §2).
//
// It answers a different question from the account key. The account key says whose mailbox this
// is; the device key says the request comes from a device the owner approved. A relay that keeps
// a device registry asks for both once a mailbox has enrolled a device, so an account key copied
// out of a backup opens nothing by itself.
//
// That only holds if the key never travels: it's made on the device, kept apart from the
// account's keys, and never written to a backup. One key per account, not per device, so two
// accounts on one phone don't show a relay the same key.

/// The device's signing key for one account. Where it lives is the app's decision.
public protocol DeviceKey: Sendable {
    /// 32-byte Ed25519 public key: the device's name on the mailbox.
    var publicKey: Data { get }
    /// Ed25519 signature over `message`, exactly as given: callers prepend the context tag.
    func sign(_ message: Data) throws -> Data
}

/// A device key held in process memory. Never print one: it has no description on purpose.
public struct SoftwareDeviceKey: DeviceKey {
    private let signing: Curve25519.Signing.PrivateKey

    public init() {
        signing = .init()
    }

    /// From the 32-byte seed `seed` gave.
    public init(seed: Data) throws {
        signing = try .init(rawRepresentation: seed)
    }

    /// The private seed, for the one place that stores it on this device. It belongs in no backup,
    /// log or message.
    public var seed: Data { signing.rawRepresentation }

    public var publicKey: Data { signing.publicKey.rawRepresentation }

    public func sign(_ message: Data) throws -> Data {
        try signing.signature(for: message)
    }
}

/// What a device key signs (SPEC_EXT_DEVICES §7). Each signature has a tag of its own, so one can
/// never be presented as another.
///
/// Other halves: open-dmcn cmd/dmcnd/web/src/lib/crypto/deviceKey.ts, and Go's
/// internal/core/identity/device.go. The shared vectors are in `DeviceKeyTests`.
public enum DeviceProof {
    /// The bytes a device signs to answer a relay's challenge: a tag, then the nonce.
    ///
    /// The relay picks the challenge, and a device signs what it's handed. The tag is what stops a
    /// relay passing off some other device message as a nonce and keeping the signature.
    public static func challengeBytes(nonce: Data) -> Data {
        Data("dmcn-device-challenge-v1\0".utf8) + nonce
    }

    /// The bytes a device signs to send one message through a host that sends for it: a tag, then
    /// the hash of the envelope, which is what the account's own signature on the send covers.
    public static func sendBytes(envelopeHash: Data) -> Data {
        Data("dmcn-device-send-v1\0".utf8) + envelopeHash
    }

    /// The bytes a device on a mailbox signs to let another one join.
    ///
    /// Each part closes a replay: the address, so an approval on one mailbox is worth nothing on
    /// another; the new device's key; the nonce of this exchange, so it can't be saved and spent
    /// later; and the moment the approver says the device joined, in seconds, big-endian.
    public static func approvalBytes(address: String, device: Data, nonce: Data, approvedAt: Int64) -> Data {
        var at = UInt64(bitPattern: approvedAt).bigEndian
        return Data("dmcn-device-approve-v1\0".utf8) + Data(address.lowercased().utf8) + device + nonce
            + Data(bytes: &at, count: 8)
    }

    /// The bytes a device on a mailbox signs to remove another one. No time: nothing later
    /// depends on when a device lost access.
    public static func retirementBytes(address: String, device: Data, nonce: Data) -> Data {
        Data("dmcn-device-retire-v1\0".utf8) + Data(address.lowercased().utf8) + device + nonce
    }
}
