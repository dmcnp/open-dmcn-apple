import DMCNKit
import DMCNKitSamples
import Foundation
import Testing

@testable import AppState

/// The sample account's storage, with flag writes that can be held until released, and any write
/// that can be refused.
private actor GatedFlags: PersonalStorage {
    private let inner: InMemoryPersonalStorage
    private var holding = false
    private var holdingList = false
    private var listWaiting: CheckedContinuation<Void, Never>?
    var listHeld: Bool { listWaiting != nil }
    private var refusing: Set<String> = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var writes: [String] = []

    init(_ inner: InMemoryPersonalStorage) { self.inner = inner }

    var held: Int { waiting.count }

    func hold() { holding = true }

    /// The next listing of flags is read at once but answered only on `releaseList`, so a write can
    /// land in between.
    func holdList() { holdingList = true }

    func releaseList() {
        holdingList = false
        listWaiting?.resume()
        listWaiting = nil
    }

    func release() {
        holding = false
        let all = waiting
        waiting = []
        all.forEach { $0.resume() }
    }

    /// Writes to these messages' flags are refused from now on.
    func refuse(_ hashes: [String]) { refusing.formUnion(hashes.map(FlagStore.key)) }

    func refuseLabelEdits() { refusing.insert(LabelStore.key) }

    func get<T: Decodable & Sendable>(_ key: String, as type: T.Type) async throws -> StorageEntry<T>? {
        try await inner.get(key, as: type)
    }

    func put(_ key: String, _ value: some Encodable & Sendable, expectedVersion: Int) async throws -> Int {
        if key == LabelStore.key, refusing.contains(key) { throw APIError(status: 503, message: "no connection") }
        if key.hasPrefix("flags/") {
            if holding { await withCheckedContinuation { waiting.append($0) } }
            if refusing.contains(key) { throw APIError(status: 503, message: "no connection") }
            writes.append(key)
        }
        return try await inner.put(key, value, expectedVersion: expectedVersion)
    }

    func list<T: Decodable & Sendable>(prefix: String, as type: T.Type) async throws -> [StorageEntry<T>] {
        let entries = try await inner.list(prefix: prefix, as: type)
        if prefix == "flags/", holdingList { await withCheckedContinuation { listWaiting = $0 } }
        return entries
    }

    func listKeys(prefix: String) async throws -> [(key: String, version: Int)] {
        try await inner.listKeys(prefix: prefix)
    }

    func delete(_ key: String) async throws { try await inner.delete(key) }

    func stat() async throws -> StorageUsage { try await inner.stat() }
}

@MainActor
@Suite struct ChangingFlags {
    private func session() async throws -> (MailSession, GatedFlags) {
        let account = try await SampleAccount()
        let gate = GatedFlags(account.storage)
        let live = SessionServices.sample(account)
        let services = SessionServices(
            host: live.host, keys: live.keys, deviceID: live.deviceID, inbox: live.inbox,
            flags: FlagStore(storage: gate, deviceID: account.deviceID), labels: LabelStore(storage: gate),
            contacts: live.contacts, filter: live.filter, sent: live.sent, drafts: live.drafts,
            settings: live.settings, storage: live.storage, bridge: live.bridge, directory: live.directory,
            identityRecord: live.identityRecord, deleteMessage: live.deleteMessage, composer: nil,
            isLocalOnly: live.isLocalOnly, search: nil)
        let model = AppModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let session = await model.start(services)
        return (session, gate)
    }

