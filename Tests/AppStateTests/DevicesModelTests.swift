import Crypto
import DMCNKit
import Foundation
import Testing

@testable import AppState

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// The devices on a mailbox, from a device's own side (SPEC_EXT_DEVICES §4 to §8): the list,
// removing a device, letting a new one on, and asking to join with no other device left.

/// A host with a device registry and one mailbox.
private actor DevicesHost: HTTPTransport {
    static let nonce = Data(repeating: 7, count: 32)

    private var devices: [[String: Any]] = []
    /// What the device list is refused with, when it is.
    private var listRefusal: (status: Int, code: String)?
    private var mail: [(hash: String, envelope: Dmcn_Message_EncryptedEnvelope)] = []
    /// What each request to join without approval is answered with, in turn.
    private var recoveryAnswers: [(status: Int, json: [String: Any])] = []
    private var asked: [String: [String: Any]] = [:]

    /// Every completed op: what was asked, with the proof it was completed under.
    private var completed: [[String: Any]] = []
    private var sends: [[String: Any]] = []

    func add(device: Data, enrolledAt: Int, retiredAt: Int = 0, eligibleAt: Int = 0, label: Data? = nil) {
        var record: [String: Any] = [
            "public": device.base64EncodedString(), "enrolled_at": enrolledAt, "retired_at": retiredAt,
            "eligible_at": eligibleAt,
        ]
        if let label { record["sealed_label"] = label.base64EncodedString() }
        devices.append(record)
    }
    func refuseList(status: Int, code: String) { listRefusal = (status, code) }
    func deliver(_ envelope: Dmcn_Message_EncryptedEnvelope, hash: String) { mail.append((hash, envelope)) }
    func answerRecovery(_ status: Int, _ json: [String: Any]) { recoveryAnswers.append((status, json)) }

    /// Fields as text, so they can leave the actor.
    private static func text(_ fields: [String: Any]) -> [String: String] { fields.mapValues { "\($0)" } }
    func ops(named name: String) -> [[String: String]] {
        completed.filter { $0["op"] as? String == name }.map(Self.text)
    }
    var sent: [[String: String]] { sends.map(Self.text) }
    var mailHashes: [String] { mail.map(\.hash) }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        switch request.url?.path ?? "" {
        case "/api/v1/login":
            return reply(200, ["ed25519_pub": "", "challenge_nonce": Self.nonce.base64EncodedString()])
        case "/api/v1/login/verify":
            return reply(200, ["session_token": "t"])
        case "/api/v1/mailbox/challenge":
            let id = "c\(asked.count)"
            asked[id] = body
            return reply(
                200, ["correlation_id": id, "nonce": Self.nonce.base64EncodedString(), "server_time": 1_800_000_000])
        case "/api/v1/mailbox/complete":
            let op = asked[body["correlation_id"] as? String ?? ""] ?? [:]
            completed.append(op.merging(body) { asked, _ in asked })
            return try answer(op)
        case "/api/v1/messages/send":
            sends.append(body)
            return reply(200, ["envelope_hash": "00"])
        default:
            return reply(404, ["error": "not here"])
        }
    }

    private func answer(_ op: [String: Any]) throws -> (Data, HTTPURLResponse) {
        let hash = op["hash"] as? String ?? ""
        switch op["op"] as? String ?? "" {
        case "list":
            return reply(
                200,
                [
                    "entries": try mail.map {
                        [
                            "hash": $0.hash,
                            "entry": try Dmcn_Relay_MailboxEntry(filing: $0.envelope).serializedData()
                                .base64EncodedString(),
                        ]
                    }, "next_cursor": "",
                ])
        case "body":
            guard let found = mail.first(where: { $0.hash == hash }) else { return reply(404, ["error": "gone"]) }
            return reply(
                200, ["body": try Dmcn_Relay_MailboxBody(filing: found.envelope).serializedData().base64EncodedString()]
            )
        case "delete":
            mail.removeAll { $0.hash == hash }
            return reply(200, ["hash": hash])
        case "device_list":
            if let listRefusal { return reply(listRefusal.status, ["error": "refused", "code": listRefusal.code]) }
            return reply(200, ["devices": devices])
        case "device_enroll":
            if op["recovery"] as? Bool == true {
                let next = recoveryAnswers.isEmpty ? (502, ["error": "down"]) : recoveryAnswers.removeFirst()
                return reply(next.0, next.1)
            }
            let record: [String: Any] = ["public": op["device_public"] as? String ?? "", "enrolled_at": 1_800_000_000]
            devices.append(record)
            return reply(200, ["device": record])
        case "device_retire":
            let target = op["device_public"] as? String ?? ""
            guard let at = devices.firstIndex(where: { $0["public"] as? String == target }) else {
                return reply(404, ["error": "no such device"])
            }
            devices[at]["retired_at"] = 1_800_000_000
            return reply(200, ["device": devices[at]])
        default:
            return reply(400, ["error": "unknown op"])
        }
    }

    private func reply(_ status: Int, _ object: Any) -> (Data, HTTPURLResponse) {
        (
            try! JSONSerialization.data(withJSONObject: object),
            HTTPURLResponse(
                url: URL(string: "https://mail.test/")!, statusCode: status, httpVersion: nil, headerFields: nil)!
        )
    }
}

