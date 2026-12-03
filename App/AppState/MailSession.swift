import DMCNKit
import Foundation
import Observation

/// One signed-in account: its mail, its stores and what's on screen. Anything awaited here
/// checks `isClosed` before it lands, so a sign-out can't leave its mail behind.
@MainActor
@Observable
final class MailSession {
    enum Section: Equatable {
        case mail, contacts, settings
    }

    enum ContactSave {
        case saved, noIdentity
    }

    let services: SessionServices
    /// The account's devices. Nil where there's no server to keep a list: the sample account.
    let devices: DevicesModel?
    var address: String { services.keys.address }
    var host: String { services.host }

    // What's on screen.
    var section = Section.mail
    private(set) var folder = MailFolder.inbox
    private var searchFrom = MailFolder.inbox
    var query = "" {
        didSet { queryChanged() }
    }
    private(set) var openMessage: ReaderModel?
    var composing: ComposeModel?
    var errorMessage: String?

    // What the account holds.
    private(set) var messages: [MailPreview] = []
    private(set) var sent: [MailPreview] = []
    private(set) var flags: [String: FlagRecord] = [:]
    private(set) var labels: [LabelDef] = []
    private(set) var folders: [FolderDef] = []
    private(set) var allContacts: [ContactRecord] = []
    private(set) var filter: FilterList?
    private(set) var settings = AppSettings()
    private(set) var drafts: [DraftSummary] = []
    private(set) var storageIsLocalOnly = false
    private(set) var storageUsage: StorageUsage?

    // What's answered so far.
    private(set) var isLoading = false
    private(set) var loadFailed = false
    /// The last load was refused because the mailbox has devices and this isn't one of them.
    private var shutOut = false
    /// This device's own key couldn't be read when the account was opened, so nothing it sends
    /// carries a device proof.
    private let deviceKeyUnreadable: Bool
    private var mailLoaded = false
    private var sentLoaded = false
    private var flagsReady = false
    private var labelsReady = false
    private var filterReady = false
    private var settingsLoaded = false
    private var draftsLoaded = false
    private var isClosed = false
    private var purging: Set<String> = []
    /// Flag changes not yet saved, per message. See `setFlag`.
    private var flagQueues: [String: FlagQueue] = [:]
    /// Where this device keeps its own choices for the account, such as `startFolderID`.
    private let preferences: UserDefaults?
    /// The folder the account opens on, on this device: nil is the Inbox (#10).
    private(set) var startFolderID: String?
    private var startFolderApplied = false

    /// Directory keys by lowercased address, for the shield on each row.
    private var directoryKeys: [String: String?] = [:]
    private var hits: SearchHits?
    private var progress: SearchProgress?

    // The current view of the mail, rebuilt whenever anything it reads changes.
    private(set) var view: MailFolderView
    private(set) var unreadCount = 0
    /// Unread mail in each folder, by folder id.
    private(set) var folderUnread: [String: Int] = [:]
    private(set) var hasDeleted = false

    var rows: [MailRow] { view.rows }
    var isSorting: Bool { view.isSorting }
    var folderTitle: String { view.folderTitle }
    var emptyText: String { view.emptyText }
    var emptyIcon: EmptyIcon { view.emptyIcon }
    var rowCountText: String? { view.rowCountText }
    var deletedNote: String { view.deletedNote }
    var searchProgressNote: String? { view.searchProgressNote }
    var listError: String? {
        guard loadFailed, !needsApproval else { return nil }
        // A mailbox that refuses this device will refuse it again, so "try again" would be wrong.
        guard shutOut else { return "Couldn't load your mail. Pull down to try again." }
        return "This device couldn't read its own key, so the server doesn't recognise it. "
            + "Close the app and open it again."
    }
    /// The mailbox has devices and this isn't one of them. The way on is approval from one that
    /// is, which the list offers in place of an error.
    var needsApproval: Bool { loadFailed && shutOut && !deviceKeyUnreadable }
    var isLocked: Bool { loadFailed && messages.isEmpty }
    /// The mailbox is being fetched and there is nothing to show yet: a newly opened account,
    /// or one just switched to. With rows on screen, a refresh needs no sign of its own.
    var showsLoading: Bool { isLoading && rows.isEmpty }
    var isReading: Bool { openMessage != nil }
    var hasSearch: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    var trashDays: Int { settings.keepDays }
    /// Worked out from this device's keys, never asked of the server: reading it to someone is how
    /// they catch a server handing out the wrong key, so the server can't be what supplies it.
    var fingerprintGrouped: String {
        let fingerprint = services.keys.fingerprint
        return stride(from: 0, to: fingerprint.count, by: 4).map { start in
            let from = fingerprint.index(fingerprint.startIndex, offsetBy: start)
            return String(fingerprint[from...].prefix(4))
        }.joined(separator: "·")
    }
    var blockedSenders: [String] { filter?.senders ?? [] }

    init(
        services: SessionServices, deviceKeyUnreadable: Bool = false, devices: DevicesModel? = nil,
        preferences: UserDefaults? = nil
    ) {
        self.services = services
        self.devices = devices
        self.deviceKeyUnreadable = deviceKeyUnreadable
        self.preferences = preferences
        startFolderID = preferences?.string(forKey: Self.startFolderKey(services.keys.address))
        view = MailFolderView(
            MailFolderInput(
                folder: .inbox, messages: [], sent: [], flags: [:], labels: [], folders: [], contacts: [], filter: nil,
                address: services.keys.address, flagsReady: false, labelsReady: false, filterReady: false,
                mailLoaded: false, sentLoaded: false))
    }

    // MARK: Loading

