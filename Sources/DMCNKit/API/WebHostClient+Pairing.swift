import Crypto
import Foundation

// Asking to be let onto a mailbox (SPEC_EXT_DEVICES §8): the newcomer's half of pairing. Other
// halves: open-dmcn cmd/dmcnd/web/src/lib/crypto/pairing.ts and Go's internal/core/pairing.
//
// The newcomer has no standing on the mailbox, so it asks through a throwaway identity: a
// self-signed record that expires in minutes, and a message from it into the account's mailbox
// carrying this device's public key. A device already on the account shows the request, and the
// person types in the code this device shows. That device then enrols this one.
//
// This client is for a device that already holds the account's keys, from a backup or a sign-in
// that came before the mailbox had devices. Such a device needs the approval and nothing else
// (§8, last paragraph). The approver can't tell, so it still sends its answer to the throwaway
// address, and treats a failed send as a failed approval. So this client opens the throwaway
// mailbox for the answer to land in, never reads it, and deletes it once this device is let on.

/// A pairing request that has been sent, and what the person has to do with it.
public struct PairingRequest: Sendable {
    /// Twelve digits in three groups, such as `0428-9173-5560`. The approving device shows the
    /// first two groups and asks for the last to be typed in.
    public let code: String
    /// When the throwaway identity lapses and a new request is needed.
    public let expiresAt: Date

    let discard: @Sendable () async -> Void

    public init(code: String, expiresAt: Date, discard: @escaping @Sendable () async -> Void = {}) {
        self.code = code
        self.expiresAt = expiresAt
        self.discard = discard
    }

    /// Deletes whatever was sent to the throwaway address. The approver's answer holds the
    /// account's keys, sealed to a key this device is about to drop, and has no reason to stay
    /// on a server. Call it once this device has been let on. A failure is left alone: the
    /// answer can't be opened by anyone else.
    public func discardAnswer() async { await discard() }
}

public enum Pairing {
    static let domain = "pairing.local"
    /// How long a throwaway identity lives. A server refuses one that claims more than twice this.
    public static let lifetime: TimeInterval = 15 * 60
    public static let requestSubject = "[DMCN] Device pairing request"
    static let approvalSubject = "[DMCN] Device pairing approval"
    /// The two pairing messages. They travel as mail and are kept out of every mail folder.
    public static let controlSubjects: Set<String> = [requestSubject, approvalSubject]
    static let requestContentType = "application/x-dmcn-clone-request"
    static let answerContentType = "application/x-dmcn-clone-response"

    /// The code both devices can work out, binding the account to the exact keys the request
    /// came from: SHA-256 over the tag, the address as entered and both throwaway public keys,
    /// its first six bytes as a number modulo 10^12.
    public static func confirmationCode(account: String, ed25519Public: Data, x25519Public: Data) -> String {
        var hashed = SHA256()
        hashed.update(data: Data("dmcn-pair-sas-v1".utf8) + [0])
        hashed.update(data: Data(account.utf8))
        hashed.update(data: ed25519Public)
        hashed.update(data: x25519Public)
        let number = hashed.finalize().prefix(6).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 1_000_000_000_000
        let digits = String(number)
        let padded = String(repeating: "0", count: 12 - digits.count) + digits
        return stride(from: 0, to: 12, by: 4).map { start in
            String(padded.dropFirst(start).prefix(4))
        }.joined(separator: "-")
    }

    static func throwawayAddress() -> String {
        "pair-\(randomBytes(8).hex)@\(domain)"
    }
}

extension Wire {
    struct PairSession: Decodable { let session_token: String }
}

