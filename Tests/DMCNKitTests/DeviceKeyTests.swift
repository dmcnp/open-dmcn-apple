import Foundation
#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif
import Testing
@testable import DMCNKit

// The bytes a device signs to answer a relay's challenge. Other halves: open-dmcn
// cmd/dmcnd/web/src/lib/crypto/deviceKey.test.ts (`VEC.challenge`) and Go's
// TestParityVectorDeviceActions, with the same constant.
//
// Fixed input: nonce = 32x0x22.
@Suite struct DeviceChallengeBytes {
    static let challenge =
        "646d636e2d6465766963652d6368616c6c656e67652d7631002222222222222222222222222222222222222222222222222222222222222222"

    @Test func theTagThenTheNonce() {
        #expect(DeviceProof.challengeBytes(nonce: fill(32, 0x22)).hex == Self.challenge)
    }

    // The other three, with Go's and the browser's constants. Fixed inputs: device 32x0x21,
    // nonce and envelope hash 32x0x22, approved at 1700000000, and an address in mixed case so
    // the lowercasing is exercised.
    @Test func approvalRetirementAndSendBytes() {
        let address = "Vector@Parity.Example"
        let lower = "766563746f72407061726974792e6578616d706c65"
        let device = String(repeating: "21", count: 32)
        let nonce = String(repeating: "22", count: 32)
        #expect(
            DeviceProof.approvalBytes(
                address: address, device: fill(32, 0x21), nonce: fill(32, 0x22), approvedAt: 1_700_000_000
            ).hex == "646d636e2d6465766963652d617070726f76652d763100" + lower + device + nonce + "000000006553f100")
        #expect(
            DeviceProof.retirementBytes(address: address, device: fill(32, 0x21), nonce: fill(32, 0x22)).hex
                == "646d636e2d6465766963652d7265746972652d763100" + lower + device + nonce)
        #expect(
            DeviceProof.sendBytes(envelopeHash: fill(32, 0x22)).hex
                == "646d636e2d6465766963652d73656e642d763100" + nonce)
    }

    @Test func aDeviceKeyComesBackFromItsSeed() throws {
        let key = SoftwareDeviceKey()
        let again = try SoftwareDeviceKey(seed: key.seed)
        #expect(again.publicKey == key.publicKey)
        #expect(key.publicKey.count == 32)
    }
}

@Suite struct MailboxOpsCarryTheDeviceProof {
    let bob = SoftwareAccountKeys(address: "bob@parity.example")

    func signedIn(to host: FakeHost, device: (any DeviceKey)?) async throws -> WebHostClient {
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        await client.use(deviceKey: device)
        try await client.signIn(bob)
        return client
    }

    @Test func withNoDeviceKeyOnlyTheAccountSigns() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let client = try await signedIn(to: host, device: nil)
        _ = try await client.list(bob)
        let sent = await host.lastProof
        #expect(sent["signature"] != nil)
        #expect(sent["device_public"] == nil)
        #expect(sent["device_signature"] == nil)
    }

    @Test func theDeviceSignsTheSameNonceUnderItsTag() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let device = SoftwareDeviceKey()
        await host.enrol(device.publicKey)
        let client = try await signedIn(to: host, device: device)
        // The host checks the signature over the tagged nonce, and refuses anything else.
        _ = try await client.list(bob)
        #expect(await host.lastProof["device_public"] == device.publicKey.base64EncodedString())
    }

    @Test func aHostWithNoRegistryIsUnbothered() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let client = try await signedIn(to: host, device: SoftwareDeviceKey())
        _ = try await client.list(bob)
    }

    @Test func aMailboxWithDevicesRefusesTheAccountKeyAlone() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        await host.enrol(SoftwareDeviceKey().publicKey)
        let client = try await signedIn(to: host, device: nil)
        await #expect(throws: APIError.self) { _ = try await client.list(bob) }
    }

    @Test func aDeviceThatIsntOnTheMailboxIsRefused() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        await host.enrol(SoftwareDeviceKey().publicKey)
        let client = try await signedIn(to: host, device: SoftwareDeviceKey())
        await #expect(throws: APIError.self) { _ = try await client.list(bob) }
    }
}

// The registry as this client meets it: it asks to join, and acts on the code that comes back.
@Suite struct TheDeviceRegistry {
    let bob = SoftwareAccountKeys(address: "bob@parity.example")