    func refresh() async {
        guard !isClosed, !isLoading else { return }
        isLoading = true
        defer { if !isClosed { isLoading = false } }
        let services = services
        async let mail = Self.outcome { try await services.inbox.allPreviews() }
        async let sentList = Self.attempt { try await services.sent.list() }
        async let flagList = Self.attempt { try await services.flags.list() }
        async let draftList = Self.attempt { try await services.drafts.list() }
        async let usage = Self.attempt { try await services.storage.stat() }
        async let contacts = services.contacts.refresh()
        await services.labels.refresh()
        await services.filter.refresh()
        await services.settings.refresh()
        let doc = await services.labels.doc
        let block = await services.filter.filter
        let settings = await services.settings.settings
        let (mailOutcome, sentResult, flagResult, draftResult) = await (mail, sentList, flagList, draftList)
        let mailResult = try? mailOutcome.get()
        let (usageResult, contactList) = await (usage, contacts)
        let localOnly = await services.isLocalOnly()
        guard !isClosed else { return }

        if let mailResult {
            messages = mailResult
            mailLoaded = true
        }
        loadFailed = mailResult == nil
        if case .failure(let error) = mailOutcome {
            shutOut = (error as? APIError)?.isDeviceNotEnrolled ?? false
        } else {
            shutOut = false
        }
        if let sentResult {
            sent = sentResult.map(MailPreview.init(sent:))
            sentLoaded = true
        }
        if let flagResult {
            // A listing read before a write landed doesn't know it: the newer record wins, and a
            // change still being saved stays on screen.
            var next = flagResult
            for (hash, local) in flags where local.updatedAt > (next[hash]?.updatedAt ?? .min) {
                next[hash] = local
            }
            for (hash, queue) in flagQueues { next[hash] = queue.shown }
            flags = next
            flagsReady = true
        }
        if let draftResult {
            drafts = draftResult
            draftsLoaded = true
        }
        labels = doc.labels
        folders = doc.folders
        labelsReady = true
        filter = block
        filterReady = true
        self.settings = settings
        settingsLoaded = true
        allContacts = contactList
        storageUsage = usageResult
        storageIsLocalOnly = localOnly
        rebuild()
        openStartFolder()
        applyFilingRules()
        await resolveKinds()
        await sweepTrash()
        await updateSearch()
        await devices?.mailChanged(messages)
    }

    /// How often an open mailbox is looked at again, until there's push. Longer than the web's ten
    /// seconds: a refresh here reads everything the session holds, on a phone's battery and data.
    static let refreshInterval = Duration.seconds(30)

    /// Refreshes every `interval` for as long as the calling task runs: the screen showing the mail
    /// starts it, and its ending stops it (#29).
    func keepFresh(every interval: Duration = refreshInterval) async {
        while !isClosed {
            do { try await Task.sleep(for: interval) } catch { return }
            guard !isClosed else { return }
            await refresh()
        }
    }

    // MARK: Where the account opens

    private static func startFolderKey(_ address: String) -> String { "startFolder." + address.lowercased() }

    /// Where the account opens on this device: a folder's id, or nil for the Inbox. A folder that's
    /// later deleted opens the Inbox.
    func setStartFolder(_ id: String?) {
        startFolderID = id
        let key = Self.startFolderKey(address)
        if let id { preferences?.set(id, forKey: key) } else { preferences?.removeObject(forKey: key) }
    }

    /// Once, when the folders are first known: only if nothing else was chosen meanwhile.
    private func openStartFolder() {
        guard !startFolderApplied, labelsReady else { return }
        startFolderApplied = true
        guard let id = startFolderID, folders.contains(where: { $0.id == id }), folder == .inbox,
            section == .mail, openMessage == nil, !hasSearch
        else { return }
        folder = .folder(id)
        rebuild()
    }

    private nonisolated static func attempt<T: Sendable>(_ work: @Sendable () async throws -> T) async -> T? {
        try? await work()
    }

    /// Like `attempt`, for the one load whose reason for failing is shown.
    private nonisolated static func outcome<T: Sendable>(
        _ work: @Sendable () async throws -> T
    ) async -> Result<T, any Error> {
        do { return .success(try await work()) } catch { return .failure(error) }
    }

    private func rebuild() {
        let keys = directoryKeys
        let contacts = allContacts
        view = MailFolderView(
            MailFolderInput(
                folder: folder, messages: messages, sent: sent, flags: flags, labels: labels, folders: folders,
                contacts: contacts, filter: filter, address: address,
                query: MailSearch.parseQuery(folder == .search ? query : ""), hits: hits, progress: progress,
                kind: { address, messageKey in
                    let local = SenderKind.of(
                        contact: contacts.first { $0.address.lowercased() == address.lowercased() })
                    if local != .unknown { return local }
                    guard let known = keys[address.lowercased()] else { return .unknown }
                    return SenderKind.fromDirectory(key: known, messageKeyHex: messageKey)
                },
                flagsReady: flagsReady, labelsReady: labelsReady, filterReady: filterReady, mailLoaded: mailLoaded,
                sentLoaded: sentLoaded, control: Pairing.controlSubjects, keepDays: trashDays, locked: isLocked,
                listFailed: loadFailed))
        // The Inbox's own unread mail: what rules or the owner filed into a folder no longer counts.
        // The web still counts it (docs/PARITY-WITH-WEB.md).
        unreadCount =
            flagsReady && filterReady
            ? MailView.countUnread(
                messages, address: address, flags: flags, filter: filter, control: Pairing.controlSubjects,
                filedIn: Set(folders.map(\.id))) : 0
        folderUnread =
            flagsReady && filterReady && labelsReady ? MailView.unreadByFolder(messages, placeContext) : [:]
        hasDeleted = MailView.hasDeleted(
            flagsReady: flagsReady, filterReady: filterReady, mailLoaded: mailLoaded, sentLoaded: sentLoaded,
            messages: messages, sent: sent, address: address, flags: flags, filter: filter,
            control: Pairing.controlSubjects)
        if !selection.isEmpty { selection.formIntersection(view.rows.map(\.id)) }
        let deletedKnown = flagsReady && filterReady && mailLoaded && sentLoaded
        let next = MailView.folderAfterRailChange(
            folder, draftsLoaded: draftsLoaded, draftCount: drafts.count, deletedKnown: deletedKnown,
            hasDeleted: hasDeleted)
        if next != folder {
            folder = next
            rebuild()
        }
    }