    private func settle(_ until: () async -> Bool) async {
        for _ in 0..<2000 {
            if await until() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Stored, not just on screen: what a fresh listing would show.
    private func stored(_ session: MailSession, _ hash: String) async throws -> FlagRecord? {
        try await session.services.flags.list()[hash]
    }

    @Test func twoLabelsTappedQuicklyAreBothKept() async throws {
        let (session, gate) = try await session()
        let row = try #require(session.rows.first { !$0.isSent && session.canLabel($0) })
        let target = MailSession.FilingTarget(row)
        let ids = session.labels.map(\.id)
        try #require(ids.count >= 2)
        let before = session.labelIDs(of: target)
        await gate.hold()
        session.toggleLabel(ids[0], on: target)
        session.toggleLabel(ids[1], on: target)
        // Both show at once, before anything is saved.
        #expect(Set(session.labelIDs(of: target)) == Set(before).symmetricDifference([ids[0], ids[1]]))
        await gate.release()
        await settle { await gate.writes.count >= 2 }
        await settle { session.labelIDs(of: target) == (try? await stored(session, row.id))?.labelIds ?? [] }
        let saved = try await stored(session, row.id)?.labelIds ?? []
        #expect(Set(saved) == Set(before).symmetricDifference([ids[0], ids[1]]))
    }

    @Test func mailOpenedWhileItsBeingFiledStaysFiledAndIsRead() async throws {
        let (session, gate) = try await session()
        let row = try #require(session.rows.first { $0.isUnread && !$0.isSent })
        let folder = try #require(session.folders.first)
        await gate.hold()
        session.setFlag(row.id, MailView.filingDelta(to: folder.id))
        session.open(row)
        await gate.release()
        await settle { await gate.writes.count >= 2 }
        await settle { (try? await stored(session, row.id))?.read == true }
        let saved = try await stored(session, row.id)
        #expect(saved?.folderId == folder.id)
        #expect(saved?.read == true)
    }

    @Test func aRefusedChangeComesOffTheScreenAndLeavesNoUndo() async throws {
        let (session, gate) = try await session()
        let row = try #require(session.rows.first { !$0.isSent })
        await gate.refuse(row.hashes)
        session.trash(row)
        #expect(!session.rows.contains { $0.id == row.id })
        await settle { session.errorMessage != nil }
        await settle { session.rows.contains { $0.id == row.id } }
        #expect(session.rows.contains { $0.id == row.id })
        // Give a wrongly shown banner every chance to appear.
        for _ in 0..<20 { await Task.yield() }
        #expect(session.undoNotice == nil)
    }

    @Test func undoNamesOnlyTheMessagesThatMoved() async throws {
        let (session, gate) = try await session()
        let rows = Array(session.rows.filter { !$0.isSent }.prefix(3))
        try #require(rows.count == 3)
        let folder = try #require(session.folders.first)
        await gate.refuse(rows[2].hashes)
        let offer = MailSession.FilingOffer(
            senders: [.init(address: "someone@sample.example", name: "Someone")], folderID: folder.id,
            folderName: folder.name, fromName: "the Inbox", messages: [rows[0].hashes],
            others: rows[1].hashes + rows[2].hashes)
        await session.acceptFilingOffer(offer)
        await settle { session.undoNotice != nil }
        let notice = try #require(session.undoNotice)
        #expect(notice.text == "Moved 2 messages to \(folder.name)")
        #expect(Set(notice.restore.keys) == Set(rows[0].hashes + rows[1].hashes))
    }

    @Test func undoAfterAMoveThatIsStillSavingPutsItBack() async throws {
        let (session, gate) = try await session()
        let row = try #require(session.rows.first { !$0.isSent })
        session.trash(row)
        await settle { session.undoNotice != nil }
        let notice = try #require(session.undoNotice)
        await gate.hold()
        session.undo(notice)
        #expect(session.rows.contains { $0.id == row.id })
        await gate.release()
        await settle { (try? await stored(session, row.id))?.trashedAt == nil }
        #expect(try await stored(session, row.id)?.trashedAt == nil)
    }

    /// One message listed twice must not take the app down (#18).
    @Test func aRepeatedCopyIsChangedOnce() async throws {
        let (session, gate) = try await session()
        let row = try #require(session.rows.first { !$0.isSent })
        let before = await gate.writes.count
        session.trashWithUndo([row.id, row.id])
        session.setArchived(true, [row.id, row.id])
        await settle { session.undoNotice?.text == "Archived" }
        #expect(await gate.writes.count == before + 2)
    }

    @Test func aReorderThatCouldntBeSavedGoesBack() async throws {
        let (session, gate) = try await session()
        let before = session.folders.map(\.id)
        try #require(before.count >= 2)
        await gate.refuseLabelEdits()
        session.reorderFolders(before.reversed())
        #expect(session.folders.map(\.id) == before.reversed())
        await settle { session.errorMessage != nil }
        #expect(session.folders.map(\.id) == before)
    }

    @Test func aFoldersRulesScreenKeepsItsNameWhenTheLastRuleGoes() async throws {
        let (session, _) = try await session()
        let folder = try #require(session.folders.first { $0.name == SampleAccount.emptyFolderName })
        let row = try #require(session.rows.first { !$0.isSent })
        let offer = MailSession.FilingOffer(
            senders: [.init(address: "someone@sample.example", name: "Someone")], folderID: folder.id,
            folderName: folder.name, fromName: "the Inbox", messages: [row.hashes], others: [])
        await session.acceptFilingOffer(offer)
        #expect(session.filingRules(in: folder.id).map(\.sender) == ["someone@sample.example"])
        #expect(session.filingRulesTitle(folder.id) == folder.name)
        await session.removeFilingRule("someone@sample.example")
        #expect(session.filingRules(in: folder.id).isEmpty)
        #expect(session.filingRulesTitle(folder.id) == folder.name)
        #expect(session.filingRulesTitle(nil) == "Deleted folders")
    }

    @Test func aRefreshReadBeforeAWriteLandedDoesntUndoIt() async throws {
        let (session, gate) = try await session()
        let row = try #require(session.rows.first { !$0.isSent && !$0.isStarred })
        await gate.holdList()
        let refreshing = Task { await session.refresh() }
        await settle { await gate.listHeld }
        await session.setFlag(row.id, FlagDelta(starred: .set(true))).value
        await gate.releaseList()
        await refreshing.value
        #expect(session.flag(row.id)?.starred == true)
    }

    @Test func openingReadMailWritesNothing() async throws {
        let (session, gate) = try await session()
        let row = try #require(
            session.rows.first { !$0.isUnread && !$0.isSent && $0.subject == SampleAccount.Subject.read })
        let before = await gate.writes.count
        session.open(row)
        session.closeMessage()
        session.open(row)
        for _ in 0..<20 { await Task.yield() }
        #expect(await gate.writes.count == before)
    }

    // MARK: Filing (#20)

    @Test func aSenderRuleFilesNewMailAndTheRowSaysHowItWasFiled() async throws {
        let (session, _) = try await session()
        let projects = try #require(session.folders.first { $0.name == SampleAccount.folderName })
        await settle { session.place(of: hash(session, SampleAccount.Subject.ruleFiled)) == .folder(projects.id) }
        session.select(.folder(projects.id))
        let row = try #require(session.rows.first { $0.subject == SampleAccount.Subject.ruleFiled })
        await settle { session.filedByAddressOnly(row) }
        #expect(session.filedByAddressOnly(session.rows.first { $0.id == row.id } ?? row))
        #expect(session.filingRules(in: projects.id).count == 1)
    }

    @Test func filingAsksAboutTheSendersOtherMailFirst() async throws {
        let (session, _) = try await session()
        let folder = try #require(session.folders.first { $0.name == SampleAccount.emptyFolderName })
        let row = try #require(session.rows.first { $0.subject == "A verified sender" })
        session.file(row, in: folder.id)
        let offer = try #require(session.filingOffer)
        // Nothing moves until it's answered.
        #expect(session.place(of: row.id) == .inbox)
        #expect(offer.folderID == folder.id)
        session.fileOnlyThis(offer)
        #expect(session.filingOffer == nil)
        #expect(session.place(of: row.id) == .folder(folder.id))
        await settle { session.undoNotice != nil }
        let notice = try #require(session.undoNotice)
        session.undo(notice)
        #expect(session.place(of: row.id) == .inbox)
        // No rule was made for "just this one".
        #expect(session.swipeFiling.rule(for: "ada@sample.example") == nil)
    }

    private func hash(_ session: MailSession, _ subject: String) -> String {
        (session.rows.first { $0.subject == subject }?.id)
            ?? session.messages.first { $0.subject == subject }?.hash ?? ""
    }
}

/// Where the account opens on this device (#10).
@MainActor
@Suite struct TheStartFolder {
    private func open(_ defaults: UserDefaults, _ account: SampleAccount) async -> MailSession {
        await AppModel(defaults: defaults).start(SessionServices.sample(account))
    }

