import DMCNKit
import DMCNKitSamples
import Foundation
import Testing

@testable import AppState

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// Serves the sample mailbox, but holds the first listing until told to release it, so a test can
/// sign out, or start the next account, with that listing still in flight.
private actor HeldMailbox: MailboxService {
    private let sample: SampleMailbox
    private let fails: Bool
    private var gate: CheckedContinuation<Void, Never>?
    var isHolding: Bool { gate != nil }

    init(_ sample: SampleMailbox, fails: Bool = false) {
        self.sample = sample
        self.fails = fails
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func list(_ keys: some AccountKeys, limit: Int, cursor: String?) async throws -> MailboxPage {
        await withCheckedContinuation { gate = $0 }
        if fails { throw APIError(status: 502, message: "the relay is down") }
        return try await sample.list(keys, limit: limit, cursor: cursor)
    }

    func body(hash: String, keys: some AccountKeys) async throws -> Dmcn_Relay_MailboxBody {
        try await sample.body(hash: hash, keys: keys)
    }

    func lookup(_ address: String) async throws -> IdentityLookup {
        try await sample.lookup(address)
    }

    func signOut() async {}
}

/// Serves the sample mailbox and counts how often it's listed.
private actor CountingMailbox: MailboxService {
    private let sample: SampleMailbox
    private(set) var lists = 0

    init(_ sample: SampleMailbox) { self.sample = sample }

    func list(_ keys: some AccountKeys, limit: Int, cursor: String?) async throws -> MailboxPage {
        lists += 1
        return try await sample.list(keys, limit: limit, cursor: cursor)
    }

    func body(hash: String, keys: some AccountKeys) async throws -> Dmcn_Relay_MailboxBody {
        try await sample.body(hash: hash, keys: keys)
    }

    func lookup(_ address: String) async throws -> IdentityLookup {
        try await sample.lookup(address)
    }

    func signOut() async {}
}

@MainActor
private func services(_ account: SampleAccount, mailbox: any MailboxService) -> SessionServices {
    let live = SessionServices.sample(account)
    return SessionServices(
        host: "held", keys: live.keys, deviceID: live.deviceID, inbox: Inbox(service: mailbox, keys: account.keys),
        flags: live.flags, labels: live.labels, contacts: live.contacts, filter: live.filter, sent: live.sent,
        drafts: live.drafts, settings: live.settings, storage: live.storage, bridge: live.bridge,
        directory: live.directory, identityRecord: live.identityRecord, deleteMessage: live.deleteMessage,
        composer: nil, isLocalOnly: live.isLocalOnly, search: nil)
}

/// Starts a session whose first listing is held, and returns once it is.
@MainActor
private func startHeld(_ model: AppModel, fails: Bool = false) async throws -> (
    session: MailSession, mailbox: HeldMailbox, load: Task<Void, Never>
) {
    let account = try await SampleAccount()
    let mailbox = HeldMailbox(account.mailbox, fails: fails)
    let load = Task { _ = await model.start(services(account, mailbox: mailbox)) }
    while await !mailbox.isHolding { await Task.yield() }
    guard case .signedIn(let session) = model.phase else { throw APIError(status: 0, message: "no session") }
    return (session, mailbox, load)
}

@MainActor
private func signedIn(_ model: AppModel) throws -> MailSession {
    guard case .signedIn(let session) = model.phase else { throw APIError(status: 0, message: "no session") }
    return session
}

@MainActor
@Suite struct OneSessionNeverReachesAnother {
    @Test func theSampleAccountLoads() async throws {
        let model = AppModel()
        await model.exploreSampleMail()
        let session = try signedIn(model)
        #expect(!session.messages.isEmpty)
        #expect(!session.loadFailed)
        #expect(!session.rows.isEmpty)
    }

    @Test func aMailboxStillBeingFetchedSaysSo() async throws {
        let model = AppModel()
        let (session, mailbox, load) = try await startHeld(model)
        #expect(session.showsLoading)
        await mailbox.release()
        await load.value
        #expect(!session.showsLoading)
        #expect(!session.rows.isEmpty)
    }

    @Test(arguments: [false, true])
    func whatArrivesAfterSignOutIsDropped(fails: Bool) async throws {
        let model = AppModel()
        let (session, mailbox, load) = try await startHeld(model, fails: fails)
        await model.signOut()
        await mailbox.release()
        await load.value
        #expect(session.closed)
        #expect(session.messages.isEmpty)
        #expect(session.errorMessage == nil)
        #expect(!session.loadFailed)
        #expect(!session.isLoading)
    }

    @Test func theNextAccountLoadsWhileTheLastOnesListingIsInFlight() async throws {
        let model = AppModel()
        let (first, mailbox, load) = try await startHeld(model)
        await model.signOut()
        await model.exploreSampleMail()
        let next = try signedIn(model)
        let count = next.messages.count
        #expect(count > 0)
        await mailbox.release()
        await load.value
        #expect(next.messages.count == count)
        #expect(first.messages.isEmpty)
        #expect(!next.isLoading)
    }

    @Test func aFailedLoadSaysSo() async throws {
        let model = AppModel()
        let (session, mailbox, load) = try await startHeld(model, fails: true)
        await mailbox.release()
        await load.value
        #expect(session.loadFailed)
        #expect(session.listError != nil)
    }
}

@MainActor
@Suite struct UnlockingAnAccount {
    private func model(_ vault: InMemoryVault) -> AppModel {
        AppModel(vault: vault, defaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    @Test func nothingIsDecidedUntilTheAccountsAreRead() async {
        let vault = InMemoryVault()
        let account = DeviceAccount(address: "ada@sample.example", host: "sample.example", protection: .passphrase)
        await vault.save(account, secret: Data())
        let model = model(vault)
        guard case .starting = model.phase else {
            Issue.record("must not offer set-up before knowing what's on the device")
            return
        }
        await model.loadAccounts()
        guard case .signedOut = model.phase else {
            Issue.record("reading the accounts ends the wait")
            return
        }
        #expect(model.accounts == [account])
    }

    @Test func aWrongPassphraseStaysLockedAndSaysSo() async throws {
        let vault = InMemoryVault()
        let keys = KeyPayload.generate()
        let bundle = try await EncryptedBundle.encrypt(keys.serialized(), passphrase: "right horse")
        let account = DeviceAccount(address: "ada@sample.example", host: "sample.example", protection: .passphrase)
        await vault.save(account, secret: try JSONEncoder().encode(bundle))
        let model = model(vault)
        await model.loadAccounts()
        #expect(model.accounts == [account])
        await model.unlock(account, passphrase: "wrong horse")
        guard case .signedOut = model.phase else {
            Issue.record("a wrong passphrase must not sign in")
            return
        }
        #expect(model.authError != nil)
        #expect(!model.isBusy)
    }

    @Test func aRemovedAccountLeavesTheList() async throws {
        let vault = InMemoryVault()
        let account = DeviceAccount(address: "ada@sample.example", host: "sample.example", protection: .device)
        await vault.save(account, secret: Data([1]))
        let model = model(vault)
        await model.loadAccounts()
        await vault.remove(account)
        await model.loadAccounts()
        #expect(model.accounts.isEmpty)
    }

    /// The web client's exports open with a generated passcode. The form has to know which kind
    /// of file it was given, and the code has to open it however it is typed.
    @Test func aPasscodeBackupIsRecognisedAndOpens() async throws {
        let keys = KeyPayload.generate()
        let code = Passcode.generate()
        let passcodeFile = try BackupFile.make(address: "ada@sample.example", keys: keys, passcode: code)
        let passphraseFile = try await BackupFile.make(address: "ada@sample.example", keys: keys, passphrase: "words")
        #expect(AppModel.backupProtection(of: passcodeFile) == .passcode)
        #expect(AppModel.backupProtection(of: passphraseFile) == .passphrase)
        #expect(AppModel.backupProtection(of: Data("not a backup".utf8)) == nil)

        let typed = code.uppercased().replacingOccurrences(of: "-", with: " ")
        let opened = try await model(InMemoryVault()).openBackup(
            passcodeFile, passphrase: typed, host: "mail.sample.example")
        #expect(opened.address == "ada@sample.example")
        #expect(opened.keys.serialized() == keys.serialized())
        await #expect(throws: KeystoreError.wrongPasscode) {
            _ = try await model(InMemoryVault()).openBackup(
                passcodeFile, passphrase: Passcode.generate(), host: "mail.sample.example")
        }
    }

    @Test func nothingToExportWithNoAccountOpen() async {
        #expect(throws: AuthError.self) { try model(InMemoryVault()).exportKey() }
    }

    @Test func aBackupForAnotherServerNeedsAUsableHost() async {
        await #expect(throws: AuthError.self) {
            _ = try await model(InMemoryVault()).openBackup(Data(), passphrase: "x", host: "http://plain.example")
        }
    }
}

@MainActor
@Suite struct LeavingTheApp {
    private func signedInModel() async -> AppModel {
        let model = AppModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        await model.exploreSampleMail()
        return model
    }

    @Test func aQuickGlanceElsewhereDoesntLock() async throws {
        let model = await signedInModel()
        let left = Date()
        model.didLeave(at: left)
        await model.didReturn(at: left.addingTimeInterval(AppModel.lockGrace - 1))
        _ = try signedIn(model)
    }

    @Test func rereadingTheAccountsLeavesASessionOpen() async throws {
        let model = await signedInModel()
        await model.loadAccounts()
        _ = try signedIn(model)
    }

    @Test func stayingAwayLocks() async {
        let model = await signedInModel()
        let left = Date()
        model.didLeave(at: left)
        await model.didReturn(at: left.addingTimeInterval(AppModel.lockGrace))
        guard case .signedOut = model.phase else {
            Issue.record("should have locked")
            return
        }
        #expect(model.lockReason == .locked)
    }

    private func counted() async throws -> (AppModel, MailSession, CountingMailbox) {
        let account = try await SampleAccount()
        let mailbox = CountingMailbox(account.mailbox)
        let model = AppModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = await model.start(services(account, mailbox: mailbox))
        return (model, session, mailbox)
    }

    @Test func comingBackLooksForNewMail() async throws {
        let (model, _, mailbox) = try await counted()
        let before = await mailbox.lists
        let left = Date()
        model.didLeave(at: left)
        await model.didReturn(at: left.addingTimeInterval(5))
        #expect(await mailbox.lists > before)
    }

    @Test func becomingActiveWithoutHavingLeftLooksForNothing() async throws {
        let (model, _, mailbox) = try await counted()
        let before = await mailbox.lists
        await model.didReturn()
        #expect(await mailbox.lists == before)
    }

    @Test func anOpenMailboxIsLookedAtAgainUntilTheScreenGoes() async throws {
        let (_, session, mailbox) = try await counted()
        let before = await mailbox.lists
        let fresh = Task { await session.keepFresh(every: .milliseconds(5)) }
        for _ in 0..<2000 where await mailbox.lists < before + 2 {
            try? await Task.sleep(for: .milliseconds(1))
        }
        #expect(await mailbox.lists >= before + 2)
        fresh.cancel()
        await fresh.value
        let stopped = await mailbox.lists
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await mailbox.lists == stopped)
    }

    @Test func turningLockOffKeepsTheSession() async throws {
        let model = await signedInModel()
        model.lockOnLeave = false
        let left = Date()
        model.didLeave(at: left)
        await model.didReturn(at: left.addingTimeInterval(AppModel.lockGrace * 10))
        _ = try signedIn(model)
    }
}

