import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Testing
@testable import DMCNKit

/// A web host in miniature, holding one mailbox. It checks what open-dmcn's internal/web/api
/// checks: the login signature against the directory key, and each mailbox op's signature over
/// the nonce it issued for that op.
actor FakeHost: HTTPTransport {
    var directoryKey: Data
    var mailbox: [(hash: String, entry: Dmcn_Relay_MailboxEntry, body: Dmcn_Relay_MailboxBody)] = []
    var loginNonce: Data?
    var sessions: Set<String> = []
    var pending: [String: (op: [String: Any], nonce: Data)] = [:]
    /// What a hostile host hands out in place of a random nonce.
    var forcedNonce: Data?
    var lookupQueries: [String] = []
    /// The devices on the mailbox. Empty: a mailbox that has never enrolled one, or a host with
    /// no registry, and the account's signature is enough.
    var enrolled: Set<Data> = []
    /// What the last completed mailbox op sent, as the host received it.
    var lastProof: [String: String] = [:]
    /// Devices that were removed. A removed key stays out for good.
    var retired: Set<Data> = []
    /// Devices let on through recovery and still inside their wait: listed, and unable to act.
    var waiting: Set<Data> = []
    /// False: a host whose relay keeps no registry, which answers the device ops `unsupported`.
    var hasRegistry = true
    /// True: a host from before the device ops existed, which doesn't know them at all.
    var predatesDevices = false

    init(directoryKey: Data) {
        self.directoryKey = directoryKey
    }

    func file(_ envelope: Dmcn_Message_EncryptedEnvelope, hash: String) {
        mailbox.insert(
            (hash, Dmcn_Relay_MailboxEntry(filing: envelope), Dmcn_Relay_MailboxBody(filing: envelope)), at: 0)
    }

    func expireSessions() { sessions.removeAll() }
    func rekey(to key: Data) { directoryKey = key }
    func forceNonce(_ nonce: Data) { forcedNonce = nonce }
    func enrol(_ device: Data) { enrolled.insert(device) }
    func admitWaiting(_ device: Data) { waiting.insert(device) }
    func dropRegistry() { hasRegistry = false }
    /// The clock this host sends with each challenge. Nil: a host that sends none.
    var serverTime: Int?
    /// The date on the last approval the host accepted.
    var lastApprovedAt: Int?
    /// Every mailbox challenge the host was asked for, by op.
    var challenged: [String] = []
    func setServerTime(_ at: Int) { serverTime = at }
    func predateDevices() { predatesDevices = true }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url!.path
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let bearer = request.value(forHTTPHeaderField: "Authorization")?.replacingOccurrences(of: "Bearer ", with: "")

        switch path {
        case "/api/v1/login":
            let nonce = forcedNonce ?? Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            loginNonce = nonce
            return reply(
                200,
                ["ed25519_pub": directoryKey.base64EncodedString(), "challenge_nonce": nonce.base64EncodedString()])
        case "/api/v1/login/verify":
            guard let nonce = loginNonce, let sig = Data(base64Encoded: body["challenge_signature"] as? String ?? ""),
                verifyEd25519(publicKey: directoryKey, message: nonce, signature: sig)
            else {
                return reply(401, ["error": "signature verification failed"])
            }
            loginNonce = nil
            let token = UUID().uuidString
            sessions.insert(token)
            return reply(200, ["session_token": token])
        default:
            break
        }

        guard let bearer, sessions.contains(bearer) else { return reply(401, ["error": "not authenticated"]) }
        switch path {
        case "/api/v1/identity/lookup":
            lookupQueries.append(request.url!.query ?? "")
            return reply(404, ["error": "not found"])
        case "/api/v1/mailbox/challenge":
            let nonce = forcedNonce ?? Data((0..<32).map { _ in UInt8.random(in: 0...255) })
            let id = UUID().uuidString
            pending[id] = (body, nonce)
            challenged.append(body["op"] as? String ?? "")
            var challenge: [String: Any] = ["correlation_id": id, "nonce": nonce.base64EncodedString()]
            if let serverTime { challenge["server_time"] = serverTime }
            return reply(200, challenge)
        case "/api/v1/mailbox/complete":
            guard let id = body["correlation_id"] as? String, let p = pending.removeValue(forKey: id),
                let sig = Data(base64Encoded: body["signature"] as? String ?? ""),
                verifyEd25519(publicKey: directoryKey, message: p.nonce, signature: sig)
            else {
                return reply(502, ["error": "mailbox op failed: auth failed"])
            }
            lastProof = body.compactMapValues { $0 as? String }
            let opName = p.op["op"] as? String ?? ""
            if predatesDevices, opName.hasPrefix("device_") {
                return reply(400, ["error": "unknown mailbox op: \(opName)"])
            }
            if opName == "device_enroll" {
                // Exempt from the device rule: the enrolment itself decides (SPEC_EXT_DEVICES §3).
                return enrolDevice(p.op, nonce: p.nonce, completion: body)
            }
            if !enrolled.isEmpty || !retired.isEmpty || !waiting.isEmpty {
                // As a relay with a registry checks it: a device on the mailbox, signing this
                // nonce under the device tag.
                guard let device = Data(base64Encoded: body["device_public"] as? String ?? ""),
                    let deviceSig = Data(base64Encoded: body["device_signature"] as? String ?? ""),
                    enrolled.contains(device),
                    verifyEd25519(
                        publicKey: device, message: DeviceProof.challengeBytes(nonce: p.nonce), signature: deviceSig)
                else {
                    return reply(
                        403,
                        [
                            "error": "this mailbox requires a proof from an enrolled device",
                            "code": "device_not_enrolled",
                        ])
                }
            }
            switch p.op["op"] as? String {
            case "device_list":
                guard hasRegistry else { return reply(501, ["error": "no registry", "code": "unsupported"]) }
                let active = enrolled.map {
                    ["public": $0.base64EncodedString(), "enrolled_at": 1_700_000_000] as [String: Any]
                }
                let gone = retired.map {
                    ["public": $0.base64EncodedString(), "enrolled_at": 1_700_000_000, "retired_at": 1_700_000_500]
                        as [String: Any]
                }
                let held = waiting.map {
                    ["public": $0.base64EncodedString(), "enrolled_at": 1_700_000_000, "eligible_at": 4_000_000_000]
                        as [String: Any]
                }
                return reply(200, ["devices": active + gone + held])
            case "device_retire":
                guard let target = Data(base64Encoded: p.op["device_public"] as? String ?? ""),
                    let signer = Data(base64Encoded: body["device_public"] as? String ?? ""),
                    let sig = Data(base64Encoded: body["approver_signature"] as? String ?? ""),
                    target != signer, enrolled.contains(target),
                    verifyEd25519(
                        publicKey: signer,
                        message: DeviceProof.retirementBytes(
                            address: "bob@parity.example", device: target, nonce: p.nonce),
                        signature: sig)
                else { return reply(400, ["error": "bad retirement", "code": "invalid_request"]) }
                enrolled.remove(target)
                retired.insert(target)
                return reply(
                    200,
                    [
                        "device": [
                            "public": target.base64EncodedString(), "enrolled_at": 1_700_000_000,
                            "retired_at": 1_700_000_500,
                        ]
                    ])
            case "list":
                return reply(
                    200,
                    [
                        "entries": try mailbox.map {
                            ["hash": $0.hash, "entry": try $0.entry.serializedData().base64EncodedString()]
                        },
                        "next_cursor": "",
                    ])
            case "body":
                guard let m = mailbox.first(where: { $0.hash == p.op["hash"] as? String }) else {
                    return reply(404, ["error": "not found"])
                }
                return reply(200, ["hash": m.hash, "body": try m.body.serializedData().base64EncodedString()])
            default:
                return reply(400, ["error": "unknown mailbox op"])
            }
        default:
            return reply(404, ["error": "no route"])
        }
    }

    /// An enrolment as a relay with a registry decides it: the first device at once, a later one
    /// on an approval signed over this nonce by a device already on, anything else refused.
    private func enrolDevice(_ op: [String: Any], nonce: Data, completion: [String: Any]) -> (Data, HTTPURLResponse) {
        guard hasRegistry else { return reply(501, ["error": "no registry", "code": "unsupported"]) }
        guard let device = Data(base64Encoded: op["device_public"] as? String ?? ""), device.count == 32 else {
            return reply(400, ["error": "device key must be 32 bytes", "code": "invalid_request"])
        }
        if enrolled.contains(device) || waiting.contains(device) {
            return reply(409, ["error": "this device is already enrolled", "code": "device_already_enrolled"])
        }
        let record: [String: Any] = [
            "public": device.base64EncodedString(), "enrolled_at": 1_700_000_000,
            "sealed_label": op["device_label"] as? String ?? "",
        ]
        if enrolled.isEmpty, retired.isEmpty, waiting.isEmpty {
            enrolled.insert(device)
            return reply(200, ["device": record, "genesis": true])
        }
        if op["recovery"] as? Bool == true {
            return reply(403, ["error": "no recovery here", "code": "device_recovery_disabled"])
        }
        guard !retired.contains(device),
            let approver = Data(base64Encoded: completion["device_public"] as? String ?? ""),
            enrolled.contains(approver),
            let sig = Data(base64Encoded: completion["approver_signature"] as? String ?? ""),
            let at = completion["approved_at"] as? Int,
            verifyEd25519(
                publicKey: approver,
                message: DeviceProof.approvalBytes(
                    address: "bob@parity.example", device: device, nonce: nonce, approvedAt: Int64(at)),
                signature: sig)
        else {
            return reply(403, ["error": "needs approval from a device", "code": "device_approval_required"])
        }
        enrolled.insert(device)
        lastApprovedAt = at
        return reply(200, ["device": record, "genesis": false])
    }

    private func reply(_ status: Int, _ json: [String: Any]) -> (Data, HTTPURLResponse) {
        let data = try! JSONSerialization.data(withJSONObject: json)
        return (
            data,
            HTTPURLResponse(
                url: URL(string: "https://host.example")!, statusCode: status, httpVersion: nil, headerFields: nil)!
        )
    }
}