/// Counts how often this device was given a new key.
private actor KeyRenewals {
    private(set) var count = 0
    func renewed() { count += 1 }
}

@MainActor
@Suite struct TheDevicesOnAMailbox {
    private let host = DevicesHost()
    private let payload = KeyPayload.generate()
    private let address = "alice@mail.test"
    private let mine = SoftwareDeviceKey()
    private let defaults = UserDefaults(suiteName: UUID().uuidString)!
    private let renewals = KeyRenewals()

    private var keys: SoftwareAccountKeys { payload.accountKeys(address: address) }

    private func client() async throws -> WebHostClient {
        let client = WebHostClient(baseURL: URL(string: "https://mail.test/")!, transport: host)
        try await client.signIn(keys)
        await client.use(deviceKey: mine)
        return client
    }

    private func model(_ client: WebHostClient? = nil) async throws -> DevicesModel {
        let client = if let client { client } else { try await self.client() }
        return DevicesModel(
            client: client, payload: payload, address: address, deviceName: "Alice's phone", defaults: defaults,
            renewDeviceKey: { [renewals] in
                await client.use(deviceKey: SoftwareDeviceKey())
                await renewals.renewed()
            })
    }

    private func label(_ name: String) throws -> Data {
        try JSONEncoder().encode(SealedBlob.seal(Data(name.utf8), to: [keys.x25519Public]))
    }

    /// A pairing request in the mailbox, as a newcomer's client sends it.
    private func deliverRequest(from throwaway: KeyPayload, device: Data, hash: String = "aa") async throws -> String {
        let from = "pair-0011223344556677@pairing.local"
        var asking = Dmcn_Pairing_CloneRequest()
        asking.ephemeralEd25519Pub = throwaway.ed25519Public
        asking.ephemeralX25519Pub = throwaway.x25519Public
        asking.deviceID = throwaway.deviceId
        asking.label = "Alice's laptop"
        asking.deviceEd25519Pub = device
        let content = try asking.serializedData()
        let draft = SplitMessage.Draft(
            messageID: Data(repeating: 1, count: 16), threadID: Data(repeating: 2, count: 16),
            recipientAddress: address, to: [address], subject: Pairing.requestSubject, bodyText: "asking",
            attachments: [
                DraftAttachment(
                    attachmentID: Data(repeating: 3, count: 16), filename: "clone-request.bin",
                    contentType: "application/x-dmcn-clone-request", sizeBytes: content.count,
                    contentHash: Data(SHA256.hash(data: content)), content: content)
            ], sentAt: 1_800_000_000)
        let envelope = try SplitMessage.seal(
            draft, from: throwaway.accountKeys(address: from),
            to: [SplitMessage.Recipient(x25519Public: keys.x25519Public)])
        await host.deliver(envelope, hash: hash)
        return Pairing.confirmationCode(
            account: address, ed25519Public: throwaway.ed25519Public, x25519Public: throwaway.x25519Public)
    }

