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
            sender: "someone@sample.example", senderName: "Someone", folderID: folder.id, folderName: folder.name,
            fromName: "the Inbox", hashes: rows[0].hashes, others: rows[1].hashes + rows[2].hashes)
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
            sender: "someone@sample.example", senderName: "Someone", folderID: folder.id, folderName: folder.name,
            fromName: "the Inbox", hashes: row.hashes, others: [])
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

    @Test func movingSeveralToAFolderAsksNothing() async throws {
        let session = try await session()
        let folder = try #require(session.folders.first { $0.name == SampleAccount.emptyFolderName })
        let rows = Array(session.rows.filter { !$0.isSent }.prefix(2))
        session.startSelecting()
        rows.forEach(session.toggleSelected)
        #expect(session.selectionCanFile)
        session.fileSelected(in: folder.id)
        #expect(session.filingOffer == nil)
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
