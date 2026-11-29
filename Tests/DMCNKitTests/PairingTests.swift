import Crypto
import Foundation
import Testing

@testable import DMCNKit

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// Asking to be let onto a mailbox (SPEC_EXT_DEVICES §8). Other halves: open-dmcn
// cmd/dmcnd/web/src/lib/crypto/pairing.test.ts (`VEC.sas`, `VEC.cloneReq`) and Go's
// internal/core/pairing tests, with the same constants.

/// A host as a newcomer meets it: the two pairing endpoints, and the send it makes through them.
private actor PairingHost: HTTPTransport {
    let accountX25519: Data
    private(set) var paths: [String] = []
    private(set) var record: Dmcn_Identity_IdentityRecord?
    private(set) var sessionAddress = ""
    private(set) var sent: [String: String] = [:]
    private(set) var bearers: Set<String> = []
    private var asked: [String: [String: Any]] = [:]
    private(set) var deleted: [String] = []
    private var hints = ["/dns4/relay.parity.example/tcp/7400/p2p/x"]

    init(accountX25519: Data) { self.accountX25519 = accountX25519 }

    func dropRelays() { hints = [] }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let path = request.url!.path
        paths.append(path)
        if let bearer = request.value(forHTTPHeaderField: "Authorization") { bearers.insert(bearer) }
        switch path {
        case "/api/v1/pair/session":
            sessionAddress = body["ephemeral_address"] as? String ?? ""
            return reply(200, ["session_token": "pairing-token"])
        case "/api/v1/relay-hints":
            return reply(200, ["relay_hints": hints])
        case "/api/v1/pair/register":
            let bytes = Data(base64Encoded: body["identity_record"] as? String ?? "") ?? Data()
            record = try Dmcn_Identity_IdentityRecord(serializedBytes: bytes)
            return reply(204, [:])
        case "/api/v1/identity/lookup":
            return reply(200, ["address": "bob@parity.example", "x25519_pub": accountX25519.base64EncodedString()])
        case "/api/v1/mailbox/challenge":
            let id = "c\(asked.count)"
            asked[id] = body
            return reply(200, ["correlation_id": id, "nonce": Data(repeating: 7, count: 32).base64EncodedString()])
        case "/api/v1/mailbox/complete":
            let op = asked[body["correlation_id"] as? String ?? ""] ?? [:]
            if op["op"] as? String == "delete" {
                deleted.append(op["hash"] as? String ?? "")
                return reply(200, ["hash": op["hash"] as? String ?? ""])
            }
            return reply(200, ["entries": [["hash": "ab", "entry": ""]], "next_cursor": ""])
        case "/api/v1/messages/send":
            sent = body.compactMapValues { $0 as? String }
            return reply(200, ["envelope_hash": "00"])
        default:
            return reply(404, ["error": "no route"])
        }
    }

    private func reply(_ status: Int, _ json: [String: Any]) -> (Data, HTTPURLResponse) {
        (
            try! JSONSerialization.data(withJSONObject: json),
            HTTPURLResponse(
                url: URL(string: "https://host.example")!, statusCode: status, httpVersion: nil, headerFields: nil)!
        )
    }
}