@MainActor
@Suite struct UsingTheMailbox {
    private func session() async throws -> MailSession {
        let model = AppModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        await model.exploreSampleMail()
        return try signedIn(model)
    }

    private func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    @Test func archivingMovesARowOutOfTheInbox() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { !$0.isSent })
        session.toggleArchive(row)
        await settle { !session.rows.contains { $0.id == row.id } }
        #expect(!session.rows.contains { $0.id == row.id })
        session.select(.archive)
        #expect(session.rows.contains { $0.id == row.id })
    }

    @Test func deleteMovesToDeletedAndRestoreBringsItBack() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { !$0.isSent })
        session.trash(row)
        await settle { !session.rows.contains { $0.id == row.id } }
        session.select(.deleted)
        let deleted = try #require(session.rows.first { $0.id == row.id })
        #expect(deleted.inDeleted)
        session.restore(deleted)
        await settle { session.flag(row.id)?.trashedAt == nil }
        session.select(.inbox)
        #expect(session.rows.contains { $0.id == row.id })
    }

    @Test func aWriteTheRelayRefusesIsSaidOutLoud() async throws {
        let session = try await session()
        session.select(.sent)
        let row = try #require(session.rows.first)
        session.toggleStar(row.id)
        await settle { session.errorMessage != nil }
        #expect(session.errorMessage != nil)
    }

    @Test func typingASearchMovesToSearchAndClearingComesBack() async throws {
        let session = try await session()
        session.select(.archive)
        session.query = "subject:verified"
        #expect(session.folder == .search)
        session.query = ""
        #expect(session.folder == .archive)
    }

    @Test func openingAMessageMarksItRead() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.isUnread })
        session.open(row)
        #expect(session.openMessage?.id == row.id)
        await settle { session.flag(row.id)?.read == true }
        #expect(session.flag(row.id)?.read == true)
    }

    @Test func aForgedSenderIsHiddenUnnamedAndTheOwnersToOpen() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == "A forged sender" })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        #expect(reader.decision.withheld)
        #expect(reader.decision.gated && !reader.decision.plainShown && reader.decision.plainTextOffered)
        #expect(!reader.decision.trustActionable)
        #expect(reader.decision.counterpartyAddress == nil)
        #expect(reader.body != .loading)
        reader.reveal()
        #expect(reader.decision.plainShown && !reader.decision.htmlAllowed)
        // A reply would go to the address it names, which isn't who wrote it.
        #expect(!reader.canReply && !reader.canReplyAll)
        reader.reply(all: false)
        #expect(session.composing == nil)
    }

    @Test(arguments: ["A forged sender", "A sender the domain no longer vouches for"])
    func aWithheldMessageCantBeForwarded(subject: String) async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == subject })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        #expect(reader.decision.withheld || reader.decision.disowned)
        #expect(!reader.canForward)
        reader.forward()
        #expect(session.composing == nil)
        #expect(session.openMessage != nil)
    }

    @Test func aDisownedMessageCanBeReadButIsntQuotedUnderItsAddress() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == "A sender the domain no longer vouches for" })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        #expect(reader.decision.gated && reader.decision.plainTextOffered)
        #expect(reader.decision.counterpartyName == "Sender not vouched for")
        guard case .text(let text) = reader.body else {
            Issue.record("expected the text, got \(reader.body)")
            return
        }
        #expect(!text.isEmpty)
        reader.reply(all: false)
        #expect(session.composing?.body.contains("wrote:") == false)
    }

    @Test func aReadableMessageForwardsWithItsSender() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == "A verified sender" })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        #expect(reader.canForward)
        reader.forward()
        #expect(session.composing?.body.contains(reader.message.senderAddress) == true)
    }

    @Test func theFingerprintComesFromTheKeysNotTheDirectory() async throws {
        let session = try await session()
        #expect(session.fingerprintGrouped.count == 49)
        #expect(session.fingerprintGrouped.split(separator: "·").count == 10)
    }

    @Test func theNewsletterCarriesHTML() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == "A newsletter" })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        #expect(reader.html?.contains("Scripts are off.") == true)
    }

    @Test func aVerifiedMessageOpensItsBody() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == "A verified sender" })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        guard case .text(let text) = reader.body else {
            Issue.record("expected the body, got \(reader.body)")
            return
        }
        #expect(!text.isEmpty)
    }

    @Test func aReplyOpensTheComposerAddressedToTheSender() async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == "A verified sender" })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        reader.reply(all: false)
        #expect(session.composing?.to.recipients == [reader.message.senderAddress])
        #expect(session.composing?.body.contains("wrote:") == true)
    }

    /// Cancelling a reply or a forward comes back to the message it started from (#8).
    @Test(arguments: [false, true])
    func closingTheComposerComesBackToTheMessage(forwarding: Bool) async throws {
        let session = try await session()
        let row = try #require(session.rows.first { $0.subject == "A verified sender" })
        session.open(row)
        let reader = try #require(session.openMessage)
        await reader.load()
        if forwarding { reader.forward() } else { reader.reply(all: false) }
        #expect(session.openMessage?.id == row.id)
        await session.putAwayDraft()
        #expect(session.composing == nil)
        #expect(session.openMessage?.id == row.id)
    }

    @Test func sampleMailCantSend() async throws {
        let session = try await session()
        session.compose()
        let compose = try #require(session.composing)
        compose.to.pick("someone@sample.example")
        await compose.send()
        #expect(compose.error != nil)
        #expect(compose.sentReport == nil)
    }
}