    @Test func aChosenFolderIsWhereTheAccountOpensNextTime() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let account = try await SampleAccount()
        let first = await open(defaults, account)
        #expect(first.folder == .inbox)
        let projects = try #require(first.folders.first { $0.name == SampleAccount.folderName })
        first.setStartFolder(projects.id)
        let next = await open(defaults, account)
        #expect(next.startFolderID == projects.id)
        #expect(next.folder == .folder(projects.id))
        #expect(next.rows.contains { $0.subject == SampleAccount.Subject.filed })
        // Only on opening: a refresh leaves the owner where they went.
        next.select(.archive)
        await next.refresh()
        #expect(next.folder == .archive)
    }

    @Test func aFolderThatsGoneOpensTheInbox() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let account = try await SampleAccount()
        let first = await open(defaults, account)
        first.setStartFolder("no-such-folder")
        let next = await open(defaults, account)
        #expect(next.folder == .inbox)
    }

    @Test func theInboxIsTheDefaultAndCanBeChosenAgain() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let account = try await SampleAccount()
        let first = await open(defaults, account)
        #expect(first.startFolderID == nil)
        first.setStartFolder(first.folders.first?.id)
        first.setStartFolder(nil)
        let next = await open(defaults, account)
        #expect(next.startFolderID == nil)
        #expect(next.folder == .inbox)
    }
}