@Suite struct AskingToBeLetOn {
    let bob = SoftwareAccountKeys(address: "bob@parity.example")
    let url = URL(string: "https://host.example")!
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func theCodeIsTheOneTheOtherClientsWorkOut() {
        #expect(
            Pairing.confirmationCode(
                account: "vector@parity.example", ed25519Public: Data(repeating: 1, count: 32),
                x25519Public: Data(repeating: 2, count: 32)) == "2309-4949-8238")
    }

    @Test func theRequestEncodesToThePinnedBytes() throws {
        var asking = Dmcn_Pairing_CloneRequest()
        asking.ephemeralEd25519Pub = Data(repeating: 1, count: 32)
        asking.ephemeralX25519Pub = Data(repeating: 2, count: 32)
        asking.deviceID = Data(repeating: 3, count: 16)
        asking.label = "vector device"
        asking.requestedAt = 1_700_000_000
        #expect(
            try asking.serializedData().hex
                == "0a200101010101010101010101010101010101010101010101010101010101010101"
                + "12200202020202020202020202020202020202020202020202020202020202020202"
                + "1a1003030303030303030303030303030303220d766563746f72206465766963652880e2cfaa06")
    }

    @Test func aRequestReachesTheAccountFromAThrowawayIdentity() async throws {
        let host = PairingHost(accountX25519: bob.x25519Public)
        let device = SoftwareDeviceKey().publicKey
        let request = try await WebHostClient.askToPair(
            baseURL: url, transport: host, account: bob.address, device: device, name: "Bob's phone", now: now)

        // The throwaway record: a pairing address, signed by its own key, gone in fifteen minutes.
        let record = try #require(await host.record)
        #expect(record.address.hasPrefix("pair-") && record.address.hasSuffix("@pairing.local"))
        #expect(record.address == (await host.sessionAddress))
        #expect(record.ownerSignatureIsValid())
        #expect(record.expiresAt == 1_700_000_000 + 900)
        #expect(record.relayHints == ["/dns4/relay.parity.example/tcp/7400/p2p/x"])
        #expect(request.expiresAt == now.addingTimeInterval(900))
        // Everything after the session runs under it, and never under an account's.
        #expect(await host.bearers == ["Bearer pairing-token"])

        // The throwaway mailbox is opened before the request goes out. A relay may refuse mail for
        // a mailbox nobody has proved they own, and the approver's answer is sent to this one.
        let paths = await host.paths
        let opened = try #require(paths.firstIndex(of: "/api/v1/mailbox/complete"))
        #expect(opened < (try #require(paths.firstIndex(of: "/api/v1/messages/send"))))
        // The answer is left unread, and deleted when asked.
        #expect(await host.deleted.isEmpty)
        await request.discardAnswer()
        #expect(await host.deleted == ["ab"])

        // The request itself: from the throwaway address, sealed to the account, carrying this
        // device's key and the keys the code is worked out from.
        let sent = await host.sent
        #expect(sent["sender_address"] == record.address)
        #expect(sent["recipient_address"] == bob.address)
        #expect(sent["device_public"] == nil)
        let bytes = try #require(Data(base64Encoded: sent["envelope"] ?? ""))
        let signature = try #require(Data(base64Encoded: sent["sender_signature"] ?? ""))
        #expect(
            verifyEd25519(
                publicKey: record.ed25519PublicKey, message: Data(SHA256.hash(data: bytes)), signature: signature))
        let envelope = try Dmcn_Message_EncryptedEnvelope(serializedBytes: bytes)
        let header = try SplitMessage.openHeader(Dmcn_Relay_MailboxEntry(filing: envelope), keys: bob)
        let content = try SplitMessage.openBody(Dmcn_Relay_MailboxBody(filing: envelope), of: header)
        let attachment = try #require(content.attachments.first)
        #expect(attachment.contentType == "application/x-dmcn-clone-request")
        let asking = try Dmcn_Pairing_CloneRequest(serializedBytes: attachment.content)
        #expect(asking.deviceEd25519Pub == device)
        #expect(asking.label == "Bob's phone")
        #expect(asking.ephemeralEd25519Pub == record.ed25519PublicKey)
        #expect(asking.ephemeralX25519Pub == record.x25519PublicKey)
        #expect(
            request.code
                == Pairing.confirmationCode(
                    account: bob.address, ed25519Public: asking.ephemeralEd25519Pub,
                    x25519Public: asking.ephemeralX25519Pub))
    }

    @Test func nothingIsSentWhenTheAccountHasNoRelay() async throws {
        let host = PairingHost(accountX25519: bob.x25519Public)
        await host.dropRelays()
        await #expect(throws: APIError.self) {
            _ = try await WebHostClient.askToPair(
                baseURL: url, transport: host, account: bob.address, device: Data(count: 32), name: "")
        }
        #expect(await !host.paths.contains("/api/v1/messages/send"))
        #expect(await host.record == nil)
    }
}