    /// Asks the directory about each sender the contacts can't speak for, a few at a time.
    private func resolveKinds() async {
        let wanted = Set((messages.map(\.senderAddress) + sent.flatMap(MailView.recipientsOf)).map { $0.lowercased() })
            .subtracting(directoryKeys.keys)
        let directory = services.directory
        for batch in Array(wanted).chunked(into: 8) {
            guard !isClosed else { return }
            let answers = await withTaskGroup(of: (String, String?).self) { group in
                for address in batch {
                    group.addTask { (address, SenderKind.directoryKey(try? await directory(address))) }
                }
                var found: [(String, String?)] = []
                for await answer in group { found.append(answer) }
                return found
            }
            guard !isClosed else { return }
            for (address, key) in answers { directoryKeys[address] = .some(key) }
            rebuild()
        }
    }

    // MARK: Moving around

    func select(_ next: MailFolder) {
        section = .mail
        openMessage = nil
        stopSelecting()
        folder = next == .search && !hasSearch ? .inbox : next
        rebuild()
    }

    private func queryChanged() {
        stopSelecting()
        if hasSearch, folder != .search {
            searchFrom = folder
            folder = .search
            openMessage = nil
        } else if !hasSearch, folder == .search {
            folder = searchFrom
        }
        rebuild()
        Task { await lookUpQuery() }
    }

    private func updateSearch() async {
        guard let search = services.search, filterReady else { return }
        await search.update(
            messages: messages, sent: sent, filter: filter, address: address, control: Pairing.controlSubjects,
            complete: mailLoaded && sentLoaded)
        await search.kick()
    }

    private func lookUpQuery() async {
        guard let search = services.search else { return }
        let asked = query
        let found = await search.lookup(MailSearch.parseQuery(asked))
        let reached = await search.progress()
        guard !isClosed, asked == query else { return }
        hits = found
        progress = reached
        rebuild()
    }

    func open(_ row: MailRow) {
        guard let message = (messages + sent).first(where: { $0.hash == row.id }) else { return }
        // Already read is left alone: every open would otherwise write the record again.
        if !SentStore.isSentHash(message.hash), MailView.isReceivedForMe(message, address: address),
            flags[message.hash]?.read != true
        {
            setFlag(message.hash, FlagDelta(read: .set(true)))
        }
        openMessage = ReaderModel(session: self, message: message, sentView: row.isSent)
    }

    func closeMessage() {
        openMessage = nil
    }

    // MARK: Flags

    func flag(_ hash: String) -> FlagRecord? { flags[hash] }

    /// One message's flag changes that aren't saved yet, in the order they were made.
    private struct FlagQueue {
        /// The record as last saved (or listed) before these changes.
        var saved: FlagRecord?
        var pending: [(id: UUID, delta: FlagDelta)] = []
        /// The last write queued, which the next one waits for.
        var tail: Task<Bool, Never>?

        var shown: FlagRecord? {
            pending.isEmpty ? saved : pending.reduce(saved) { FlagStore.merged($0, $1.delta) }
        }
    }

    /// Applies at once and writes behind it, so the list answers the tap. A refused write is said
    /// out loud: on a Sent row the relay refuses every flag, and silently undoing that is how the
    /// web client's Delete came to do nothing there.
    ///
    /// Changes to one message are written one at a time, each on top of the record the last one
    /// saved, so quick changes don't overwrite each other (#13). A refused change comes off the
    /// screen; the ones after it stay. The task answers whether this change was saved.
    @discardableResult
    func setFlag(_ hash: String, _ delta: FlagDelta) -> Task<Bool, Never> {
        let id = UUID()
        var queue = flagQueues[hash] ?? FlagQueue(saved: flags[hash])
        queue.pending.append((id, delta))
        let previous = queue.tail
        let store = services.flags
        let write = Task { () -> Bool in
            _ = await previous?.value
            guard !isClosed, let current = flagQueues[hash] else { return false }
            do {
                let record = try await store.apply(hash, current: current.saved, delta: delta)
                flagWritten(hash, id, saved: record)
                return true
            } catch {
                flagWritten(hash, id, saved: nil)
                if !isClosed { errorMessage = "Couldn't save that change. \(error.localizedDescription)" }
                return false
            }
        }
        queue.tail = write
        flagQueues[hash] = queue
        flags[hash] = queue.shown
        rebuild()
        return write
    }

    /// One queued change is done: saved as `saved`, or refused when that's nil.
    private func flagWritten(_ hash: String, _ id: UUID, saved: FlagRecord?) {
        guard !isClosed, var queue = flagQueues[hash] else { return }
        queue.pending.removeAll { $0.id == id }
        if let saved { queue.saved = saved }
        flagQueues[hash] = queue.pending.isEmpty ? nil : queue
        flags[hash] = queue.shown
        rebuild()
    }

    func toggleStar(_ hash: String) {
        setFlag(hash, FlagDelta(starred: .set(!(flags[hash]?.starred ?? false))))
    }

    func trash(_ hash: String) {
        setFlag(hash, FlagDelta(trashedAt: .set(systemClock())))
    }

    func restore(_ row: MailRow) {
        row.hashes.forEach(restore)
    }

    func restore(_ hash: String) {
        setFlag(hash, FlagDelta(trashedAt: .clear))
    }

    func deleteForever(_ row: MailRow) {
        Task { for hash in row.hashes { await deleteForever(hash) } }
    }

    func deleteForever(_ hash: String) async {
        do {
            if SentStore.isSentHash(hash), let message = sent.first(where: { $0.hash == hash }) {
                try await services.sent.delete(messageID: message.messageID)
            } else {
                try await services.deleteMessage(hash)
            }
            await services.flags.remove(hash)
            guard !isClosed else { return }
            messages.removeAll { $0.hash == hash }
            sent.removeAll { $0.hash == hash }
            flags[hash] = nil
            flagQueues[hash] = nil
            rebuild()
        } catch {
            guard !isClosed else { return }
            errorMessage = "Couldn't delete that message. \(error.localizedDescription)"
        }
    }