@Suite struct WebHostClientAgainstAFakeHost {
    let alice = SoftwareAccountKeys(address: "alice@parity.example")
    let bob = SoftwareAccountKeys(address: "bob@parity.example")

    func host() -> FakeHost { FakeHost(directoryKey: bob.ed25519Public) }

    func letter(_ text: String) throws -> Dmcn_Message_EncryptedEnvelope {
        try SplitMessage.seal(
            .init(
                messageID: pattern(16, from: 1), threadID: pattern(16, from: 17), recipientAddress: bob.address,
                to: [bob.address], subject: "Hi", bodyText: text, sentAt: 1_700_000_000),
            from: alice, to: [.init(x25519Public: bob.x25519Public)])
    }

    @Test func signsInListsAndOpensAMessage() async throws {
        let host = host()
        await host.file(try letter("first"), hash: String(repeating: "a", count: 64))
        await host.file(try letter("second"), hash: String(repeating: "b", count: 64))
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)

        try await client.signIn(bob)
        let inbox = Inbox(service: client, keys: bob)
        let (rows, next) = try await inbox.page()
        #expect(next == nil)
        #expect(rows.map(\.id) == [String(repeating: "b", count: 64), String(repeating: "a", count: 64)])
        #expect(try rows[0].opened.get().header.snippet == "second")