@Suite struct HostAddresses {
    @Test(arguments: [
        ("mail.example.org", "https://mail.example.org/"),
        ("https://mail.example.org/", "https://mail.example.org/"),
        ("  mail.example.org:8443/inbox ", "https://mail.example.org:8443/"),
        ("https://[::1]:8443/", "https://[::1]:8443/"),
    ])
    @MainActor func keepsOnlyTheHostAndPort(input: String, expected: String) {
        #expect(AppModel.hostURL(input)?.absoluteString == expected)
    }

    @Test(arguments: [
        "http://mail.example.org", "https://", "not a host",
        "http://192.168.1.5:18099", "http://localhost.evil.example",
    ])
    @MainActor func refusesAnythingElse(input: String) {
        #expect(AppModel.hostURL(input) == nil)
    }

    #if DEBUG
        @Test(arguments: [
            ("http://localhost:18099", "http://localhost:18099/"),
            ("HTTP://LOCALHOST:18099/inbox", "http://localhost:18099/"),
            ("http://127.0.0.1:18099", "http://127.0.0.1:18099/"),
            ("http://[::1]:18099", "http://[::1]:18099/"),
        ])
        @MainActor func debugTakesPlainHTTPToThisMachine(input: String, expected: String) {
            #expect(AppModel.hostURL(input)?.absoluteString == expected)
        }
    #endif
}