    func signedIn(to host: FakeHost, device: (any DeviceKey)?) async throws -> WebHostClient {
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: host)
        await client.use(deviceKey: device)
        try await client.signIn(bob)
        return client
    }

    @Test func theFirstDeviceJoinsAtOnceAndAskingAgainChangesNothing() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let client = try await signedIn(to: host, device: SoftwareDeviceKey())
        #expect(try await client.enrolThisDevice(bob, name: "Bob's phone") == .enrolled(first: true))
        #expect(try await client.enrolThisDevice(bob) == .enrolled(first: false))
        _ = try await client.list(bob)
    }

    @Test func aDeviceAlreadyOnTheMailboxDoesNotAskToJoinAgain() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let client = try await signedIn(to: host, device: SoftwareDeviceKey())
        _ = try await client.enrolThisDevice(bob)
        let before = await host.challenged.count
        #expect(try await client.enrolThisDevice(bob) == .enrolled(first: false))
        #expect(await Array(host.challenged.dropFirst(before)) == ["device_list"])
    }

    @Test func aCallerThatCannotApproveOthersLeavesAnEmptyRegistryEmpty() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let client = try await signedIn(to: host, device: SoftwareDeviceKey())
        #expect(try await client.enrolThisDevice(bob, claimFirst: false) == .unclaimed)
        #expect(await host.challenged == ["device_list"])
        #expect(await host.enrolled.isEmpty)
        // A mailbox that does have devices answers the same either way.
        await host.enrol(SoftwareDeviceKey().publicKey)
        #expect(try await client.enrolThisDevice(bob, claimFirst: false) == .needsApproval)
    }

    @Test func aDeviceWaitingOutRecoveryIsNotCalledEnrolled() async throws {
        // The relay refuses it the list and tells its request to join that it's already on.
        let host = FakeHost(directoryKey: bob.ed25519Public)
        await host.enrol(SoftwareDeviceKey().publicKey)
        let mine = SoftwareDeviceKey()
        await host.admitWaiting(mine.publicKey)
        let client = try await signedIn(to: host, device: mine)
        #expect(try await client.enrolThisDevice(bob) == .waiting)
    }

    @Test func recoveryOnAMailboxWithNoDeviceIsNotAWait() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let client = try await signedIn(to: host, device: SoftwareDeviceKey())
        #expect(try await client.requestRecovery(bob) == .enrolled)
    }

    @Test func anApprovalIsSignedByTheKeyThatWasCheckedEvenIfItIsTakenAwayMeanwhile() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let interrupting = InterruptingTransport(host)
        let client = WebHostClient(baseURL: URL(string: "https://host.example")!, transport: interrupting)
        await client.use(deviceKey: SoftwareDeviceKey())
        try await client.signIn(bob)
        _ = try await client.enrolThisDevice(bob)
        // The device key is dropped while the approval's challenge is on the wire.
        await interrupting.onNextChallenge { await client.use(deviceKey: nil) }
        let newcomer = SoftwareDeviceKey().publicKey
        try await client.approve(device: newcomer, keys: bob)
        #expect(await host.lastProof["approver_signature"] != nil)
        #expect(await host.enrolled.contains(newcomer))
    }

    @Test func aSecondDeviceNeedsApprovalAndIsToldSo() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let first = try await signedIn(to: host, device: SoftwareDeviceKey())
        _ = try await first.enrolThisDevice(bob)

        let newKey = SoftwareDeviceKey()
        let second = try await signedIn(to: host, device: newKey)
        #expect(try await second.enrolThisDevice(bob) == .needsApproval)
        do {
            _ = try await second.list(bob)
            Issue.record("a device that isn't on the mailbox read it")
        } catch let error as APIError {
            #expect(error.isDeviceNotEnrolled)
            #expect(error.errorDescription?.contains("Approve it from a device you already use") == true)
        }

        // The first device approves it, over the nonce of its own exchange, and it's on.
        try await first.approve(device: newKey.publicKey, name: "Bob's laptop", keys: bob)
        _ = try await second.list(bob)
        #expect(try await second.enrolThisDevice(bob) == .enrolled(first: false))
    }

    @Test func anApprovalNeedsADeviceThatIsOnTheMailbox() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let first = try await signedIn(to: host, device: SoftwareDeviceKey())
        _ = try await first.enrolThisDevice(bob)
        let stranger = try await signedIn(to: host, device: SoftwareDeviceKey())
        await #expect(throws: APIError.self) {
            try await stranger.approve(device: SoftwareDeviceKey().publicKey, keys: bob)
        }
    }

    // Sent without this device's signature, an approval is a bare request to enrol the other
    // device. On a mailbox with no device yet a relay grants that, and the approver is shut out.
    @Test func anApprovalIsNotSentWithoutADeviceKey() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let keyless = try await signedIn(to: host, device: nil)
        let newcomer = SoftwareDeviceKey().publicKey
        await #expect(throws: APIError.self) { try await keyless.approve(device: newcomer, keys: bob) }
        await #expect(throws: APIError.self) { try await keyless.retire(device: newcomer, keys: bob) }
        #expect(await host.challenged.isEmpty)
        #expect(await host.enrolled.isEmpty)
    }

    // A relay refuses an approval its own clock disagrees with, and a phone's clock is often a
    // few minutes out, so the server's clock dates the approval.
    @Test func anApprovalIsDatedByTheServer() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let first = try await signedIn(to: host, device: SoftwareDeviceKey())
        _ = try await first.enrolThisDevice(bob)

        await host.setServerTime(1_700_000_123)
        try await first.approve(device: SoftwareDeviceKey().publicKey, keys: bob)
        #expect(await host.lastApprovedAt == 1_700_000_123)
    }

    @Test func aRemovedDeviceIsShutOutAndShowsAsRemoved() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        let oldKey = SoftwareDeviceKey()
        let old = try await signedIn(to: host, device: oldKey)
        _ = try await old.enrolThisDevice(bob, name: "Old phone")
        let newKey = SoftwareDeviceKey()
        let new = try await signedIn(to: host, device: newKey)
        try await old.approve(device: newKey.publicKey, keys: bob)

        let removed = try await new.retire(device: oldKey.publicKey, keys: bob)
        #expect(removed.standing() == .removed)
        do {
            _ = try await old.list(bob)
            Issue.record("a removed device read the mailbox")
        } catch let error as APIError {
            #expect(error.isDeviceNotEnrolled)
        }
        #expect(try await old.enrolThisDevice(bob) == .needsApproval)
        let listed = try await new.devices(bob)
        #expect(listed.first { $0.publicKey == oldKey.publicKey }?.standing() == .removed)
        #expect(listed.first { $0.publicKey == newKey.publicKey }?.standing() == .active)
        // A device can't remove itself.
        await #expect(throws: APIError.self) { try await new.retire(device: newKey.publicKey, keys: bob) }
    }

    @Test func aServerWithNoRegistryIsCarriedOnWithout() async throws {
        let none = FakeHost(directoryKey: bob.ed25519Public)
        await none.dropRegistry()
        #expect(try await signedIn(to: none, device: SoftwareDeviceKey()).enrolThisDevice(bob) == .noRegistry)

        let older = FakeHost(directoryKey: bob.ed25519Public)
        await older.predateDevices()
        let client = try await signedIn(to: older, device: SoftwareDeviceKey())
        #expect(try await client.enrolThisDevice(bob) == .noRegistry)
        _ = try await client.list(bob)
    }

    @Test func withNoDeviceKeyThereIsNothingToEnrol() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        #expect(try await signedIn(to: host, device: nil).enrolThisDevice(bob) == nil)
    }

    @Test func recoveryIsRefusedWhereTheDomainHasNone() async throws {
        let host = FakeHost(directoryKey: bob.ed25519Public)
        _ = try await signedIn(to: host, device: SoftwareDeviceKey()).enrolThisDevice(bob)
        let stranded = try await signedIn(to: host, device: SoftwareDeviceKey())
        #expect(try await stranded.requestRecovery(bob) == .disabled)
    }

    @Test func aNameOfManyByteCharactersStaysUnderTheRelaysLimit() throws {
        // 64 characters, 25 bytes each: within the character limit and far over the byte one.
        let family = String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}", count: 64)
        #expect(family.count == 64)
        let kept = DeviceRecord.clipped(family)
        #expect(kept.utf8.count <= DeviceRecord.maxNameBytes)
        #expect(family.hasPrefix(kept) && !kept.isEmpty)
        let sealed = try #require(try WebHostClient.sealedName(family, keys: bob))
        #expect(sealed.count <= 2048)
    }

    @Test func aDeviceNameIsSealedToTheOwnerAndReadBack() throws {
        let sealed = try #require(try WebHostClient.sealedName("  Bob's phone  ", keys: bob))
        #expect(!String(decoding: sealed, as: UTF8.self).contains("phone"))
        let json = """
            {"public":"\(SoftwareDeviceKey().publicKey.base64EncodedString())","enrolled_at":1700000000,\
            "sealed_label":"\(sealed.base64EncodedString())"}
            """
        let record = try JSONDecoder().decode(DeviceRecord.self, from: Data(json.utf8))
        #expect(record.name(keys: bob) == "Bob's phone")
        #expect(record.name(keys: SoftwareAccountKeys(address: "eve@parity.example")) == "")
        #expect(try WebHostClient.sealedName("   ", keys: bob) == nil)
    }

    @Test func aSendCarriesTheDevicesProofOverTheEnvelopeHash() async throws {
        let device = SoftwareDeviceKey()
        let client = try await signedIn(to: FakeHost(directoryKey: bob.ed25519Public), device: device)
        let hash = fill(32, 0x22)
        let fields = try await client.sendProof(envelopeHash: hash)
        #expect(fields["device_public"] == device.publicKey.base64EncodedString())
        let sig = try #require(Data(base64Encoded: fields["device_signature"] ?? ""))
        #expect(
            verifyEd25519(
                publicKey: device.publicKey, message: DeviceProof.sendBytes(envelopeHash: hash), signature: sig))
        // A challenge answer over the same 32 bytes is not a send proof.
        #expect(
            !verifyEd25519(
                publicKey: device.publicKey, message: DeviceProof.challengeBytes(nonce: hash), signature: sig))
        let none = try await signedIn(to: FakeHost(directoryKey: bob.ed25519Public), device: nil)
        #expect(try await none.sendProof(envelopeHash: hash).isEmpty)
    }
}

/// Passes everything to a host, and runs something once while a mailbox challenge is in flight.
private actor InterruptingTransport: HTTPTransport {
    private let host: FakeHost
    private var interruption: (@Sendable () async -> Void)?

    init(_ host: FakeHost) { self.host = host }

    func onNextChallenge(_ run: @escaping @Sendable () async -> Void) { interruption = run }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if request.url?.path == "/api/v1/mailbox/challenge", let run = interruption {
            interruption = nil
            await run()
        }
        return try await host.send(request)
    }
}