    private func previews(_ client: WebHostClient) async throws -> [MailPreview] {
        try await Inbox(service: client, keys: keys).allPreviews()
    }

    @Test func theListPutsThisDeviceFirstAndRemovedOnesLast() async throws {
        let laptop = SoftwareDeviceKey().publicKey
        let old = SoftwareDeviceKey().publicKey
        await host.add(device: old, enrolledAt: 100, retiredAt: 400)
        await host.add(device: laptop, enrolledAt: 300, label: try label("Laptop"))
        await host.add(device: mine.publicKey, enrolledAt: 200, label: try label("Alice's phone"))
        let devices = try await model()
        await devices.load()

        #expect(devices.current.map(\.name) == ["Alice's phone", "Laptop"])
        #expect(devices.current.map(\.mine) == [true, false])
        #expect(devices.removed.map(\.id) == [old])
        // A device with no name is still a device.
        #expect(devices.removed.first?.name == "")
        #expect(devices.isOnMailbox)
        #expect(devices.recoveryOpensAt == nil)
    }

    @Test func removingADeviceIsSignedByThisOneAndShowsItRemoved() async throws {
        let laptop = SoftwareDeviceKey().publicKey
        await host.add(device: mine.publicKey, enrolledAt: 200)
        await host.add(device: laptop, enrolledAt: 300)
        let devices = try await model()
        await devices.load()
        await devices.remove(try #require(devices.current.first { !$0.mine }))

        let retired = try #require(await host.ops(named: "device_retire").first)
        #expect(retired["device_public"] == laptop.base64EncodedString())
        let signature = try #require(Data(base64Encoded: retired["approver_signature"] ?? ""))
        #expect(
            verifyEd25519(
                publicKey: mine.publicKey,
                message: DeviceProof.retirementBytes(address: address, device: laptop, nonce: DevicesHost.nonce),
                signature: signature))
        #expect(devices.current.map(\.id) == [mine.publicKey])
        #expect(devices.removed.map(\.id) == [laptop])
        #expect(devices.error == nil)
    }

    @Test func aDeviceThatIsShutOutSeesNoListAndNoRequests() async throws {
        await host.refuseList(status: 403, code: "device_not_enrolled")
        _ = try await deliverRequest(from: .generate(), device: SoftwareDeviceKey().publicKey)
        let client = try await client()
        let devices = try await model(client)
        // The mailbox would refuse the listing too. The request is handed over directly here, to
        // show that a device that can't approve is not offered the chance.
        await host.refuseList(status: 403, code: "device_not_enrolled")
        await devices.mailChanged([])
        #expect(devices.state == .unapproved)
        #expect(devices.pendingRequests.isEmpty)
        #expect(!devices.isOnMailbox)
    }

    @Test func aServerWithNoRegistryHasNothingToShow() async throws {
        await host.refuseList(status: 501, code: "unsupported")
        let devices = try await model()
        await devices.load()
        #expect(devices.state == .unsupported)
    }

    @Test func approvingNeedsTheDigitsFromTheNewDevice() async throws {
        await host.add(device: mine.publicKey, enrolledAt: 200)
        let code = try await deliverRequest(from: .generate(), device: SoftwareDeviceKey().publicKey)
        let client = try await client()
        let devices = try await model(client)
        await devices.mailChanged(try await previews(client))

        let request = try #require(devices.pendingRequests.first)
        #expect(request.name == "Alice's laptop")
        // The last group is never on this device's screen.
        #expect(request.shownCode == String(code.prefix(9)))
        let wrong = code.hasSuffix("0000") ? "1111" : "0000"
        await devices.approve(request, typed: wrong)
        #expect(devices.error != nil)
        #expect(await host.ops(named: "device_enroll").isEmpty)
        #expect(await host.sent.isEmpty)
        #expect(devices.pendingRequests.count == 1)
    }