@Suite struct PassphraseStrengthMeter {
    @Test(arguments: [
        ("", PassphraseStrength.weak), ("short", .weak), ("longenough", .weak), ("longenough1", .fair),
        ("a much longer passphrase 1", .strong),
    ])
    func buckets(passphrase: String, expected: PassphraseStrength) {
        #expect(PassphraseStrength(passphrase) == expected)
    }
}

/// Just enough of a petition-mode `dmcnd`: signing in fails, so what's left afterwards is on show.
private actor PetitionHost: HTTPTransport {
    var assigned: String?
    var expired = false
    private(set) var completed = 0

    func assign(_ address: String) { assigned = address }
    func expire() { expired = true }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        switch (request.httpMethod ?? "GET", path) {
        case ("POST", "/api/v1/petition"):
            return reply(200, ["code": "0428-9173-5560", "expires_at": "2030-01-02T03:04:05Z"])
        case ("GET", "/api/v1/petition/status"):
            if expired { return reply(404, ["error": "gone", "code": "unknown_code"]) }
            guard let assigned else { return reply(200, ["status": "pending"]) }
            return reply(200, ["status": "assigned", "address": assigned])
        case ("POST", "/api/v1/petition/complete"):
            completed += 1
            return reply(200, ["status": "active", "address": assigned ?? ""])
        case ("GET", "/api/v1/relay-hints"):
            return reply(200, ["relay_hints": [String]()])
        default:
            return reply(500, ["error": "not here"])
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

@MainActor
@Suite struct AskingForAMailbox {
    private let vault = InMemoryVault()
    private let host = PetitionHost()

    private func model() -> AppModel {
        AppModel(
            vault: vault, transport: host,
            dataDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            defaults: UserDefaults(suiteName: UUID().uuidString)!)
    }

    private func requested() async throws -> AppModel {
        let app = model()
        try await app.requestMailbox(host: "mail.test", protection: .passphrase, passphrase: "correct horse")
        return app
    }

    @Test func theKeysWaitUnderTheCodeAndArentAnAccount() async throws {
        let app = try await requested()
        #expect(app.accounts.isEmpty)
        #expect(app.pendingPetition?.petitionCode == "0428-9173-5560")
        #expect(app.pendingPetition?.petitionExpires != nil)
    }

    @Test func closingTheAppDoesntLoseTheRequest() async throws {
        _ = try await requested()
        let reopened = model()
        await reopened.loadAccounts()
        #expect(reopened.pendingPetition?.petitionCode == "0428-9173-5560")
    }

    @Test func aPendingRequestStaysPending() async throws {
        let app = try await requested()
        await app.checkPetition()
        #expect(app.assignedAddress == nil)
        #expect(app.pendingPetition != nil)
    }

    @Test func anAssignedAddressWaitsForThePersonToTakeIt() async throws {
        let app = try await requested()
        await host.assign("alice@mail.test")
        await app.checkPetition()
        #expect(app.assignedAddress == "alice@mail.test")
        #expect(await host.completed == 0)
        #expect(app.accounts.isEmpty)
    }

    @Test func claimingMovesTheKeysEvenIfSigningInThenFails() async throws {
        let app = try await requested()
        await host.assign("alice@mail.test")
        await app.checkPetition()
        await #expect(throws: (any Error).self) { try await app.claimPetition(passphrase: "correct horse") }
        #expect(await host.completed == 1)
        #expect(app.pendingPetition == nil)
        #expect(app.assignedAddress == nil)
        #expect(app.accounts.map(\.address) == ["alice@mail.test"])
        #expect(app.accounts.first?.protection == .passphrase)
    }

    @Test func aWrongPassphraseClaimsNothing() async throws {
        let app = try await requested()
        await host.assign("alice@mail.test")
        await app.checkPetition()
        await #expect(throws: (any Error).self) { try await app.claimPetition(passphrase: "wrong") }
        #expect(await host.completed == 0)
        #expect(app.pendingPetition != nil)
        #expect(app.assignedAddress == "alice@mail.test")
    }

    @Test func anExpiredRequestIsClearedAndSaysSo() async throws {
        let app = try await requested()
        await host.expire()
        await app.checkPetition()
        #expect(app.pendingPetition == nil)
        #expect(app.authError == "That request expired. You can ask for a new one.")
    }

    @Test func startingOverDropsTheKeys() async throws {
        let app = try await requested()
        await app.cancelPetition()
        #expect(app.pendingPetition == nil)
        #expect(await vault.accounts().isEmpty)
    }
}

/// A host that lets anyone in and keeps what each mailbox op was completed with.
private actor RecordingHost: HTTPTransport {
    private(set) var proofs: [[String: String]] = []
    private(set) var ops: [String] = []
    /// What the host answers the device ops with: nil is a registry with no device on it yet.
    private var deviceRefusal: (status: Int, code: String)?
    /// A mailbox that has devices, and this isn't one of them.
    private var shutsOut = false
    /// Requests overlap, so each challenge's op is kept under its own correlation id.
    private var asked: [String: String] = [:]
    /// Ops asked under the pairing session: the throwaway mailbox, which nothing shuts out.
    private var throwaway: Set<String> = []
    /// What was deleted from the throwaway mailbox.
    private(set) var discarded: [String] = []

    /// The account's sealing key, on a host that takes pairing requests. Nil: one that doesn't.
    private var accountX25519: Data?
    /// The device a device on the account approved.
    private var approved: Data?
    private(set) var paths: [String] = []

    func refuseDeviceOps(status: Int, code: String) { deviceRefusal = (status, code) }
    func shutOut() { shutsOut = true }
    func serveAccount(x25519Public: Data) { accountX25519 = x25519Public }
    func letIn(_ device: Data) {
        approved = device
        shutsOut = false
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let nonce = Data(repeating: 7, count: 32).base64EncodedString()
        paths.append(request.url?.path ?? "")
        if let accountX25519 {
            switch request.url?.path ?? "" {
            case "/api/v1/pair/session": return reply(200, ["session_token": "p"])
            case "/api/v1/relay-hints": return reply(200, ["relay_hints": ["/dns4/relay.test/tcp/1/p2p/x"]])
            case "/api/v1/pair/register": return reply(204, [String: String]())
            case "/api/v1/identity/lookup":
                return reply(200, ["address": "alice@mail.test", "x25519_pub": accountX25519.base64EncodedString()])
            case "/api/v1/messages/send": return reply(200, ["envelope_hash": "00"])
            default: break
            }
        }
        switch request.url?.path ?? "" {
        case "/api/v1/login":
            return reply(200, ["ed25519_pub": "", "challenge_nonce": nonce])
        case "/api/v1/login/verify":
            return reply(200, ["session_token": "t"])
        case "/api/v1/mailbox/challenge":
            let op = body["op"] as? String ?? ""
            ops.append(op)
            let id = "c\(ops.count)"
            asked[id] = op
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer p" {
                throwaway.insert(id)
                if op == "delete" { discarded.append(body["hash"] as? String ?? "") }
            }
            return reply(200, ["correlation_id": id, "nonce": nonce])
        case "/api/v1/mailbox/complete":
            proofs.append(body.compactMapValues { $0 as? String })
            let op = asked[body["correlation_id"] as? String ?? ""] ?? ""
            if throwaway.contains(body["correlation_id"] as? String ?? "") {
                if op == "delete" { return reply(200, ["hash": "aa"]) }
                // The approver's answer, waiting where it was sent.
                return reply(200, ["entries": [["hash": "aa", "entry": ""]], "next_cursor": ""])
            }
            if op.hasPrefix("device_"), let deviceRefusal {
                return reply(deviceRefusal.status, ["error": "refused", "code": deviceRefusal.code])
            }
            if shutsOut {
                // The enrolment is the one op the gate lets through, and it is refused by name.
                let code = op == "device_enroll" ? "device_approval_required" : "device_not_enrolled"
                return reply(403, ["error": "refused", "code": code])
            }
            if op == "device_list" {
                let on = approved.map {
                    [["public": $0.base64EncodedString(), "enrolled_at": 1_700_000_000] as [String: Any]]
                }
                return reply(200, ["devices": on ?? []])
            }
            if op == "device_enroll" { return reply(200, ["genesis": true]) }
            return reply(200, ["entries": [[String: String]](), "next_cursor": ""])
        default:
            return reply(404, ["error": "not here"])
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

/// A vault whose keychain gives up the account's secret and not the device key.
private actor KeylessVault: AccountVault {
    private let inner = InMemoryVault()
    func accounts() async -> [DeviceAccount] { await inner.accounts() }
    func save(_ account: DeviceAccount, secret: Data) async { await inner.save(account, secret: secret) }
    func read(_ account: DeviceAccount) async throws -> Data { try await inner.read(account) }
    func remove(_ account: DeviceAccount) async { await inner.remove(account) }
    func deviceKey(for account: DeviceAccount) async throws -> any DeviceKey { throw VaultError.missing }
    func renewDeviceKey(for account: DeviceAccount) async throws -> any DeviceKey { throw VaultError.missing }
    func keepUnlocked(_ account: DeviceAccount, keys: Data) async throws {}
    func unlockedKeys(for account: DeviceAccount) async -> Data? { nil }
    func lock(_ account: DeviceAccount) async {}
}

@MainActor
@Suite struct TheDeviceKey {
    private let vault = InMemoryVault()
    private let host = RecordingHost()
    private let account = DeviceAccount(address: "alice@mail.test", host: "mail.test", protection: .device)

    private func unlocked() async throws -> AppModel {
        let app = AppModel(
            vault: vault, transport: host,
            dataDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            defaults: UserDefaults(suiteName: UUID().uuidString)!)
        await app.unlock(account, passphrase: nil)
        return app
    }

    @Test func everyMailboxRequestIsSignedByThisDeviceToo() async throws {
        let keys = KeyPayload.generate()
        await vault.save(account, secret: keys.serialized())
        _ = try await unlocked()
        let device = try await vault.deviceKey(for: account)
        let proofs = await host.proofs
        #expect(!proofs.isEmpty)
        for proof in proofs {
            #expect(proof["device_public"] == device.publicKey.base64EncodedString())
            let signature = Data(base64Encoded: proof["device_signature"] ?? "") ?? Data()
            #expect(
                verifyEd25519(
                    publicKey: device.publicKey,
                    message: DeviceProof.challengeBytes(nonce: Data(repeating: 7, count: 32)), signature: signature))
        }
    }

    @Test func openingAnAccountWithNoDevicesMakesThisTheFirst() async throws {
        await vault.save(account, secret: KeyPayload.generate().serialized())
        let app = try await unlocked()
        // The first device shuts out every client that only holds the account key. This app can
        // let another device on, so it takes the place.
        let ops = await host.ops
        #expect(ops.contains("device_list"))
        #expect(ops.contains("device_enroll"))
        #expect(app.deviceEnrolment == .enrolled(first: true))
    }

    /// The export is the web client's: a passcode made here, and a file only that passcode opens.
    @Test func exportingTheKeyMakesAPasscodeAndAFileItOpens() async throws {
        let keys = KeyPayload.generate()
        await vault.save(account, secret: keys.serialized())
        let app = try await unlocked()

        let export = try app.exportKey()
        #expect(export.filename == "dmcn-keystore-\(account.address).json")
        #expect(export.passcode == Passcode.format(try Passcode.normalize(export.passcode)))
        #expect(AppModel.backupProtection(of: export.data) == .passcode)
        let opened = try await BackupFile.read(data: export.data, passphrase: export.passcode)
        #expect(opened.address == account.address)
        #expect(opened.keys.serialized() == keys.serialized())

        // A new passcode every time: one file never shares its passcode with another.
        #expect(try app.exportKey().passcode != export.passcode)
    }

    @Test func aDeviceThatIsShutOutKnowsItNeedsApprovalAndSaysSo() async throws {
        await vault.save(account, secret: KeyPayload.generate().serialized())
        await host.shutOut()
        let app = try await unlocked()
        #expect(app.deviceEnrolment == .needsApproval)
        guard case .signedIn(let session) = app.phase else {
            Issue.record("no session")
            return
        }
        // Not "try again": the mailbox will refuse this device every time, and the list offers
        // the way on in place of an error.
        #expect(session.needsApproval)
        #expect(session.listError == nil)
    }

    @Test func askingToPairShowsACodeAndOpensTheMailboxOnceApproved() async throws {
        let keys = KeyPayload.generate()
        await vault.save(account, secret: keys.serialized())
        await host.shutOut()
        await host.serveAccount(x25519Public: keys.x25519Public)
        let app = try await unlocked()
        app.pairingPollInterval = .milliseconds(5)
        guard case .signedIn(let session) = app.phase else {
            Issue.record("no session")
            return
        }

        // The mailbox may have removed this device, and a removed key is never let back on, so
        // the request goes out under a key the mailbox has not seen.
        let removed = try await vault.deviceKey(for: account).publicKey
        app.askToPair()
        while app.pairing == .asking { await Task.yield() }
        guard case .waiting(let code, _) = app.pairing else {
            Issue.record("the request wasn't sent: \(String(describing: app.pairing))")
            return
        }
        #expect(code.count == 14)
        #expect(try await vault.deviceKey(for: account).publicKey != removed)
        // The request carried this device's key, for the approving device to enrol.
        #expect(await host.paths.contains("/api/v1/messages/send"))
        #expect(session.needsApproval)
        #expect(await host.discarded.isEmpty)

        // A device on the account approves it.
        await host.letIn(try await vault.deviceKey(for: account).publicKey)
        while app.pairing != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(app.deviceEnrolment == .enrolled(first: false))
        #expect(!session.needsApproval)
        #expect(session.listError == nil)
        // The answer the approver sent holds the account's keys. It was never needed, and is gone.
        #expect(await host.discarded == ["aa"])
    }

    @Test func aRequestThatCannotBeSentSaysSo() async throws {
        await vault.save(account, secret: KeyPayload.generate().serialized())
        await host.shutOut()
        let app = try await unlocked()
        // This host has no pairing endpoints.
        app.askToPair()
        while app.pairing == .asking { await Task.yield() }
        guard case .failed = app.pairing else {
            Issue.record("a request that failed didn't say so")
            return
        }
    }

    @Test func aServerWithNoRegistryStillOpens() async throws {
        await vault.save(account, secret: KeyPayload.generate().serialized())
        await host.refuseDeviceOps(status: 501, code: "unsupported")
        let app = try await unlocked()
        #expect(app.deviceEnrolment == .noRegistry)
        guard case .signedIn = app.phase else {
            Issue.record("the account didn't open against a server with no registry")
            return
        }
    }

    @Test func aServerThatCannotAnswerLeavesItUnknownAndStillOpens() async throws {
        await vault.save(account, secret: KeyPayload.generate().serialized())
        await host.refuseDeviceOps(status: 502, code: "")
        let app = try await unlocked()
        #expect(app.deviceEnrolment == nil)
        guard case .signedIn = app.phase else {
            Issue.record("an enrolment that failed kept the account from opening")
            return
        }
    }

    @Test func aDeviceKeyThatCannotBeReadIsNotBlamedOnApproval() async throws {
        let vault = KeylessVault()
        await vault.save(account, secret: KeyPayload.generate().serialized())
        await host.shutOut()
        let app = AppModel(
            vault: vault, transport: host,
            dataDirectory: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString),
            defaults: UserDefaults(suiteName: UUID().uuidString)!)
        await app.unlock(account, passphrase: nil)
        guard case .signedIn(let session) = app.phase else {
            Issue.record("a device key that couldn't be read kept the account from opening")
            return
        }
        #expect(app.deviceEnrolment == nil)
        #expect(session.listError?.contains("couldn't read its own key") == true)
        #expect(session.listError?.contains("isn't approved") == false)
    }

    @Test func theSameKeyIsUsedTheNextTime() async throws {
        await vault.save(account, secret: KeyPayload.generate().serialized())
        _ = try await unlocked()
        _ = try await unlocked()
        #expect(Set(await host.proofs.compactMap { $0["device_public"] }).count == 1)
    }

    @Test func itIsNotTheAccountKey() async throws {
        let keys = KeyPayload.generate()
        await vault.save(account, secret: keys.serialized())
        #expect(try await vault.deviceKey(for: account).publicKey != keys.ed25519Public)
    }

    @Test func forgettingTheAccountKeepsItsDeviceKey() async throws {
        // A restore from a backup has to come back as the device the mailbox already knows.
        await vault.save(account, secret: KeyPayload.generate().serialized())
        let before = try await vault.deviceKey(for: account).publicKey
        await vault.remove(account)
        #expect(try await vault.deviceKey(for: account).publicKey == before)
    }
}

/// A vault that counts how often an account's own protection was gone through.
private actor CountingVault: AccountVault {
    private let inner = InMemoryVault()
    private(set) var reads = 0
    func accounts() async -> [DeviceAccount] { await inner.accounts() }
    func save(_ account: DeviceAccount, secret: Data) async { await inner.save(account, secret: secret) }
    func read(_ account: DeviceAccount) async throws -> Data {
        reads += 1
        return try await inner.read(account)
    }
    func remove(_ account: DeviceAccount) async { await inner.remove(account) }
    func deviceKey(for account: DeviceAccount) async throws -> any DeviceKey { await inner.deviceKey(for: account) }
    func renewDeviceKey(for account: DeviceAccount) async throws -> any DeviceKey {
        await inner.renewDeviceKey(for: account)
    }
    func keepUnlocked(_ account: DeviceAccount, keys: Data) async { await inner.keepUnlocked(account, keys: keys) }
    func unlockedKeys(for account: DeviceAccount) async -> Data? { await inner.unlockedKeys(for: account) }
    func lock(_ account: DeviceAccount) async { await inner.lock(account) }
}

/// Passes requests on, noting at each one what a test asks it to look at.
private actor WatchedHost: HTTPTransport {
    private let inner: any HTTPTransport
    private var look: (@Sendable () async -> Bool)?
    private(set) var seen: [Bool] = []

    init(_ inner: any HTTPTransport) { self.inner = inner }

    func watch(_ look: @escaping @Sendable () async -> Bool) { self.look = look }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let look { seen.append(await look()) }
        return try await inner.send(request)
    }
}

@MainActor
@Suite struct StayingUnlocked {
    private let vault = CountingVault()
    private let host = RecordingHost()
    private let alice = DeviceAccount(address: "alice@mail.test", host: "mail.test", protection: .device)
    private let bob = DeviceAccount(address: "bob@mail.test", host: "mail.test", protection: .device)
    private let defaults = UserDefaults(suiteName: UUID().uuidString)!
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    private func app() async -> AppModel {
        if await vault.accounts().isEmpty {
            await vault.save(alice, secret: KeyPayload.generate().serialized())
            await vault.save(bob, secret: KeyPayload.generate().serialized())
        }
        let app = AppModel(vault: vault, transport: host, dataDirectory: directory, defaults: defaults)
        await app.loadAccounts()
        return app
    }

    private func openAddress(_ app: AppModel) -> String? {
        if case .signedIn(let session) = app.phase { return session.address }
        return nil
    }

    /// Both accounts unlocked, Bob's open.
    private func bothUnlocked() async -> AppModel {
        let app = await app()
        await app.unlock(alice, passphrase: nil)
        await app.switchTo(bob)
        await app.unlock(bob, passphrase: nil)
        return app
    }

    @Test func switchingToALockedAccountLeavesItsUnlockOnThePicker() async {
        let app = await app()
        await app.unlock(alice, passphrase: nil)
        await app.switchTo(bob)
        #expect(openAddress(app) == nil)
        // The one that was left is still unlocked.
        #expect(app.isUnlocked(alice))
        #expect(!app.isUnlocked(bob))
    }

    @Test func switchingBetweenUnlockedAccountsAsksForNothing() async {
        let app = await bothUnlocked()
        #expect(await vault.reads == 2)
        await app.switchTo(alice)
        #expect(openAddress(app) == alice.address)
        await app.switchTo(bob)
        #expect(openAddress(app) == bob.address)
        #expect(await vault.reads == 2)
    }

    @Test func switchingNeverShowsThePickerOnTheWay() async {
        let watched = WatchedHost(host)
        await vault.save(alice, secret: KeyPayload.generate().serialized())
        await vault.save(bob, secret: KeyPayload.generate().serialized())
        let app = AppModel(vault: vault, transport: watched, dataDirectory: directory, defaults: defaults)
        await app.loadAccounts()
        await app.unlock(alice, passphrase: nil)
        await app.switchTo(bob)
        await app.unlock(bob, passphrase: nil)

        // What is on screen at every request the switch makes.
        await watched.watch { await MainActor.run { if case .signedIn = app.phase { true } else { false } } }
        await app.switchTo(alice)
        #expect(openAddress(app) == alice.address)
        let seen = await watched.seen
        #expect(!seen.isEmpty)
        #expect(seen.allSatisfy { $0 })
    }

    @Test func signingOutLocksThatAccountOnly() async {
        let app = await bothUnlocked()
        await app.signOut()
        #expect(openAddress(app) == nil)
        #expect(!app.isUnlocked(bob))
        #expect(app.isUnlocked(alice))
    }

    @Test func goingToThePickerLocksNothing() async {
        let app = await bothUnlocked()
        await app.showAccounts()
        #expect(openAddress(app) == nil)
        #expect(app.isUnlocked(alice) && app.isUnlocked(bob))
    }

    @Test func stayingAwayLocksEveryAccount() async {
        let app = await bothUnlocked()
        let left = Date()
        app.didLeave(at: left)
        await app.didReturn(at: left.addingTimeInterval(AppModel.lockGrace))
        #expect(openAddress(app) == nil)
        #expect(!app.isUnlocked(alice) && !app.isUnlocked(bob))
        // Nothing was kept for the next start either.
        #expect(await vault.unlockedKeys(for: alice) == nil)
        let next = await self.app()
        #expect(openAddress(next) == nil)
        #expect(!next.isUnlocked(alice))
    }

    @Test func withLockingOffTheAppStartsUnlockedWhereItWasLeft() async throws {
        let app = await app()
        app.lockOnLeave = false
        await app.unlock(alice, passphrase: nil)
        await app.switchTo(bob)
        await app.unlock(bob, passphrase: nil)
        #expect(await vault.reads == 2)

        // The app is closed and started again.
        let next = await self.app()
        #expect(openAddress(next) == bob.address)
        #expect(next.isUnlocked(alice))
        await next.switchTo(alice)
        #expect(openAddress(next) == alice.address)
        #expect(await vault.reads == 2)

        // Signing out of one is still a lock, and it lasts.
        await next.signOut()
        #expect(await vault.unlockedKeys(for: alice) == nil)
        #expect(await vault.unlockedKeys(for: bob) != nil)

        // Turning locking back on leaves nothing readable without the account's own protection.
        next.lockOnLeave = true
        while await vault.unlockedKeys(for: bob) != nil { try await Task.sleep(for: .milliseconds(5)) }
    }

    @Test func turningLockingOffKeepsWhatIsAlreadyUnlocked() async throws {
        let app = await app()
        await app.unlock(alice, passphrase: nil)
        #expect(await vault.unlockedKeys(for: alice) == nil)
        app.lockOnLeave = false
        while await vault.unlockedKeys(for: alice) == nil { try await Task.sleep(for: .milliseconds(5)) }
    }
}