/// Choosing several messages and acting on them together (#9).
@MainActor
@Suite struct SelectingMessages {
    private func session() async throws -> MailSession {
        let model = AppModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        await model.exploreSampleMail()
        guard case .signedIn(let session) = model.phase else { throw APIError(status: 0, message: "no session") }
        return session
    }

    private func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() { try? await Task.sleep(for: .milliseconds(1)) }
    }

    @Test func selectAllAndBackToNone() async throws {
        let session = try await session()
        session.startSelecting()
        #expect(session.selection.isEmpty)
        session.toggleSelectAll()
        #expect(session.allSelected)
        #expect(session.selectionTitle == "\(session.rows.count) selected")
        session.toggleSelectAll()
        #expect(session.selection.isEmpty)
    }

    @Test func markingReadAndUnreadTogether() async throws {
        let session = try await session()
        let unread = session.rows.filter { $0.isUnread && !$0.isSent }.prefix(2)
        try #require(unread.count == 2)
        session.startSelecting()
        unread.forEach(session.toggleSelected)
        #expect(session.selectionHasUnread)
        session.markSelected(read: true)
        #expect(!session.isSelecting)
        for row in unread { #expect(session.flag(row.id)?.read == true) }
        session.startSelecting()
        unread.forEach(session.toggleSelected)
        #expect(!session.selectionHasUnread)
        session.markSelected(read: false)
        for row in unread { #expect(session.flag(row.id)?.read == false) }
    }

    @Test func deletingSeveralOffersOneUndo() async throws {
        let session = try await session()
        let rows = Array(session.rows.filter { !$0.isSent }.prefix(3))
        session.startSelecting()
        rows.forEach(session.toggleSelected)
        session.trashSelected()
        for row in rows { #expect(!session.rows.contains { $0.id == row.id }) }
        await settle { session.undoNotice != nil }
        let notice = try #require(session.undoNotice)
        #expect(notice.text == "Moved 3 messages to Deleted")
        session.undo(notice)
        for row in rows { #expect(session.rows.contains { $0.id == row.id }) }
    }

    @Test func withTheQuestionTurnedOffSeveralMoveStraightAway() async throws {
        let session = try await session()
        await session.setAsksAboutSender(false)
        let folder = try #require(session.folders.first { $0.name == SampleAccount.emptyFolderName })
        let rows = Array(session.rows.filter { !$0.isSent }.prefix(2))
        try #require(rows.count == 2)
        session.startSelecting()
        rows.forEach(session.toggleSelected)
        #expect(session.selectionCanFile)
        session.fileSelected(in: folder.id)
        #expect(session.filingOffer == nil)
        #expect(!session.isSelecting)
        for row in rows { #expect(session.place(of: row.id) == .folder(folder.id)) }
    }

    @Test func aLabelGoesOnEverythingChosenThenComesOff() async throws {
        let session = try await session()
        let label = try #require(session.labels.first)
        let rows = Array(session.rows.filter { !$0.isSent && !$0.inDeleted }.prefix(3))
        session.startSelecting()
        rows.forEach(session.toggleSelected)
        session.toggleLabelOnSelected(label.id)
        #expect(session.selectionHasLabel(label.id))
        session.toggleLabelOnSelected(label.id)
        #expect(!session.selectionHasLabel(label.id))
        let labelled = rows.filter { (session.flag($0.id)?.labelIds ?? []).contains(label.id) }
        #expect(labelled.isEmpty)
    }

    @Test func sentRowsCantBeChangedTogether() async throws {
        let session = try await session()
        session.select(.sent)
        let row = try #require(session.rows.first)
        session.startSelecting()
        session.toggleSelected(row)
        #expect(!session.canSelect)
        #expect(!session.selectionCanFile)
        #expect(!session.selectionCanTrash)
    }

    @Test func changingFolderEndsSelecting() async throws {
        let session = try await session()
        session.startSelecting()
        session.toggleSelectAll()
        session.select(.archive)
        #expect(!session.isSelecting)
        #expect(session.selection.isEmpty)
    }
}

/// Moving several chosen messages asks about their senders, once for all of them, the way filing
/// one message does, unless the question is turned off in Settings.
@MainActor
@Suite struct AskingAboutSendersWhenMovingSeveral {
    private let ada = "ada@sample.example"
    private let elsewhere = "someone@elsewhere.example"

    private func session() async throws -> (MailSession, FolderDef) {
        let model = AppModel(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        await model.exploreSampleMail()
        guard case .signedIn(let session) = model.phase else { throw APIError(status: 0, message: "no session") }
        let folder = try #require(session.folders.first { $0.name == SampleAccount.emptyFolderName })
        return (session, folder)
    }

    private func settle(_ until: () -> Bool) async {
        for _ in 0..<2000 where !until() { try? await Task.sleep(for: .milliseconds(1)) }
    }

    private func row(_ session: MailSession, _ subject: String) throws -> MailRow {
        try #require(session.rows.first { $0.subject == subject })
    }

    private func sender(_ session: MailSession, _ row: MailRow) -> String? {
        session.messages.first { $0.hash == row.id }.flatMap(MailView.filingSender)
    }

    private func choose(_ session: MailSession, _ rows: [MailRow]) {
        session.startSelecting()
        rows.forEach(session.toggleSelected)
    }

    /// The Inbox mail from these senders that isn't chosen.
    private func othersInInbox(_ session: MailSession, from senders: [String], besides chosen: [MailRow]) -> [String] {
        let chosen = Set(chosen.flatMap(\.hashes))
        return session.messages.filter { message in
            guard let sender = MailView.filingSender(message), senders.contains(sender) else { return false }
            return !chosen.contains(message.hash) && session.place(of: message.hash) == .inbox
        }.map(\.hash)
    }

    @Test func itAsksOnceAboutEverySenderAndMovesNothingYet() async throws {
        let (session, folder) = try await session()
        let chosen = [try row(session, "A verified sender"), try row(session, "An unverified sender")]
        choose(session, chosen)
        session.fileSelected(in: folder.id)
        let offer = try #require(session.filingOffer)
        #expect(Set(offer.senders.map(\.address)) == [ada, elsewhere])
        #expect(offer.title == "Move mail from these 2 senders to \(folder.name)?")
        #expect(offer.answer == "Always move to \(folder.name)")
        #expect(offer.onlyThese == "Just these 2")
        #expect(offer.fromName == "the Inbox")
        #expect(Set(offer.others) == Set(othersInInbox(session, from: [ada, elsewhere], besides: chosen)))
        #expect(offer.others.filter { hash in chosen.contains { $0.hashes.contains(hash) } }.isEmpty)
        // Nothing moves until it's answered, and what's chosen stays chosen.
        for row in chosen { #expect(session.place(of: row.id) == .inbox) }
        #expect(session.isSelecting)
        #expect(session.selection == Set(chosen.map(\.id)))
    }

    @Test func cancelMovesNothingAndKeepsTheChoice() async throws {
        let (session, folder) = try await session()
        let chosen = [try row(session, "A verified sender"), try row(session, "An unverified sender")]
        choose(session, chosen)
        session.fileSelected(in: folder.id)
        #expect(session.filingOffer != nil)
        session.dismissFilingOffer()
        #expect(session.filingOffer == nil)
        for _ in 0..<20 { await Task.yield() }
        for row in chosen { #expect(session.place(of: row.id) == .inbox) }
        #expect(session.undoNotice == nil)
        #expect(session.isSelecting)
        #expect(session.selection == Set(chosen.map(\.id)))
    }

    @Test func justTheseMovesOnlyWhatWasChosenAndMakesNoRule() async throws {
        let (session, folder) = try await session()
        let chosen = [try row(session, "A verified sender"), try row(session, "An unverified sender")]
        let others = othersInInbox(session, from: [ada, elsewhere], besides: chosen)
        try #require(!others.isEmpty)
        choose(session, chosen)
        session.fileSelected(in: folder.id)
        session.fileOnlyThis(try #require(session.filingOffer))
        #expect(!session.isSelecting)
        for row in chosen { #expect(session.place(of: row.id) == .folder(folder.id)) }
        for hash in others { #expect(session.place(of: hash) == .inbox) }
        #expect(session.swipeFiling.rule(for: ada) == nil)
        #expect(session.swipeFiling.rule(for: elsewhere) == nil)
        await settle { session.undoNotice != nil }
        let notice = try #require(session.undoNotice)
        #expect(notice.text == "Moved 2 messages to \(folder.name)")
        session.undo(notice)
        for row in chosen { #expect(session.place(of: row.id) == .inbox) }
    }

    @Test func alwaysMakesARuleForEachSenderAndUndoTakesThemAllBack() async throws {
        let (session, folder) = try await session()
        let chosen = [try row(session, "A verified sender"), try row(session, "An unverified sender")]
        let others = othersInInbox(session, from: [ada, elsewhere], besides: chosen)
        choose(session, chosen)
        session.fileSelected(in: folder.id)
        await session.acceptFilingOffer(try #require(session.filingOffer))
        #expect(!session.isSelecting)
        #expect(session.swipeFiling.rule(for: ada)?.folderID == folder.id)
        #expect(session.swipeFiling.rule(for: elsewhere)?.folderID == folder.id)
        for row in chosen { #expect(session.place(of: row.id) == .folder(folder.id)) }
        for hash in others { #expect(session.place(of: hash) == .folder(folder.id)) }
        await settle { session.undoNotice != nil }
        let notice = try #require(session.undoNotice)
        #expect(notice.text == "Moved \(chosen.count + others.count) messages to \(folder.name)")
        session.undo(notice)
        await settle { session.swipeFiling.rule(for: ada) == nil && session.swipeFiling.rule(for: elsewhere) == nil }
        #expect(session.swipeFiling.rule(for: ada) == nil)
        #expect(session.swipeFiling.rule(for: elsewhere) == nil)
        for row in chosen { #expect(session.place(of: row.id) == .inbox) }
        for hash in others { #expect(session.place(of: hash) == .inbox) }
    }

    @Test func severalFromOneSenderAskAboutThatSenderAlone() async throws {
        let (session, folder) = try await session()
        let chosen = [try row(session, "A verified sender"), try row(session, SampleAccount.Subject.read)]
        choose(session, chosen)
        session.fileSelected(in: folder.id)
        let offer = try #require(session.filingOffer)
        #expect(offer.senders.map(\.address) == [ada])
        #expect(offer.title == "Move mail from \(offer.senders[0].name) to \(folder.name)?")
        #expect(offer.onlyThese == "Just these 2")
        #expect(Set(offer.others) == Set(othersInInbox(session, from: [ada], besides: chosen)))
    }

    @Test func aSenderARuleAlreadyFilesThereIsntAskedAbout() async throws {
        let (session, folder) = try await session()
        // Ada's mail already goes to this folder.
        await session.acceptFilingOffer(
            MailSession.FilingOffer(
                senders: [.init(address: ada, name: "Ada")], folderID: folder.id, folderName: folder.name,
                fromName: "the Inbox", messages: [], others: []))
        let fromAda = try row(session, "A verified sender")
        let fromElsewhere = try row(session, "An unverified sender")

        choose(session, [fromAda, fromElsewhere])
        session.fileSelected(in: folder.id)
        let offer = try #require(session.filingOffer)
        #expect(offer.senders.map(\.address) == [elsewhere])
        // Ada's message still moves, whatever the answer.
        #expect(offer.messages.count == 2)
        session.fileOnlyThis(offer)
        #expect(session.place(of: fromAda.id) == .folder(folder.id))
        #expect(session.place(of: fromElsewhere.id) == .folder(folder.id))

        // With only Ada's mail chosen there's nobody to ask about.
        let more = try #require(session.rows.first { sender(session, $0) == ada && !$0.isSent })
        choose(session, [more])
        session.fileSelected(in: folder.id)
        #expect(session.filingOffer == nil)
        #expect(!session.isSelecting)
        #expect(session.place(of: more.id) == .folder(folder.id))
    }

    @Test func mailFilingCantFollowMovesWithoutAsking() async throws {
        let (session, folder) = try await session()
        let chosen = [
            try row(session, "A forged sender"), try row(session, "A sender the domain no longer vouches for"),
        ]
        for row in chosen { #expect(sender(session, row) == nil) }
        choose(session, chosen)
        session.fileSelected(in: folder.id)
        #expect(session.filingOffer == nil)
        for row in chosen { #expect(session.place(of: row.id) == .folder(folder.id)) }
    }

    @Test func backToTheInboxAsksOnlyAboutSendersWithARule() async throws {
        let (session, _) = try await session()
        let projects = try #require(session.folders.first { $0.name == SampleAccount.folderName })
        let store = try #require(session.swipeFiling.rules.first?.sender)
        await settle {
            session.messages.contains {
                $0.subject == SampleAccount.Subject.ruleFiled && session.place(of: $0.hash) == .folder(projects.id)
            }
        }
        session.select(.folder(projects.id))
        let chosen = [try row(session, SampleAccount.Subject.ruleFiled), try row(session, SampleAccount.Subject.filed)]
        choose(session, chosen)
        session.fileSelected(in: nil)
        let offer = try #require(session.filingOffer)
        // Ada has no rule and nothing else here, so only the ruled sender is asked about.
        #expect(offer.senders.map(\.address) == [store])
        #expect(offer.title == "Move mail from \(offer.senders[0].name) back to the Inbox?")
        #expect(offer.answer == "Always use the Inbox")
        #expect(offer.fromName == projects.name)
        await session.acceptFilingOffer(offer)
        #expect(session.swipeFiling.rule(for: store) == nil)
        for row in chosen { #expect(session.place(of: row.id) == .inbox) }
        await settle { session.undoNotice != nil }
        session.undo(try #require(session.undoNotice))
        await settle { session.swipeFiling.rule(for: store) != nil }
        #expect(session.swipeFiling.rule(for: store)?.folderID == projects.id)
        for row in chosen { #expect(session.place(of: row.id) == .folder(projects.id)) }
    }
}

/// The question's wording, for one sender or several.
@Suite struct TheFilingQuestionsWords {
    private func offer(_ names: [String], to folder: String? = "f", fromName: String? = "the Inbox", others: Int)
        -> MailSession.FilingOffer
    {
        MailSession.FilingOffer(
            senders: names.map { .init(address: "\($0.lowercased())@sample.example", name: $0) }, folderID: folder,
            folderName: folder == nil ? "the Inbox" : "Projects", fromName: fromName,
            messages: names.map { [$0] }, others: (0..<others).map { "other-\($0)" })
    }

    @Test func oneSenderReadsAsBefore() {
        let one = offer(["Ada"], others: 1)
        #expect(one.title == "Move mail from Ada to Projects?")
        #expect(one.onlyThese == "Just this one")
        #expect(
            one.summary
                == "1 other message from Ada in the Inbox will move there now, and new mail from Ada will go there automatically."
        )
        #expect(offer(["Ada"], others: 0).summary == "From now on, new mail from Ada will go there automatically.")
        #expect(
            offer(["Ada"], to: nil, fromName: "Projects", others: 2).summary
                == "2 other messages from Ada in Projects will move there now, and new mail from Ada will arrive in the Inbox again."
        )
    }

    @Test func severalSendersAreNamed() {
        #expect(offer(["Ada", "Ben"], others: 0).names == "Ada and Ben")
        #expect(offer(["Ada", "Ben", "Cy"], others: 0).names == "Ada, Ben and Cy")
        #expect(offer(["Ada", "Ben", "Cy", "Di", "Ed"], others: 0).names == "Ada, Ben and 3 others")
        let three = offer(["Ada", "Ben", "Cy"], others: 4)
        #expect(three.title == "Move mail from these 3 senders to Projects?")
        #expect(three.onlyThese == "Just these 3")
        #expect(
            three.summary
                == "4 other messages from them in the Inbox will move there now, and new mail from Ada, Ben and Cy will go there automatically."
        )
        #expect(offer(["Ada", "Ben"], to: nil, others: 0).title == "Move mail from these 2 senders back to the Inbox?")
    }

    @Test func mailFromDifferentPlacesNamesNoPlace() {
        #expect(
            offer(["Ada", "Ben"], fromName: nil, others: 1).summary
                == "1 other message from them will move there now, and new mail from Ada and Ben will go there automatically."
        )
    }
}