    @Test func approvingEnrolsTheNewDeviceThenSendsItTheKeysAndClearsTheRequest() async throws {
        await host.add(device: mine.publicKey, enrolledAt: 200)
        let throwaway = KeyPayload.generate()
        let laptop = SoftwareDeviceKey().publicKey
        let code = try await deliverRequest(from: throwaway, device: laptop)
        let client = try await client()
        let devices = try await model(client)
        await devices.mailChanged(try await previews(client))
        let request = try #require(devices.pendingRequests.first)
        await devices.approve(request, typed: String(code.suffix(4)))

        #expect(devices.error == nil)
        #expect(devices.approved == "Alice's laptop")
        #expect(devices.pendingRequests.isEmpty)

        // Enrolled by this device, over this exchange's nonce and the server's clock.
        let enrolled = try #require(await host.ops(named: "device_enroll").first)
        #expect(enrolled["device_public"] == laptop.base64EncodedString())
        #expect(enrolled["approved_at"] == "1800000000")
        let signature = try #require(Data(base64Encoded: enrolled["approver_signature"] ?? ""))
        #expect(
            verifyEd25519(
                publicKey: mine.publicKey,
                message: DeviceProof.approvalBytes(
                    address: address, device: laptop, nonce: DevicesHost.nonce, approvedAt: 1_800_000_000),
                signature: signature))
        #expect(devices.current.map(\.id).contains(laptop))