    /// Deleted mail whose time is up goes for good while the app is open.
    private func sweepTrash() async {
        let due = MailView.trashDue(
            state: TrashSweepState(
                flagsReady: flagsReady, mailLoaded: mailLoaded, sentLoaded: sentLoaded, settingsLoaded: settingsLoaded,
                accessOK: !loadFailed),
            flags: flags, days: trashDays, messages: messages, sent: sent, now: systemClock(), inFlight: purging)
        for item in due {
            purging.insert(item.hash)
            await deleteForever(item.hash)
            purging.remove(item.hash)
        }
    }

    // MARK: Filing

    /// What filing works on: a swiped row, or the open message. Every copy of the message moves.
    struct FilingTarget: Identifiable {
        let id: String
        let hashes: [String]

        init(_ row: MailRow) {
            id = row.id
            hashes = row.hashes
        }

        init(hash: String) {
            id = hash
            hashes = [hash]
        }
    }

    /// Filing asks first, unless the owner turned the question off: these messages alone, or their
    /// senders' mail now and from now on. Nothing moves until the owner answers. One message asks
    /// about its sender; several moved together ask once about all of theirs.
    struct FilingOffer: Identifiable, Equatable {
        struct Sender: Equatable, Sendable {
            let address: String
            let name: String
        }

        let id = UUID()
        /// Who the question is about, in the order their mail was chosen. Never empty.
        let senders: [Sender]
        /// Nil is back to the Inbox, which ends the senders' rules: the Inbox is where unsorted mail
        /// lands anyway.
        let folderID: String?
        let folderName: String
        /// Where the messages are now ("the Inbox", or a folder's name): the senders' other mail
        /// comes only from there. Nil when the chosen messages are in different places.
        let fromName: String?
        /// The messages being moved, each with every copy. They move whatever the answer, a
        /// sender's that nobody needed asking about included.
        let messages: [[String]]
        /// The senders' other mail that moves too if the owner says always.
        let others: [String]

        var toInbox: Bool { folderID == nil }

        var title: String {
            let who = senders.count == 1 ? senders[0].name : "these \(senders.count) senders"
            return toInbox ? "Move mail from \(who) back to the Inbox?" : "Move mail from \(who) to \(folderName)?"
        }

        var answer: String { toInbox ? "Always use the Inbox" : "Always move to \(folderName)" }

        /// The answer that moves only what was chosen.
        var onlyThese: String { messages.count == 1 ? "Just this one" : "Just these \(messages.count)" }

        var summary: String {
            let later =
                toInbox
                ? "new mail from \(names) will arrive in the Inbox again."
                : "new mail from \(names) will go there automatically."
            let from = senders.count == 1 ? "from \(senders[0].name)" : "from them"
            let there = fromName.map { "\(from) in \($0)" } ?? from
            switch others.count {
            case 0: return "From now on, \(later)"
            case 1: return "1 other message \(there) will move there now, and \(later)"
            default: return "\(others.count) other messages \(there) will move there now, and \(later)"
            }
        }

        /// "Ada", "Ada and Ben", "Ada, Ben and Cy", and past three, "Ada, Ben and 2 others".
        var names: String {
            let all = senders.map(\.name)
            switch all.count {
            case 0: return ""
            case 1: return all[0]
            case 2, 3: return all.dropLast().joined(separator: ", ") + " and " + all[all.count - 1]
            default: return all.prefix(2).joined(separator: ", ") + " and \(all.count - 2) others"
            }
        }
    }

    private(set) var filingOffer: FilingOffer?

    var swipeFiling: SwipeFiling { settings.swipeFiling }

    /// A right swipe files where mail is waiting to be sorted: the Inbox and the folders.
    func canFile(_ row: MailRow) -> Bool {
        guard !row.isSent, !row.inDeleted else { return false }
        switch folder {
        case .inbox, .folder: return true
        default: return false
        }
    }

    /// Labels go on any received mail that isn't in Deleted: the relay refuses flags on Sent rows.
    func canLabel(_ row: MailRow) -> Bool { !row.isSent && !row.inDeleted }

    /// For the menu, beside the folder's name (#11).
    func unreadCount(in folderID: String) -> Int { folderUnread[folderID] ?? 0 }

    func folderName(_ id: String) -> String {
        folders.first { $0.id == id }?.name ?? "a folder"
    }

    private var placeContext: PlaceContext {
        PlaceContext(
            address: address, flags: flags, filter: filter, control: Pairing.controlSubjects,
            knownFolderIDs: Set(folders.map(\.id)))
    }

    /// Where a message lives now, for the open message's folder button.
    func place(of hash: String) -> MailPlace? {
        guard let message = (messages + sent).first(where: { $0.hash == hash }) else { return nil }
        return MailView.placeOf(message, placeContext)
    }

    func placeName(_ place: MailPlace) -> String {
        switch place {
        case .inbox: "Inbox"
        case .archive: "Archive"
        case .sent: "Sent"
        case .deleted: "Deleted"
        case .folder(let id): folderName(id)
        }
    }

    /// The folder picker's choices for a message: every folder but the one it's in, and the Inbox
    /// unless it's already there (from Archive, the Inbox brings it back).
    func filingChoices(for target: FilingTarget) -> (includeInbox: Bool, folders: [FolderDef]) {
        let here = place(of: target.id)
        return (here != .inbox, folders.filter { MailPlace.folder($0.id) != here })
    }

    func file(_ row: MailRow, in folderID: String?) {
        file(FilingTarget(row), in: folderID)
    }

    /// Files a message in a folder, or back in the Inbox with nil. Asks first whether the rest of
    /// the sender's mail should follow, and moves nothing until answered (`filingQuestion`).
    func file(_ target: FilingTarget, in folderID: String?) {
        guard let offer = filingQuestion([target], in: folderID) else {
            return moveWithUndo([target.hashes], to: folderID)
        }
        filingOffer = offer
    }

