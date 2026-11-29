import Foundation

// The device registry through the web host (SPEC_EXT_DEVICES §4 to §6): the same two mailbox
// endpoints as everything else, with three more ops. internal/web/api/mailbox.go is the other
// half.
//
// A server either keeps a registry or it doesn't, and this client learns which by asking for
// the device list. Every answer it acts on is a code, never the sentence beside it.

/// One device on a mailbox, as the host reports it. The relay knows a device's key and its
/// dates. Its name is sealed to the owner.
public struct DeviceRecord: Decodable, Sendable, Equatable {
    /// 32-byte Ed25519 public key: the device's name on the mailbox.
    public let publicKey: Data
    public let enrolledAt: Date
    /// Set once the device was removed. A removed key is refused for good.
    public let retiredAt: Date?
    /// Set on a device that joined through recovery: it can't act before this.
    public let eligibleAt: Date?
    /// The device's name, sealed to the owner. Read it with `name(keys:)`.
    public let sealedLabel: Data?

    public enum Standing: Sendable, Equatable {
        case active
        /// Joined through recovery and still inside its wait: visible, unable to act, and
        /// removable by any active device.
        case waiting
        case removed
    }

    public func standing(at now: Date = Date()) -> Standing {
        if retiredAt != nil { return .removed }
        if let eligibleAt, now < eligibleAt { return .waiting }
        return .active
    }

    /// The name the device was given, or "" when it has none or it can't be opened. A device
    /// with no name is still a device.
    public func name(keys: some AccountKeys) -> String {
        guard let sealedLabel, let blob = try? JSONDecoder().decode(SealedBlob.self, from: sealedLabel),
            let plain = try? blob.open(with: keys)
        else { return "" }
        return DeviceRecord.clipped(String(decoding: plain, as: UTF8.self))
    }

    /// The longest device name kept, in characters. It is a name, not a note.
    public static let maxNameLength = 64
    /// And in bytes. One character can be many bytes (a family emoji is 25), and the relay
    /// refuses a sealed name over 2048 bytes, so characters alone don't bound what is sent.
    public static let maxNameBytes = 256