extension WebHostClient {
    /// Sends a pairing request for `device` into `account`'s mailbox and returns the code to show.
    ///
    /// It runs on a client of its own. The throwaway identity gets a short session from the host,
    /// and that session must not replace the one the account is signed in with. Nothing here
    /// needs the account's keys: anyone can send a request, and the code is what ties an approval
    /// to the device in the person's hand.
    public static func askToPair(
        baseURL: URL, transport: any HTTPTransport = URLSessionTransport(), account: String, device: Data,
        name: String, now: Date = Date()
    ) async throws -> PairingRequest {
        let client = WebHostClient(baseURL: baseURL, transport: transport)
        return try await client.askToPair(account: account, device: device, name: name, now: now)
    }

    private func askToPair(account: String, device: Data, name: String, now: Date) async throws -> PairingRequest {
        let throwaway = KeyPayload.generate()
        let address = Pairing.throwawayAddress()
        let keys = throwaway.accountKeys(address: address)

        let session: Wire.PairSession = try await call(
            "POST", "/api/v1/pair/session", ["ephemeral_address": address], authenticated: false)
        sessionToken = session.session_token

        // The record names one relay of the account's own, which is where the approver will
        // look for the throwaway address.
        guard let hint = try await relayHints(for: account).first else {
            throw APIError(status: 0, message: "No mail server could be found for \(account).")
        }
        let expiresAt = now.addingTimeInterval(Pairing.lifetime)
        let record = try throwaway.selfSignedRecord(
            address: address, relayHints: [hint], expiresAt: Int64(expiresAt.timeIntervalSince1970))
        _ = try await callRaw(
            "POST", "/api/v1/pair/register",
            body: try JSONEncoder().encode(["identity_record": try record.serializedData().base64EncodedString()]),
            bearer: sessionToken)
        // Opening the mailbox once is what makes it exist: a relay may refuse mail for a
        // mailbox nobody has ever proved they own, and the approver's answer is sent here.
        _ = try await list(keys, limit: 1)

        let found = try await lookupRecipient(account, keys: keys)
        guard let sealTo = found.sealingKey else {
            throw APIError(status: 0, message: "\(account) has no key to send a request to.")
        }

        var asking = Dmcn_Pairing_CloneRequest()
        asking.ephemeralEd25519Pub = throwaway.ed25519Public
        asking.ephemeralX25519Pub = throwaway.x25519Public
        asking.deviceID = throwaway.deviceId
        asking.label = DeviceRecord.clipped(name)
        asking.requestedAt = Int64(now.timeIntervalSince1970)
        asking.deviceEd25519Pub = device
        let content = try asking.serializedData()

        let messageID = randomBytes(16)
        let draft = SplitMessage.Draft(
            messageID: messageID, threadID: randomBytes(16), recipientAddress: account, to: [account],
            subject: Pairing.requestSubject, bodyText: "A new device is requesting access to this identity.",
            attachments: [
                DraftAttachment(
                    attachmentID: randomBytes(16), filename: "clone-request.bin",
                    contentType: Pairing.requestContentType, sizeBytes: content.count,
                    contentHash: Data(SHA256.hash(data: content)), content: content)
            ],
            sentAt: Int64(now.timeIntervalSince1970))
        let envelope = try SplitMessage.seal(
            draft, from: keys, to: [SplitMessage.Recipient(x25519Public: sealTo, deviceID: throwaway.deviceId)])
        try await send(
            envelope, as: keys, senderAddress: address, to: account, onion: false, messageID: messageID, account: keys)

        return PairingRequest(
            code: Pairing.confirmationCode(
                account: account, ed25519Public: throwaway.ed25519Public, x25519Public: throwaway.x25519Public),
            expiresAt: expiresAt,
            discard: { [self] in
                guard let answers = try? await list(keys) else { return }
                for answer in answers.items { try? await delete(hash: answer.hash, keys: keys) }
            })
    }
}

// The other half: a device already on the mailbox reading a request and letting the newcomer on.
// The web's is cmd/dmcnd/web/src/components/DeviceRequests.tsx.