    /// The question filing these messages asks, or nil to move them straight away: the owner turned
    /// it off, or there's nobody to ask about. A sender is asked about unless filing can't follow
    /// them, a rule already files them there, or, for the Inbox, they have no rule and no other mail
    /// would come back with them.
    private func filingQuestion(_ targets: [FilingTarget], in folderID: String?) -> FilingOffer? {
        guard swipeFiling.asksAboutSender else { return nil }
        let moving = Set(targets.flatMap(\.hashes))
        let byHash = Dictionary(messages.map { ($0.hash, $0) }, uniquingKeysWith: { first, _ in first })
        // Each sender's chosen messages, senders in the order their mail was chosen.
        var order: [String] = []
        var chosen: [String: [MailPreview]] = [:]
        for target in targets {
            guard let message = byHash[target.id], let sender = MailView.filingSender(message) else { continue }
            if chosen[sender] == nil { order.append(sender) }
            chosen[sender, default: []].append(message)
        }
        var senders: [FilingOffer.Sender] = []
        var others: [String] = []
        var places: [MailPlace] = []
        for sender in order {
            let theirs = chosen[sender] ?? []
            // The sender's other mail depends only on where theirs is now: once per place.
            var seenPlaces: [MailPlace?] = []
            var more: [String] = []
            for message in theirs {
                let place = MailView.placeOf(message, placeContext)
                guard !seenPlaces.contains(place) else { continue }
                seenPlaces.append(place)
                for hash in MailView.sameSenderMail(as: message, into: folderID, among: messages, placeContext)
                where !moving.contains(hash) && !more.contains(hash) {
                    more.append(hash)
                }
            }
            let rule = swipeFiling.rule(for: sender)
            if let folderID, rule?.folderID == folderID { continue }
            if folderID == nil, rule == nil, more.isEmpty { continue }
            senders.append(FilingOffer.Sender(address: sender, name: name(for: sender)))
            others += more
            for case let place? in seenPlaces where !places.contains(place) { places.append(place) }
        }
        guard !senders.isEmpty else { return nil }
        let fromName: String? =
            switch places.count {
            case 0: "the Inbox"
            case 1: places[0] == .inbox ? "the Inbox" : placeName(places[0])
            default: nil
            }
        return FilingOffer(
            senders: senders, folderID: folderID, folderName: folderID.map(folderName) ?? "the Inbox",
            fromName: fromName, messages: targets.map(\.hashes), others: others)
    }

    /// A folder made from the picker, with the message filed in it straight after.
    func createFolder(name: String, andFile target: FilingTarget) async {
        if let id = await createFolder(name: name) { file(target, in: id) }
    }

    /// Always: the chosen messages and their senders' other mail move now, and from here on the
    /// senders' new mail is filed there by a rule, or, for the Inbox, simply isn't filed any more.
    /// Takes the offer it answers, because the dialog closing clears `filingOffer` before this runs.
    func acceptFilingOffer(_ offer: FilingOffer) async {
        if filingOffer == offer { filingOffer = nil }
        // An offer while choosing came from the choice: answered, the choosing is done.
        if isSelecting { stopSelecting() }
        let before = offer.senders.map {
            UndoNotice.RuleUndo(sender: $0.address, before: swipeFiling.rule(for: $0.address))
        }
        moveWithUndo(offer.messages + offer.others.map { [$0] }, to: offer.folderID, rules: before)
        let (senders, folderID, now) = (offer.senders.map(\.address), offer.folderID, Date())
        _ = await change { edit in
            for sender in senders {
                if let folderID {
                    edit.swipeFiling.setRule(sender: sender, folderID: folderID, now: now)
                } else {
                    edit.swipeFiling.removeRule(sender: sender)
                }
            }
        }
    }

    /// Just this one, or just these: what was chosen moves, nothing else does, and no rule is made.
    func fileOnlyThis(_ offer: FilingOffer) {
        if filingOffer == offer { filingOffer = nil }
        if isSelecting { stopSelecting() }
        moveWithUndo(offer.messages, to: offer.folderID)
    }

    /// Cancel, or the question went away: nothing moves, and anything chosen stays chosen.
    func dismissFilingOffer() {
        filingOffer = nil
    }

    /// Moves by hand, with Undo: each message goes back to where it was, Archive included.
    /// `messages` holds each message's copies; the banner counts messages, not copies. `rules` are
    /// the senders' rules before an "always", which Undo puts back.
    private func moveWithUndo(_ messages: [[String]], to folderID: String?, rules: [UndoNotice.RuleUndo] = []) {
        let delta = MailView.filingDelta(to: folderID)
        let place = folderID.map(folderName) ?? "the Inbox"
        changeWithUndo(
            messages, delta: delta,
            restore: { flag in
                FlagDelta(
                    archived: flag?.archived.map { .set($0) } ?? .clear,
                    folderId: flag?.folderId.map { .set($0) } ?? .clear)
            },
            rules: rules, text: { $0 > 1 ? "Moved \($0) messages to \(place)" : "Moved to \(place)" })
    }

    // MARK: Selecting (#9)

    /// Choosing several messages to act on together. The ids are rows of the current list; one
    /// that leaves the list leaves the selection too.
    private(set) var isSelecting = false
    private(set) var selection: Set<String> = []

    func startSelecting() {
        isSelecting = true
        selection = []
    }

    func stopSelecting() {
        isSelecting = false
        selection = []
    }

    func toggleSelected(_ row: MailRow) {
        if selection.remove(row.id) == nil { selection.insert(row.id) }
    }

    func isSelected(_ row: MailRow) -> Bool { selection.contains(row.id) }

    var allSelected: Bool { !rows.isEmpty && selection.count == rows.count }

    /// Select all, or with everything selected, nothing.
    func toggleSelectAll() {
        selection = allSelected ? [] : Set(rows.map(\.id))
    }