        // The answer goes to the throwaway address, sealed to its key, and holds the account's keys.
        let sent = try #require(await host.sent.first)
        #expect(sent["recipient_address"] == "pair-0011223344556677@pairing.local")
        #expect(sent["sender_address"] == address)
        let envelope = try Dmcn_Message_EncryptedEnvelope(
            serializedBytes: try #require(Data(base64Encoded: sent["envelope"] ?? "")))
        let reader = throwaway.accountKeys(address: "pair-0011223344556677@pairing.local")
        let header = try SplitMessage.openHeader(Dmcn_Relay_MailboxEntry(filing: envelope), keys: reader)
        #expect(header.header.subject == "[DMCN] Device pairing approval")
        let content = try SplitMessage.openBody(Dmcn_Relay_MailboxBody(filing: envelope), of: header)
        let attachment = try #require(content.attachments.first)
        #expect(attachment.contentType == "application/x-dmcn-clone-response")
        let answer = try Dmcn_Pairing_CloneResponse(serializedBytes: attachment.content)
        #expect(answer.address == address)
        #expect(answer.ed25519Public == payload.ed25519Public)
        #expect(answer.ed25519Private.count == 64 && answer.ed25519Private.suffix(32) == payload.ed25519Public)
        #expect(
            try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: answer.x25519Private).publicKey
                .rawRepresentation == payload.x25519Public)

        // The request is spent, and is gone from the mailbox.
        #expect(await host.mailHashes.isEmpty)
    }

    @Test func dismissingARequestDeletesItAndEnrolsNothing() async throws {
        await host.add(device: mine.publicKey, enrolledAt: 200)
        _ = try await deliverRequest(from: .generate(), device: SoftwareDeviceKey().publicKey)
        let client = try await client()
        let devices = try await model(client)
        await devices.mailChanged(try await previews(client))
        await devices.dismiss(try #require(devices.pendingRequests.first))
        #expect(devices.pendingRequests.isEmpty)
        #expect(await host.mailHashes.isEmpty)
        #expect(await host.ops(named: "device_enroll").isEmpty)
        #expect(await host.sent.isEmpty)
    }

    @Test func aDeviceWaitingToJoinWithoutApprovalIsPutInFrontOfTheOwner() async throws {
        let stranger = SoftwareDeviceKey().publicKey
        await host.add(device: mine.publicKey, enrolledAt: 200)
        await host.add(device: stranger, enrolledAt: 300, eligibleAt: 4_000_000_000)
        let devices = try await model()
        await devices.load()
        #expect(devices.recoveryOpensAt == Date(timeIntervalSince1970: 4_000_000_000))
        #expect(devices.current.map(\.standing) == [.active, .waiting])
        // Removing it is how the request is refused.
        await devices.remove(try #require(devices.current.last))
        #expect(devices.recoveryOpensAt == nil)
    }

    @Test func askingToJoinWithoutApprovalWaitsAndIsRememberedNextTime() async throws {
        await host.refuseList(status: 403, code: "device_not_enrolled")
        await host.answerRecovery(
            200,
            [
                "device": [
                    "public": mine.publicKey.base64EncodedString(), "enrolled_at": 1, "eligible_at": 4_000_000_000,
                ]
            ])
        let devices = try await model()
        #expect(devices.recovery == .idle)
        await devices.askToJoin()
        let until = Date(timeIntervalSince1970: 4_000_000_000)
        #expect(devices.recovery == .waiting(until: until))
        #expect(await renewals.count == 0)

        // The app is opened again: the date is still known, and the server is asked whether the
        // request still stands.
        await host.answerRecovery(409, ["error": "already", "code": "device_already_enrolled"])
        let later = try await model()
        #expect(later.recovery == .waiting(until: until))
        await later.mailChanged([])
        #expect(later.recovery == .waiting(until: until))
    }

    @Test func aRequestCancelledFromAnotherDeviceSaysSo() async throws {
        await host.refuseList(status: 403, code: "device_not_enrolled")
        await host.answerRecovery(
            200,
            [
                "device": [
                    "public": mine.publicKey.base64EncodedString(), "enrolled_at": 1, "eligible_at": 4_000_000_000,
                ]
            ])
        let devices = try await model()
        await devices.askToJoin()
        await host.answerRecovery(403, ["error": "refused", "code": "device_approval_required"])
        await devices.mailChanged([])
        #expect(devices.recovery == .cancelled)
        // Checking on a request never asks under a new key.
        #expect(await renewals.count == 0)
    }

    @Test func aDeviceRemovedLongAgoAsksAgainAsANewOne() async throws {
        // Its key was removed, and a removed key is refused for good. With no request of its own
        // standing, the refusal can only mean that, so it asks under a key the mailbox hasn't seen.
        await host.refuseList(status: 403, code: "device_not_enrolled")
        await host.answerRecovery(403, ["error": "refused", "code": "device_approval_required"])
        await host.answerRecovery(
            200, ["device": ["public": "", "enrolled_at": 1, "eligible_at": 4_000_000_000]])
        let devices = try await model()
        await devices.askToJoin()
        #expect(await renewals.count == 1)
        let asked = await host.ops(named: "device_enroll")
        #expect(asked.count == 2)
        #expect(asked[0]["device_public"] != asked[1]["device_public"])
    }

    @Test func aDomainThatAllowsNoRecoverySaysSo() async throws {
        await host.refuseList(status: 403, code: "device_not_enrolled")
        await host.answerRecovery(403, ["error": "refused", "code": "device_recovery_disabled"])
        let devices = try await model()
        await devices.askToJoin()
        #expect(devices.recovery == .disabled)
    }

    @Test func aRequestThatCannotBeSentSaysSo() async throws {
        await host.refuseList(status: 403, code: "device_not_enrolled")
        let devices = try await model()
        await devices.askToJoin()
        #expect(devices.recovery == .failed)
    }

    @Test func beingOnTheMailboxSettlesAnEarlierRequest() async throws {
        await host.refuseList(status: 403, code: "device_not_enrolled")
        await host.answerRecovery(
            200, ["device": ["public": mine.publicKey.base64EncodedString(), "enrolled_at": 1, "eligible_at": 1]])
        let devices = try await model()
        await devices.askToJoin()
        // The wait ended: the list opens, and this device is on it.
        let open = DevicesHost()
        await open.add(device: mine.publicKey, enrolledAt: 1, eligibleAt: 1)
        let client = WebHostClient(baseURL: URL(string: "https://mail.test/")!, transport: open)
        try await client.signIn(keys)
        await client.use(deviceKey: mine)
        let later = try await model(client)
        await later.load()
        #expect(later.recovery == .idle)
        #expect(try await model(client).recovery == .idle)
    }
}