    /// A name cut to both limits, on a character boundary.
    static func clipped(_ name: String) -> String {
        var kept = name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxNameLength)
        while kept.utf8.count > maxNameBytes { kept.removeLast() }
        return String(kept)
    }

    enum CodingKeys: String, CodingKey {
        case publicKey = "public"
        case enrolledAt = "enrolled_at"
        case retiredAt = "retired_at"
        case eligibleAt = "eligible_at"
        case sealedLabel = "sealed_label"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let key = Data(base64Encoded: try c.decode(String.self, forKey: .publicKey)), key.count == 32 else {
            throw DecodingError.dataCorruptedError(forKey: .publicKey, in: c, debugDescription: "not a device key")
        }
        publicKey = key
        enrolledAt = Date(timeIntervalSince1970: TimeInterval(try c.decode(Int64.self, forKey: .enrolledAt)))
        func date(_ k: CodingKeys) throws -> Date? {
            guard let s = try c.decodeIfPresent(Int64.self, forKey: k), s != 0 else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(s))
        }
        retiredAt = try date(.retiredAt)
        eligibleAt = try date(.eligibleAt)
        sealedLabel = (try c.decodeIfPresent(String.self, forKey: .sealedLabel))
            .flatMap { Data(base64Encoded: $0) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Where this device stands after asking to join a mailbox.
public enum DeviceEnrolment: Sendable, Equatable {
    /// On the mailbox. `first` when this request created the registry.
    case enrolled(first: Bool)
    /// On the mailbox through recovery and still inside its wait: listed, and refused until
    /// the wait ends or a device on the mailbox removes it.
    case waiting
    /// The server keeps a registry and this mailbox has no device on it yet. The caller asked
    /// not to be made the first, so the account key alone still opens it.
    case unclaimed
    /// The mailbox has devices and this isn't one of them. The way on is approval from a device
    /// that is, or recovery, and neither starts by itself.
    case needsApproval
    /// This server keeps no registry. Nothing to join, and nothing is wrong.
    case noRegistry
}

/// What a recovery request came back with.
public enum DeviceRecovery: Sendable, Equatable {
    /// The mailbox had no device on it, so there was nothing to wait for: this one is on it now.
    case enrolled
    /// On the mailbox, unable to act until then, and removable by any device still on it.
    case waiting(until: Date)
    /// An earlier request from this device stands.
    case alreadyAsked
    /// This device was removed from another one. A second request can't undo that.
    case cancelled
    /// The account's domain doesn't let a device join without approval.
    case disabled
}

extension Wire {
    struct Enrolled: Decodable {
        let device: DeviceRecord?
        let genesis: Bool?
    }
    struct Devices: Decodable { let devices: [DeviceRecord]? }
    struct Retired: Decodable { let device: DeviceRecord }
}

extension WebHostClient {
    /// This device's name on a mailbox: the public half of its own key. Nil with no key to use.
    public var devicePublicKey: Data? { currentDeviceKey?.publicKey }

    /// Asks for this device to be on the account's mailbox, and says where it stands.
    ///
    /// It reads the list first. A device that's already on the mailbox finds itself there and
    /// asks for nothing more. Any other answer goes on to ask to join: an empty list is an
    /// account with no first device yet, and a refused one is a device that's shut out, where
    /// the answer to the request says so. Run it each time the account is opened.
    ///
    /// The first device on a mailbox closes it to every client that holds the account key and
    /// isn't on the list. `claimFirst: false` is for a caller that can't yet let a second
    /// device on: it leaves an empty registry empty and answers `.unclaimed`.
    ///
    /// It never asks for recovery. That admits a device nobody approved, on a delay, and has to
    /// be something the person chose (`requestRecovery`).
    ///
    /// Returns nil with no device key to enrol: a keychain that couldn't be read, say.
    public func enrolThisDevice(
        _ keys: some AccountKeys, name: String? = nil, claimFirst: Bool = true
    ) async throws -> DeviceEnrolment? {
        guard let device = currentDeviceKey else { return nil }
        // The relay refuses the list to a device that isn't active on a mailbox that has devices.
        var shutOut = false
        do {
            let listed = try await devices(keys)
            if let mine = listed.first(where: { $0.publicKey == device.publicKey }) {
                switch mine.standing() {
                case .active: return .enrolled(first: false)
                case .waiting: return .waiting
                case .removed: return .needsApproval
                }
            }
            if listed.isEmpty, !claimFirst { return .unclaimed }
        } catch let error as APIError {
            // A server with no registry has nothing to join. Any other refusal is left to the
            // request below, whose answer tells the cases apart.
            if error.isNoRegistry { return .noRegistry }
            shutOut = error.isDeviceNotEnrolled
        }
        do {
            let answer: Wire.Enrolled = try await mailboxOp(
                try Self.enrolOp(device: device.publicKey, name: name, keys: keys), keys: keys)
            return .enrolled(first: answer.genesis ?? false)
        } catch let error as APIError {
            switch error.code {
            // A device that was refused the list and is told it's already on it has a record
            // and can't act: it is waiting out recovery.
            case "device_already_enrolled": return shutOut ? .waiting : .enrolled(first: false)
            case "device_approval_required": return .needsApproval
            case "unsupported": return .noRegistry
            default: throw error
            }
        }
    }

    /// Asks for this device to join with no approval, on the domain's delay: the way back for
    /// someone whose every other device is gone. The request waits in the open, every device
    /// still on the account sees it, and any of them can stop it by removing it. Only ever at
    /// the person's own asking.
    public func requestRecovery(_ keys: some AccountKeys, name: String? = nil) async throws -> DeviceRecovery {
        guard let device = currentDeviceKey else {
            throw APIError(status: 0, message: "This device has no key of its own to ask with.")
        }
        var op = try Self.enrolOp(device: device.publicKey, name: name, keys: keys)
        op["recovery"] = .bool(true)
        do {
            let answer: Wire.Enrolled = try await mailboxOp(op, keys: keys)
            // A mailbox that never had a device takes this one as its first, with no wait.
            guard answer.genesis != true, let until = answer.device?.eligibleAt else { return .enrolled }
            return .waiting(until: until)
        } catch let error as APIError {
            switch error.code {
            case "device_already_enrolled": return .alreadyAsked
            case "device_approval_required": return .cancelled
            case "device_recovery_disabled": return .disabled
            default: throw error
            }
        }
    }

    /// Every device on the mailbox, removed and waiting ones included: a removal is what an
    /// owner needs to be able to see.
    public func devices(_ keys: some AccountKeys) async throws -> [DeviceRecord] {
        let answer: Wire.Devices = try await mailboxOp(["op": .string("device_list")], keys: keys)
        return answer.devices ?? []
    }

    /// Lets another device onto the mailbox, vouched for by this one. The caller has already
    /// checked that the person means this device (the confirmation code, in pairing).
    ///
    /// The approval is signed over this exchange's nonce, so it can't be made ahead of time or
    /// spent twice. Only a device already on the mailbox can get that nonce, which is why the
    /// approving device does the enrolling and not the newcomer.
    @discardableResult
    public func approve(
        device newDevice: Data, name: String? = nil, keys: some AccountKeys, at: Date? = nil
    ) async throws -> DeviceRecord? {
        let address = keys.address
        let answer: Wire.Enrolled = try await mailboxOp(
            try Self.enrolOp(device: newDevice, name: name, keys: keys), keys: keys
        ) { nonce, mine, serverTime in
            // The relay refuses a date its own clock disagrees with, and a phone's clock is
            // often a few minutes out. So the server's clock dates the approval, and this
            // device's only when the server sends none.
            let approvedAt =
                at.map { Int64($0.timeIntervalSince1970) } ?? serverTime
                ?? Int64(Date().timeIntervalSince1970)
            return [
                "approver_signature": .string(
                    try mine.sign(
                        DeviceProof.approvalBytes(
                            address: address, device: newDevice, nonce: nonce, approvedAt: approvedAt)
                    ).base64EncodedString()),
                "approved_at": .int(Int(approvedAt)),
            ]
        }
        return answer.device
    }

    /// Removes a device from the mailbox. It has to be a different device from this one: a
    /// device can't remove itself, which is what keeps a mailbox from being left with none.
    /// Removing a device that is still waiting out recovery is how that request is refused.
    @discardableResult
    public func retire(device target: Data, keys: some AccountKeys) async throws -> DeviceRecord {
        let address = keys.address
        let answer: Wire.Retired = try await mailboxOp(
            ["op": .string("device_retire"), "device_public": .string(target.base64EncodedString())], keys: keys
        ) { nonce, mine, _ in
            [
                "approver_signature": .string(
                    try mine.sign(DeviceProof.retirementBytes(address: address, device: target, nonce: nonce))
                        .base64EncodedString())
            ]
        }
        return answer.device
    }

    /// A device's name, sealed to the account's own key for the relay to keep and not read.
    static func sealedName(_ name: String?, keys: some AccountKeys) throws -> Data? {
        let trimmed = DeviceRecord.clipped(name ?? "")
        guard !trimmed.isEmpty else { return nil }
        return try JSONEncoder().encode(SealedBlob.seal(Data(trimmed.utf8), to: [keys.x25519Public]))
    }

    private static func enrolOp(
        device: Data, name: String?, keys: some AccountKeys
    ) throws -> [String: MailboxOpValue] {
        var op: [String: MailboxOpValue] = [
            "op": .string("device_enroll"), "device_public": .string(device.base64EncodedString()),
        ]
        if let label = try sealedName(name, keys: keys) { op["device_label"] = .string(label.base64EncodedString()) }
        return op
    }
}