/// A request to be let onto the mailbox, as a device already on it reads it.
public struct IncomingPairingRequest: Identifiable, Sendable, Equatable {
    /// The hash of the message that carried it.
    public let id: String
    /// The throwaway address it came from, and where the answer goes.
    public let from: String
    /// What the asking device calls itself. Its own claim, and shown as one.
    public let name: String
    /// The whole code. Only `shownCode` is ever put on this device's screen.
    let code: String
    /// The asking device's own signing key, to enrol. Empty from a client older than the registry.
    public let device: Data
    let sealTo: Data

    /// The first two groups. The last is never shown here: typing it in is the proof that the
    /// person read it off the new device and didn't wave the request through.
    public var shownCode: String { String(code.prefix(9)) }

    public func isConfirmed(by typed: String) -> Bool { typed.count == 4 && typed == code.suffix(4) }
}

extension Inbox {
    /// The pairing requests among `previews`, each opened and decoded. One that won't open is
    /// left out and tried again on the next call.
    public func pairingRequests(among previews: [MailPreview]) async -> [IncomingPairingRequest] {
        var found: [IncomingPairingRequest] = []
        for preview in previews where preview.subject == Pairing.requestSubject {
            guard let summary = preview.summary, let content = try? await openContent(summary),
                let attachment = content.attachments.first(where: { $0.contentType == Pairing.requestContentType }),
                let asking = try? Dmcn_Pairing_CloneRequest(serializedBytes: attachment.content),
                asking.ephemeralEd25519Pub.count == 32, asking.ephemeralX25519Pub.count == 32,
                asking.deviceEd25519Pub.isEmpty || asking.deviceEd25519Pub.count == 32
            else { continue }
            found.append(
                IncomingPairingRequest(
                    id: preview.hash, from: preview.senderAddress, name: DeviceRecord.clipped(asking.label),
                    code: Pairing.confirmationCode(
                        account: keys.address, ed25519Public: asking.ephemeralEd25519Pub,
                        x25519Public: asking.ephemeralX25519Pub),
                    device: asking.deviceEd25519Pub, sealTo: asking.ephemeralX25519Pub))
        }
        return found
    }
}

extension WebHostClient {
    /// Lets the device behind `request` onto the mailbox and sends it the account's keys, sealed
    /// to its throwaway key. The caller has checked the code the person typed.
    ///
    /// Enrolment comes first, so the newcomer can open the mailbox the moment it has the keys,
    /// and so a device the relay won't admit is never sent them. A device that is already on
    /// the mailbox means an earlier try got that far and failed at the send, so this carries on.
    /// The request is deleted only once the answer has gone.
    public func approvePairing(
        _ request: IncomingPairingRequest, payload: KeyPayload, address: String, now: Date = Date()
    ) async throws {
        let keys = payload.accountKeys(address: address)
        if !request.device.isEmpty {
            do {
                try await approve(device: request.device, name: request.name, keys: keys)
            } catch let error as APIError where error.code == "device_already_enrolled" {
            }
        }
        let content = try payload.pairingAnswer(address: address)
        let messageID = randomBytes(16)
        let draft = SplitMessage.Draft(
            messageID: messageID, threadID: randomBytes(16), recipientAddress: request.from, to: [request.from],
            subject: Pairing.approvalSubject, bodyText: "Device pairing approved.",
            attachments: [
                DraftAttachment(
                    attachmentID: randomBytes(16), filename: "clone-response.bin",
                    contentType: Pairing.answerContentType, sizeBytes: content.count,
                    contentHash: Data(SHA256.hash(data: content)), content: content)
            ],
            sentAt: Int64(now.timeIntervalSince1970))
        let envelope = try SplitMessage.seal(
            draft, from: keys, to: [SplitMessage.Recipient(x25519Public: request.sealTo)])
        try await send(
            envelope, as: keys, senderAddress: address, to: request.from, onion: false, messageID: messageID,
            account: keys)
        try? await delete(hash: request.id, keys: keys)
    }
}