        let content = try await inbox.content(of: rows[1])
        #expect(String(decoding: content.body.content, as: UTF8.self) == "first")
    }

    @Test func aRowThatDoesNotOpenIsKeptWithItsReason() async throws {
        let host = host()
        var broken = try letter("tampered")
        broken.encryptedHeader[broken.encryptedHeader.startIndex] ^= 0xff
        await host.file(broken, hash: String(repeating: "c", count: 64))
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        try await client.signIn(bob)

        let (rows, _) = try await Inbox(service: client, keys: bob).page()
        #expect(rows.count == 1)
        #expect(throws: InboxRowError.self) { try rows[0].opened.get() }
    }

    @Test func aLapsedSessionSignsInAgainOnce() async throws {
        let host = host()
        await host.file(try letter("still here"), hash: String(repeating: "d", count: 64))
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        try await client.signIn(bob)
        await host.expireSessions()

        let page = try await client.list(bob)
        #expect(page.items.count == 1)
    }

    @Test func aRekeyedAccountSaysSoInsteadOfFailingToSignIn() async throws {
        let host = host()
        await host.rekey(to: alice.ed25519Public)
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        await #expect(throws: AccountRekeyedError(address: bob.address)) { try await client.signIn(bob) }
    }

    @Test func callsWithoutASessionAreRefusedLocally() async throws {
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host())
        await #expect(throws: APIError(status: 401, message: "not signed in")) { try await client.list(bob) }
    }

    @Test func aPlusInAnAddressIsNotReadAsASpace() async throws {
        let host = host()
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        try await client.signIn(bob)
        _ = try? await client.lookup("alice+news@parity.example")
        #expect(await host.lookupQueries == ["address=alice%2Bnews@parity.example"])
    }

    // Anything longer than a nonce could be a context-tagged header or record, and a signature
    // over one of those is the account's word on it.
    @Test func aLoginChallengeThatIsNotANonceIsNotSigned() async throws {
        let host = host()
        await host.forceNonce(SignatureContext.messageHeader.signable(fill(64, 0x01)))
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        await #expect(throws: APIError.self) { try await client.signIn(bob) }
        #expect(await !client.isSignedIn)
    }

    @Test func aMailboxChallengeThatIsNotANonceIsNotSigned() async throws {
        let host = host()
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        try await client.signIn(bob)
        await host.forceNonce(SignatureContext.messageHeader.signable(fill(64, 0x01)))
        await #expect(throws: APIError.self) { try await client.list(bob) }
    }

    @Test func aLate401DoesNotSignBackInAfterSignOut() async throws {
        // The session is revoked while a call is in flight, so the host answers it 401.
        actor SignsOutMidCall: HTTPTransport {
            let host: FakeHost
            var client: WebHostClient?
            var logins = 0
            init(host: FakeHost) { self.host = host }
            func arm(_ client: WebHostClient) { self.client = client; logins = 0 }

            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                if request.url!.path == "/api/v1/login" { logins += 1 }
                if request.url!.path == "/api/v1/mailbox/challenge", let client {
                    self.client = nil
                    await client.signOut()
                    await host.expireSessions()
                }
                return try await host.send(request)
            }
        }
        let transport = SignsOutMidCall(host: host())
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: transport)
        try await client.signIn(bob)
        await transport.arm(client)

        await #expect(throws: APIError.self) { try await client.list(bob) }
        #expect(await transport.logins == 0)
        #expect(await !client.isSignedIn)
    }

    @Test func aRefusalReadsAsTheHostsOwnWords() {
        let refusal: any Error = APIError(status: 403, message: "this account is suspended")
        #expect(refusal.localizedDescription == "this account is suspended")
    }
}