    var selectionTitle: String {
        selection.isEmpty ? "Select messages" : "\(selection.count) selected"
    }

    private var selectedRows: [MailRow] { rows.filter { selection.contains($0.id) } }

    /// What the bar offers depends on what's chosen: Sent rows take no flags, and Deleted has its
    /// own pair of actions.
    var selectionInDeleted: Bool { !selectedRows.isEmpty && selectedRows.allSatisfy(\.inDeleted) }
    var selectionCanFile: Bool { !selectedRows.isEmpty && selectedRows.allSatisfy { !$0.isSent && !$0.inDeleted } }
    var selectionCanLabel: Bool { selectionCanFile }
    /// Not Sent: the relay refuses its flags, so Delete there can only fail.
    var selectionCanTrash: Bool { !selectedRows.isEmpty && selectedRows.allSatisfy { !$0.inDeleted && !$0.isSent } }
    /// Choosing is offered where something can be done with what's chosen: not in Sent or Drafts.
    var canSelect: Bool { !rows.isEmpty && folder != .sent && folder != .drafts }
    /// Mark read while anything chosen is unread; once all of it is read, mark unread.
    var selectionHasUnread: Bool { selectedRows.contains(where: \.isUnread) }
    var selectionAllArchived: Bool { !selectedRows.isEmpty && selectedRows.allSatisfy(\.inArchive) }

    func markSelected(read: Bool) {
        for row in selectedRows where !row.isSent {
            for hash in row.hashes where (flags[hash]?.read ?? false) != read {
                setFlag(hash, FlagDelta(read: .set(read)))
            }
        }
        stopSelecting()
    }

    /// Archives what's chosen, or with all of it already archived, brings it back. One Undo for all.
    func archiveSelected() {
        let rows = selectedRows.filter { !$0.isSent && !$0.inDeleted }
        let archived = !rows.allSatisfy(\.inArchive)
        changeWithUndo(
            rows.map(\.hashes), delta: FlagDelta(archived: .set(archived)),
            restore: { FlagDelta(archived: $0?.archived.map { .set($0) } ?? .clear) },
            text: { count in
                let what = count > 1 ? "\(count) messages" : "1 message"
                return archived ? "Archived \(what)" : "Moved \(what) out of Archive"
            })
        stopSelecting()
    }

    func trashSelected() {
        let rows = selectedRows.filter { !$0.inDeleted && !$0.isSent }
        changeWithUndo(
            rows.map(\.hashes), delta: FlagDelta(trashedAt: .set(systemClock())),
            restore: { FlagDelta(trashedAt: $0?.trashedAt.map { .set($0) } ?? .clear) },
            text: { $0 > 1 ? "Moved \($0) messages to Deleted" : "Moved to Deleted" })
        stopSelecting()
    }

    func restoreSelected() {
        selectedRows.filter(\.inDeleted).forEach(restore)
        stopSelecting()
    }

    /// Moves what's chosen. Asks first about the senders, once for all of them, as filing one
    /// message does, unless the owner turned the question off in Settings. The choice stays until
    /// the question is answered, so Cancel leaves it as it was.
    func fileSelected(in folderID: String?) {
        let targets = selectedRows.filter { !$0.isSent && !$0.inDeleted }.map(FilingTarget.init)
        if let offer = filingQuestion(targets, in: folderID) {
            filingOffer = offer
            return
        }
        moveWithUndo(targets.map(\.hashes), to: folderID)
        stopSelecting()
    }

    /// Whether every chosen message has the label, for a tick beside it.
    func selectionHasLabel(_ id: String) -> Bool {
        let rows = selectedRows
        return !rows.isEmpty && rows.allSatisfy { (flags[$0.id]?.labelIds ?? []).contains(id) }
    }

    /// Puts the label on everything chosen, or with all of it labelled, takes it off. Each message
    /// keeps its other labels.
    func toggleLabelOnSelected(_ id: String) {
        let remove = selectionHasLabel(id)
        for row in selectedRows where !row.isSent && !row.inDeleted {
            let current = flags[row.id]?.labelIds ?? []
            let next = remove ? current.filter { $0 != id } : current.contains(id) ? current : current + [id]
            guard next != current else { continue }
            for hash in row.hashes { setFlag(hash, FlagDelta(labelIds: .set(next))) }
        }
    }

    // MARK: Labels

    func labelIDs(of target: FilingTarget) -> [String] { flags[target.id]?.labelIds ?? [] }

    /// Puts the label on every copy of the message, or takes it off.
    func toggleLabel(_ id: String, on target: FilingTarget) {
        let current = labelIDs(of: target)
        let next = current.contains(id) ? current.filter { $0 != id } : current + [id]
        for hash in target.hashes { setFlag(hash, FlagDelta(labelIds: .set(next))) }
    }

    /// A label made from the picker, put on the message straight after.
    func createLabel(name: String, color: String, andApply target: FilingTarget) async {
        if let id = await createLabel(name: name, color: color) { toggleLabel(id, on: target) }
    }

    // MARK: Undo

    /// Deleting or archiving says so for a few seconds, with a way back: a full swipe is easy to do
    /// by accident. `restore` puts each message's changed mark back as it was.
    struct UndoNotice: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let restore: [String: FlagDelta]
        /// Filing with "always" also changed the senders' rules; Undo puts them back.
        var rules: [RuleUndo] = []

        /// A sender's rule as it was before: nil when they had none.
        struct RuleUndo: Sendable {
            let sender: String
            let before: FilingRule?
        }

        static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    }

    private(set) var undoNotice: UndoNotice?

    /// Moves to Deleted, with Undo.
    func trash(_ row: MailRow) {
        trashWithUndo(row.hashes)
    }

    func trashWithUndo(_ hashes: [String]) {
        changeWithUndo(
            [hashes], delta: FlagDelta(trashedAt: .set(systemClock())),
            restore: { FlagDelta(trashedAt: $0?.trashedAt.map { .set($0) } ?? .clear) },
            text: { _ in "Moved to Deleted" })
    }

    /// Archives, or brings back from Archive, with Undo.
    func toggleArchive(_ row: MailRow) {
        setArchived(!(flags[row.id]?.archived ?? false), row.hashes)
    }

    func setArchived(_ archived: Bool, _ hashes: [String]) {
        changeWithUndo(
            [hashes], delta: FlagDelta(archived: .set(archived)),
            restore: { FlagDelta(archived: $0?.archived.map { .set($0) } ?? .clear) },
            text: { _ in archived ? "Archived" : "Moved out of Archive" })
    }

    /// Makes one change to every copy of each message, then offers Undo once it's saved. The banner
    /// names only what moved: one that says a message moved when the relay refused it (a Sent row,
    /// or no connection) would be wrong, and its Undo would undo nothing (#14). A copy listed twice
    /// is changed once (#18).
    private func changeWithUndo(
        _ messages: [[String]], delta: FlagDelta, restore: (FlagRecord?) -> FlagDelta,
        rules: [UndoNotice.RuleUndo] = [], text: @escaping (Int) -> String
    ) {
        var seen = Set<String>()
        let messages = messages.map { $0.filter { seen.insert($0).inserted } }.filter { !$0.isEmpty }
        let before = Dictionary(
            messages.joined().map { ($0, restore(flags[$0])) }, uniquingKeysWith: { first, _ in first })
        let writes = messages.joined().map { ($0, setFlag($0, delta)) }
        Task {
            var saved = Set<String>()
            for (hash, write) in writes where await write.value { saved.insert(hash) }
            guard !isClosed else { return }
            let moved = messages.filter { $0.contains(where: saved.contains) }
            guard !moved.isEmpty else { return }
            undoNotice = UndoNotice(
                text: text(moved.count), restore: before.filter { saved.contains($0.key) }, rules: rules)
        }
    }

    func undo(_ notice: UndoNotice) {
        if undoNotice == notice { undoNotice = nil }
        for (hash, delta) in notice.restore { setFlag(hash, delta) }
        let rules = notice.rules
        if !rules.isEmpty {
            Task {
                _ = await change { edit in
                    for rule in rules { edit.swipeFiling.restoreRule(rule.before, sender: rule.sender) }
                }
            }
        }
    }

    /// Its time ran out, or another took its place.
    func dismissUndo(_ notice: UndoNotice) {
        if undoNotice == notice { undoNotice = nil }
    }

    /// Ordinary email in a folder from someone who isn't a contact: filed by its address alone,
    /// which nothing checked, so the row says so.
    ///
    /// DEV NOTE (low priority, first pass): this marks every such row in a folder, whether a rule or
    /// the owner filed it, and a contact's mail never. A better mark would read the bridge's
    /// SPF/DKIM/DMARC verdict (`BridgeAttestation`, in the encrypted body) and warn only when the
    /// checks failed or are missing. See the dev note on `MailView.filingSender`.
    func filedByAddressOnly(_ row: MailRow) -> Bool {
        guard case .folder = folder else { return false }
        return row.kind == .legacy && row.isNewSender
    }

    /// Files new mail the rules cover. Only once every source has answered: with flags missing,
    /// mail the owner already moved back would look untouched.
    private func applyFilingRules() {
        guard flagsReady, labelsReady, filterReady, mailLoaded, settingsLoaded else { return }
        for item in MailView.autoFiling(messages, rules: swipeFiling.rules, placeContext) {
            setFlag(item.hash, MailView.filingDelta(to: item.folderID))
        }
    }

    func setAsksAboutSender(_ on: Bool) async {
        _ = await change { $0.swipeFiling.asksAboutSender = on }
    }

    func setFullSwipeArchives(_ on: Bool) async {
        _ = await change { $0.swipeFiling.fullSwipeArchives = on }
    }

    /// One folder's sender rules, senders by address, for the screen that lists them. Nil is the
    /// rules whose folder was deleted.
    func filingRules(in folderID: String?) -> [FilingRule] {
        guard let folderID else {
            return swipeFiling.rulesByFolder(folders).first { $0.folder == nil }?.rules ?? []
        }
        return swipeFiling.rules.filter { $0.folderID == folderID }.sorted { $0.sender < $1.sender }
    }

    /// That screen's title. Taken from the folder, not its rules: once the last rule is removed the
    /// folder is still there, and it isn't a deleted one (#16).
    func filingRulesTitle(_ folderID: String?) -> String {
        folderID.flatMap { id in folders.first { $0.id == id }?.name } ?? "Deleted folders"
    }

    func removeFilingRule(_ sender: String) async {
        _ = await change { $0.swipeFiling.removeRule(sender: sender) }
    }

    // MARK: Composing

    func compose() {
        start(DraftContent(from: address, text: ComposeReplies.startingText(signature: settings.signature)))
    }

    func start(_ content: DraftContent, title: String = "New message") {
        composing = ComposeModel(session: self, content: content, title: title)
    }

    func putAwayDraft() async {
        await composing?.putAway()
    }

    func draftsChanged() async {
        guard let list = try? await services.drafts.list(), !isClosed else { return }
        drafts = list
        draftsLoaded = true
        rebuild()
    }

    func openDraft(_ draft: DraftSummary) {
        Task {
            guard let loaded = try? await services.drafts.load(draft.id), !isClosed else { return }
            composing = ComposeModel(
                session: self, content: ComposeReplies.resuming(loaded), title: "New message", draft: loaded)
        }
    }

    func discardDraft(_ draft: DraftSummary) {
        Task {
            try? await services.drafts.delete(draft.id)
            await draftsChanged()
        }
    }

    func draftRecipients(_ draft: DraftSummary) -> String {
        let everyone = draft.to + draft.cc + draft.bcc
        return everyone.isEmpty ? "(no recipients)" : "To: " + everyone.map(name(for:)).joined(separator: ", ")
    }

    func draftWhen(_ draft: DraftSummary) -> String {
        MailView.formatWhen(draft.updatedAt / 1000)
    }

    // MARK: Contacts

    func contact(for address: String) -> ContactRecord? {
        allContacts.first { $0.address.lowercased() == address.lowercased() }
    }

    func name(for address: String) -> String {
        guard let name = contact(for: address)?.name, !name.isEmpty else { return address }
        return name
    }

    func contacts(matching query: String) -> [ContactRecord] {
        let wanted = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !wanted.isEmpty else { return allContacts }
        return allContacts.filter { "\($0.name) \($0.address)".lowercased().contains(wanted) }
    }

    func kind(of contact: ContactRecord) -> SenderKind {
        SenderKind.of(contact: contact)
    }

    func hasPinnedKey(_ contact: ContactRecord) -> Bool {
        contact.pinnedFacts != nil
    }

    func contactsChanged() async {
        let list = await services.contacts.refresh()
        guard !isClosed else { return }
        allContacts = list
        rebuild()
    }

    func removeContact(_ contact: ContactRecord) {
        Task {
            do {
                try await services.contacts.remove(contact.address)
                await contactsChanged()
            } catch {
                errorMessage = "Couldn't remove that contact. \(error.localizedDescription)"
            }
        }
    }

    /// A typed address with no identity behind it isn't filed as legacy on the quiet: it may be
    /// a typo. The sheet asks, and `asLegacy` is the answer.
    func saveContact(existing: ContactRecord?, address typed: String, name: String, asLegacy: Bool) async throws
        -> ContactSave
    {
        let target = typed.trimmingCharacters(in: .whitespaces)
        let shown = name.trimmingCharacters(in: .whitespaces)
        let label = shown.isEmpty ? target : shown
        if existing != nil || contact(for: target) != nil {
            _ = try await services.contacts.update(target, name: label)
        } else if asLegacy {
            _ = try await services.contacts.put(ContactRecord(address: target, name: label, fingerprint: ""))
        } else {
            guard let answer = try? await services.directory(target), !answer.legacy else { return .noIdentity }
            _ = try await services.contacts.put(
                ContactRecord(address: target, name: label, fingerprint: answer.fingerprint))
            // Pinned now, so a forgery can't arrive as this contact before their first real message
            // would have pinned it. There's nothing to believe in a disowned record.
            if !answer.identityUnverifiable {
                await services.contacts.pinKey(target, facts: PinnedFacts(directory: answer))
            }
        }
        await contactsChanged()
        return .saved
    }

    // MARK: Settings

    private func change(_ edit: @escaping @Sendable (inout AppSettings) -> Void) async -> Bool {
        do {
            try await services.settings.update(edit)
            let next = await services.settings.settings
            guard !isClosed else { return false }
            settings = next
            rebuild()
            return true
        } catch {
            errorMessage = "Couldn't save that setting. \(error.localizedDescription)"
            return false
        }
    }

    func saveSignature(_ signature: String) async -> Bool {
        await change { $0.signature = signature }
    }

    func setRemoteImages(_ on: Bool) async {
        _ = await change { $0.remoteImagesForTrusted = on }
    }

    func setTrashDays(_ days: Int) async {
        _ = await change { $0.trashDays = Int64(days) }
    }

    func unblock(_ sender: String) async {
        do {
            try await services.filter.removeSender(sender)
            await blockChanged()
        } catch {
            errorMessage = "Couldn't update your blocklist. \(error.localizedDescription)"
        }
    }

    func blockChanged() async {
        await services.filter.refresh()
        let list = await services.filter.filter
        guard !isClosed else { return }
        filter = list
        rebuild()
    }

    private func labelsChanged() async {
        await services.labels.refresh()
        let doc = await services.labels.doc
        guard !isClosed else { return }
        labels = doc.labels
        folders = doc.folders
        rebuild()
    }

    @discardableResult
    func createLabel(name: String, color: String) async -> String? {
        await editLabels { try await self.services.labels.createLabel(name: name, color: color) }
    }

    @discardableResult
    func createFolder(name: String) async -> String? {
        await editLabels { try await self.services.labels.createFolder(name: name) }
    }

    func deleteLabel(_ id: String) async {
        await editLabels { try await self.services.labels.deleteLabel(id: id) }
    }

    func deleteFolder(_ id: String) async {
        await editLabels { try await self.services.labels.deleteFolder(id: id) }
    }

    /// The folders in the order the owner dragged them into: shown at once, then saved for every
    /// device. If the save fails, the order goes back to what was saved (#15).
    func reorderFolders(_ ids: [String]) {
        folders = LabelStore.reordered(folders, by: ids, id: \.id)
        rebuild()
        Task { await editLabels { try await self.services.labels.reorderFolders(ids) } }
    }

    func reorderLabels(_ ids: [String]) {
        labels = LabelStore.reordered(labels, by: ids, id: \.id)
        rebuild()
        Task { await editLabels { try await self.services.labels.reorderLabels(ids) } }
    }

    /// A failed edit puts back what was last saved: the store only takes a change once it's written,
    /// so anything shown ahead of the save comes off.
    @discardableResult
    private func editLabels<T>(_ edit: () async throws -> T) async -> T? {
        do {
            let result = try await edit()
            await labelsChanged()
            return result
        } catch {
            let saved = await services.labels.doc
            guard !isClosed else { return nil }
            labels = saved.labels
            folders = saved.folders
            rebuild()
            errorMessage = "Couldn't save that change. \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: Closing

    func close() async {
        isClosed = true
        messages = []
        sent = []
        flags = [:]
        allContacts = []
        drafts = []
        flagQueues = [:]
        undoNotice = nil
        openMessage = nil
        composing = nil
        errorMessage = nil
        loadFailed = false
        shutOut = false
        isLoading = false
        await services.search?.stop()
        await services.inbox.signOut()
    }

    var closed: Bool { isClosed }
}

extension Array {
    fileprivate func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
