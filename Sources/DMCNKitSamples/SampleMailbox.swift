import DMCNKit
import Foundation

/// A mailbox that lives in memory, for previews, debug builds and tests. For a whole account around
/// it, with folders, contacts and Sent mail, see `SampleAccount`.
///
/// It has no shortcuts: every message is really sealed, and the app opens and checks it with the
/// same code it uses for real mail. There is one message for each way a sender can turn out, so
/// you can see every state of the inbox without an account or a server.
public actor SampleMailbox: MailboxService {
    /// The account reading this mailbox.
    public nonisolated let keys: SoftwareAccountKeys

    private var messages: [(hash: String, entry: Dmcn_Relay_MailboxEntry, body: Dmcn_Relay_MailboxBody)] = []
    private var directory: [String: IdentityLookup] = [:]

    /// One message for each way a sender can turn out.
    public init() throws {
        try self.init(cast: SampleCast(), moreMail: false)
    }

    /// `moreMail` adds a message for each state a list can show. `SampleAccount` is what files them.
    init(cast: SampleCast, moreMail: Bool) throws {
        let reader = cast.reader
        let ada = cast.ada
        let former = cast.former
        let elsewhere = cast.elsewhere
        let otherReader = cast.otherReader
        // Claims Ada's address but holds a key of its own.
        let forger = SoftwareAccountKeys(address: ada.address)

        keys = reader
        for listed in [reader, ada, otherReader, cast.newcomer, cast.grace] {
            directory[listed.address] = IdentityLookup(
                address: listed.address, ed25519Public: listed.ed25519Public, x25519Public: listed.x25519Public)
        }
        directory[former.address] = IdentityLookup(
            address: former.address, ed25519Public: former.ed25519Public, x25519Public: former.x25519Public,
            identityUnverifiable: true)

        func letter(
            from sender: SoftwareAccountKeys, to recipient: String? = nil, subject: String, body: String,
            html: String? = nil, attachments: [DraftAttachment] = [], minutesAgo: Int64
        ) throws -> Dmcn_Message_EncryptedEnvelope {
            let addressee = recipient ?? reader.address
            let draft = SplitMessage.Draft(
                messageID: Self.randomID(), threadID: Self.randomID(), recipientAddress: addressee, to: [addressee],
                subject: subject, bodyText: body, bodyHTML: html, attachments: attachments,
                sentAt: sampleEpoch - minutesAgo * 60)
            return try SplitMessage.seal(draft, from: sender, to: [.init(x25519Public: reader.x25519Public)])
        }

        /// Ordinary email as a bridge carries it in: signed by the bridge, naming the outside address,
        /// with the bridge's signed account of its checks first and the original message second.
        /// `root` is who credentialed `bridge`, which is all that decides whether it's believed.
        func bridged(
            by bridge: SoftwareAccountKeys, root: SoftwareAccountKeys, from outside: String,
            tier: Dmcn_Bridge_BridgeTrustTier, spf: Dmcn_Bridge_SPFResult, dkim: Dmcn_Bridge_DKIMResult,
            dmarc: Dmcn_Bridge_DMARCResult, subject: String, body: String, html: String? = nil,
            files: [ComposeAttachments.File] = [], minutesAgo: Int64
        ) throws -> Dmcn_Message_EncryptedEnvelope {
            let sentAt = sampleEpoch - minutesAgo * 60
            var credential = Dmcn_Identity_Credential()
            credential.version = 1
            credential.subject = bridge.ed25519Public
            credential.domain = "sample.example"
            credential.roles = ["bridge"]
            credential.issuedAt = sampleEpoch - 86_400
            credential.issuerPub = root.ed25519Public
            credential.signature = try root.sign(SignatureContext.credential.signable(try credential.signableBytes()))

            var record = Dmcn_Bridge_BridgeClassificationRecord()
            record.bridgeAddress = "sample-bridge"
            record.bridgePublicKey = bridge.ed25519Public
            record.smtpFrom = outside
            record.smtpSenderIp = "192.0.2.10"
            record.spfResult = spf
            record.dkimResult = dkim
            record.dmarcResult = dmarc
            record.trustTier = tier
            record.classifiedAt = sentAt
            record.bridgeSignature = try bridge.sign(try record.signableBytes())
            record.bridgeCredential = credential

            let original = "From: \(outside)\r\nTo: \(reader.address)\r\nSubject: \(subject)\r\n\r\n\(body)\r\n"
            let carried = [
                ComposeAttachments.File(
                    name: "classification.bin", contentType: BridgeRecord.classificationContentType,
                    content: try record.serializedData()),
                ComposeAttachments.File(
                    name: "original.eml", contentType: "message/rfc822", content: Data(original.utf8)),
            ]
            let draft = SplitMessage.Draft(
                messageID: Self.randomID(), threadID: Self.randomID(), recipientAddress: reader.address,
                to: [reader.address], subject: subject, bodyText: body, bodyHTML: html,
                attachments: try ComposeAttachments.adding(carried + files, to: []), sentAt: sentAt,
                senderAddress: outside)
            return try SplitMessage.seal(draft, from: bridge, to: [.init(x25519Public: reader.x25519Public)])
        }

        var unreadable = try letter(from: ada, subject: "Unreadable", body: "Never seen.", minutesAgo: 50)
        unreadable.encryptedHeader[unreadable.encryptedHeader.startIndex] ^= 0xff

        var envelopes = [
            try letter(
                from: ada, subject: "A verified sender",
                body:
                    "The directory lists the key that signed this message for ada@sample.example, so the app shows that address with a check mark.",
                minutesAgo: 10),
            try letter(
                from: elsewhere, subject: "An unverified sender",
                body:
                    "This address isn't in the directory, as with an outage or ordinary email. The message still opens, but the address isn't confirmed.",
                minutesAgo: 20),
            // With HTML and a file, so the warnings that stand in front of each can be seen.
            try letter(
                from: forger, subject: "A forged sender",
                body:
                    "The key that signed this isn't the one listed for the address it names, so it may be forged, or sent before a key change. You chose to read it: the app hides it until you do, and asks again before its formatting or its file.",
                html:
                    "<p>The key that signed this isn't the one listed for the address it names.</p><p>This is its <b>formatted</b> version, which you only see after confirming a warning.</p>",
                attachments: try ComposeAttachments.adding(
                    [
                        ComposeAttachments.File(
                            name: "invoice.txt", contentType: "text/plain", content: Data("Not a real invoice.".utf8))
                    ],
                    to: []),
                minutesAgo: 30),
            try letter(
                from: former, subject: "A sender the domain no longer vouches for",
                body:
                    "The key matches, but the domain no longer vouches for this address, so this waits behind a warning and the address isn't shown as who it's from.",
                html:
                    "<p>The key matches, but the domain no longer vouches for this address.</p><p>This is its <b>formatted</b> version, which you only see after confirming a warning.</p>",
                attachments: try ComposeAttachments.adding(
                    [
                        ComposeAttachments.File(
                            name: "notes.txt", contentType: "text/plain", content: Data("Nothing of note.".utf8))
                    ], to: []),
                minutesAgo: 40),
            unreadable,
            try letter(
                from: ada, to: otherReader.address, subject: "A message written to someone else",
                body:
                    "Ada wrote this to another reader, and someone sealed the same message again for you. It opens, with a warning.",
                minutesAgo: 60),
        ]
        if moreMail {
            let plan = ComposeAttachments.File(
                name: "garden-plan.pdf", contentType: "application/pdf", content: Data("A plan, in spirit.".utf8))
            envelopes += [
                try letter(
                    from: ada, subject: SampleAccount.Subject.read, body: "Already opened, so the row isn't bold.",
                    minutesAgo: 70),
                try letter(
                    from: ada, subject: SampleAccount.Subject.starred, body: "It shows in Starred as well as here.",
                    minutesAgo: 80),
                try letter(
                    from: ada, subject: SampleAccount.Subject.archived, body: "Out of the Inbox, and still searchable.",
                    minutesAgo: 90),
                try letter(
                    from: ada, subject: SampleAccount.Subject.filed, body: "This one lives in the Projects folder.",
                    minutesAgo: 100),
                try letter(
                    from: ada, subject: SampleAccount.Subject.labelled, body: "Labels sit on top of where mail lives.",
                    minutesAgo: 110),
                try letter(
                    from: ada, subject: SampleAccount.Subject.deleted,
                    body: "Restore this and it goes back to the Inbox.",
                    minutesAgo: 120),
                try letter(
                    from: cast.newcomer, subject: SampleAccount.Subject.newSender,
                    body: "A real identity, just not one of your contacts, so this line waits until you've looked.",
                    minutesAgo: 130),
                try letter(
                    from: cast.grace, subject: SampleAccount.Subject.changedKey,
                    body: "Grace's key isn't the one you pinned, so she reads as new until you check with her.",
                    minutesAgo: 140),
                try letter(
                    from: cast.penFriend, subject: SampleAccount.Subject.legacyContact,
                    body: "A contact on ordinary email: trusted by you, with no key to check.", minutesAgo: 150),
                try letter(
                    from: cast.blocked, subject: SampleAccount.Subject.blocked,
                    body: "Hidden from every list: its domain is on your block list.", minutesAgo: 160),
                try letter(
                    from: reader, subject: SampleAccount.Subject.toYourself, body: "Mail to yourself is received mail.",
                    minutesAgo: 170),
                try letter(
                    from: reader, to: cast.oldFriend.address, subject: SampleAccount.Subject.olderSent,
                    body: "A copy of something you sent, from before Sent had a store of its own.", minutesAgo: 180),
                try letter(from: ada, subject: "", body: "Nobody wrote a subject for this one.", minutesAgo: 190),
                try letter(
                    from: ada, subject: SampleAccount.Subject.newsletter,
                    body: "[image: Logo][1] [This week][2] What's new in the garden, with links tidied away.",
                    html: SampleAccount.newsletterHTML, minutesAgo: 200),
                try letter(
                    from: ada, subject: SampleAccount.Subject.attachment,
                    body: String(repeating: "Search needs the index to find what's said further down. ", count: 4)
                        + SampleAccount.bodyOnlyWord,
                    attachments: try ComposeAttachments.adding([plan], to: []), minutesAgo: 210),
                // Ordinary email, three ways. The first two came through the sample domain's own
                // bridge, so its account of them is believed: one passed, one didn't.
                try bridged(
                    by: cast.bridge, root: cast.bridgeRoot, from: "orders@shop.example", tier: .verifiedLegacy,
                    spf: .pass, dkim: .pass, dmarc: .pass, subject: SampleAccount.Subject.bridged,
                    body:
                        "This came from ordinary email. The bridge that carried it checked where it came from, and it is who it says. You can trust the sender to see its formatting.",
                    html:
                        "<p>This came from ordinary email, and <b>passed its checks</b>.</p>",
                    minutesAgo: 220),
                try bridged(
                    by: cast.bridge, root: cast.bridgeRoot, from: "billing@shop.example", tier: .suspicious,
                    spf: .fail, dkim: .unspecified, dmarc: .fail, subject: SampleAccount.Subject.bridgedFailed,
                    body:
                        "This came from ordinary email and failed the checks on where it came from, so anyone could have sent it. It opens as plain text, and its formatting waits behind a warning.",
                    html:
                        "<p>This failed its checks. <a href=\"https://example.com/pay\">Pay now</a> is the kind of link the formatted version can dress up.</p>",
                    minutesAgo: 230),
                // The same email through a bridge nothing here vouches for. Its checks can't be
                // relied on, so there is nobody to trust, and it is still yours to read.
                try bridged(
                    by: cast.strangerBridge, root: cast.strangerRoot, from: "news@shop.example",
                    tier: .verifiedLegacy, spf: .pass, dkim: .pass, dmarc: .pass,
                    subject: SampleAccount.Subject.bridgedUnverifiable,
                    body:
                        "The bridge that carried this could not be verified, so nothing confirms who sent it. It opens as plain text. Its formatting and its file wait behind a warning.",
                    html:
                        "<p>The bridge that carried this <b>could not be verified</b>.</p>",
                    files: [
                        ComposeAttachments.File(
                            name: "receipt.txt", contentType: "text/plain", content: Data("Not a real receipt.".utf8))
                    ], minutesAgo: 240),
                try letter(
                    from: cast.store, subject: SampleAccount.Subject.ruleFiled,
                    body:
                        "Ordinary email from a sender you file into Projects. It was filed by its address alone, which nothing checked, so the row says so.",
                    minutesAgo: 220),
            ]
        }
        messages = envelopes.enumerated().map { index, envelope in
            ("sample-\(index)", Dmcn_Relay_MailboxEntry(filing: envelope), Dmcn_Relay_MailboxBody(filing: envelope))
        }
    }

    public func list(_ keys: some AccountKeys, limit: Int, cursor: String?) async throws -> MailboxPage {
        MailboxPage(items: messages.map { .init(hash: $0.hash, entry: $0.entry) }, nextCursor: nil)
    }

    public func body(hash: String, keys: some AccountKeys) async throws -> Dmcn_Relay_MailboxBody {
        guard let message = messages.first(where: { $0.hash == hash }) else {
            throw APIError(status: 404, message: "not found")
        }
        return message.body
    }

    public func lookup(_ address: String) async throws -> IdentityLookup {
        guard let answer = directory[address.lowercased()] else {
            throw APIError(status: 404, message: "not found")
        }
        return answer
    }

    public func signOut() async {}

    fileprivate static func randomID() -> Data {
        Data((0..<16).map { _ in UInt8.random(in: .min ... .max) })
    }
}

/// When the sample mail was sent, unix seconds. Fixed, so a screenshot doesn't drift.
private let sampleEpoch: Int64 = 1_780_000_000

/// Everyone in the samples.
struct SampleCast: Sendable {
    let reader = SoftwareAccountKeys(address: "you@sample.example")
    let ada = SoftwareAccountKeys(address: "ada@sample.example")
    let former = SoftwareAccountKeys(address: "former@sample.example")
    let elsewhere = SoftwareAccountKeys(address: "someone@elsewhere.example")
    let otherReader = SoftwareAccountKeys(address: "other.reader@sample.example")
    let newcomer = SoftwareAccountKeys(address: "newcomer@sample.example")
    let grace = SoftwareAccountKeys(address: "grace@sample.example")
    let penFriend = SoftwareAccountKeys(address: "pen.friend@mail.example")
    let blocked = SoftwareAccountKeys(address: "offers@blocked.example")
    let oldFriend = SoftwareAccountKeys(address: "old.friend@mail.example")
    /// The root key the sample domain's bridges are credentialed by, and the bridge it vouches for.
    let bridgeRoot = SoftwareAccountKeys(address: "")
    let bridge = SoftwareAccountKeys(address: "")
    /// A bridge credentialed by some other root: its records are real, and nothing here stands behind them.
    let strangerRoot = SoftwareAccountKeys(address: "")
    let strangerBridge = SoftwareAccountKeys(address: "")
    /// Ordinary email, not a contact, with a sender rule.
    let store = SoftwareAccountKeys(address: "orders@store.example")
}

/// A complete account with no server: the sample mailbox, and everything a real account keeps in
/// personal storage, written through the real stores. Mail is sealed for real, so the app opens and
/// checks it with the code it uses for real mail. There's one of each state a screen can show, which
/// is how to see every screen, and how a test reaches it.
public struct SampleAccount: Sendable {
    /// The subjects to find each state by.
    public enum Subject {
        public static let read = "A message you've read"
        public static let starred = "A starred message"
        public static let archived = "An archived message"
        public static let filed = "A message filed in a folder"
        public static let labelled = "A message with labels"
        public static let deleted = "A message you deleted"
        public static let newSender = "A sender who isn't a contact yet"
        public static let changedKey = "A contact whose key changed"
        public static let legacyContact = "A contact on ordinary email"
        public static let blocked = "A blocked sender"
        public static let toYourself = "A note to yourself"
        public static let olderSent = "An older copy of something you sent"
        public static let newsletter = "A newsletter"
        public static let attachment = "A message with an attachment"
        public static let bridged = "Ordinary email that passed its checks"
        public static let bridgedFailed = "Ordinary email that failed its checks"
        public static let bridgedUnverifiable = "Ordinary email nothing can vouch for"
        public static let sentToContact = "Sent to a contact"
        public static let sentToSeveral = "Sent to several people"
        public static let draft = "A draft you haven't sent"
        /// Ordinary email from a sender with a rule: the app files it into Projects when it loads.
        public static let ruleFiled = "Filed for you by a sender rule"
    }

    /// The link goes to a page that exists, because the sample mail is what an app reviewer
    /// taps through: the reader asks first, then the browser opens it.
    ///
    /// HTML with something for each layer of the reader to stop: the remote image must stay blocked,
    /// and the script must never run, so "Scripts are off." on screen is the sandbox holding. The
    /// table is as wide as a desktop newsletter, so seeing its right edge is the view fitting it.
    public static let newsletterHTML = """
        <h2 style="color:#0b7a6b;margin-top:0">This week in the garden</h2>
        <p>What's new in the garden, with links tidied away.</p>
        <p><img src="https://images.sample.example/logo.png" alt="Logo" width="120" height="40"></p>
        <p><a href="https://dmcn.dev/app/">Read the full story</a></p>
        <table width="640" style="width:640px;background:#eef6f3"><tr>
        <td width="320" style="padding:12px">The left edge of a wide table</td>
        <td width="320" align="right" style="padding:12px">The right edge of it</td>
        </tr></table>
        <p id="proof">Scripts are off.</p>
        <script>document.getElementById("proof").textContent = "A script ran.";</script>
        """

    /// A word only the body of `Subject.attachment` holds, so finding it proves the index answered.
    public static let bodyOnlyWord = "periwinkle"
    public static let folderName = "Projects"
    public static let emptyFolderName = "Receipts 2026"
    public static let labelName = "Work"
    public static let otherLabelName = "Receipts"

    public let keys: SoftwareAccountKeys
    public let mailbox: SampleMailbox
    public let inbox: Inbox
    /// What follows the account between devices.
    public let storage: InMemoryPersonalStorage
    /// What stays on this device: key pins and the block list.
    public let deviceStorage: InMemoryPersonalStorage
    public let deviceID: Data
    /// The key the sample domain's bridges are credentialed by, base64, as a host publishes it.
    public let bridgeRootKey: String
    public let flags: FlagStore
    public let labels: LabelStore
    public let contacts: ContactStore
    public let filter: MailFilterStore
    public let sent: SentStore
    public let drafts: DraftStore
    public let settings: SettingsStore

    /// `now` is when the deleted mail was deleted from: a day before it, so it isn't due for removal.
    public init(now: Date = Date()) async throws {
        let cast = SampleCast()
        let reader = cast.reader
        keys = reader
        mailbox = try SampleMailbox(cast: cast, moreMail: true)
        inbox = Inbox(service: mailbox, keys: reader)
        storage = InMemoryPersonalStorage()
        deviceStorage = InMemoryPersonalStorage()
        deviceID = Data(repeating: 0x5A, count: 16)
        bridgeRootKey = cast.bridgeRoot.ed25519Public.base64EncodedString()
        flags = FlagStore(storage: storage, deviceID: deviceID)
        labels = LabelStore(storage: storage)
        contacts = ContactStore(storage: storage, pins: deviceStorage, owner: reader.address, deviceID: deviceID)
        filter = MailFilterStore(client: DeviceMailFilter(storage: deviceStorage))
        sent = SentStore(storage: storage, keys: reader)
        drafts = DraftStore(storage: storage, address: reader.address)
        settings = SettingsStore(storage: storage)

        let work = try await labels.createLabel(name: Self.labelName, color: LabelStore.colors[3])
        let receipts = try await labels.createLabel(name: Self.otherLabelName, color: LabelStore.colors[2])
        let projects = try await labels.createFolder(name: Self.folderName)
        _ = try await labels.createFolder(name: Self.emptyFolderName)

        try await contacts.allowlist(Self.contact(cast.ada, name: "Ada Lovelace"))
        // Pinned to a key Grace no longer signs with.
        try await contacts.allowlist(
            Self.contact(SoftwareAccountKeys(address: cast.grace.address), name: "Grace Hopper"))
        try await contacts.put(ContactRecord(address: cast.penFriend.address, name: "Pen Friend", fingerprint: ""))

        try await filter.blockSender(cast.blocked.address)
        var list = await filter.filter ?? FilterList()
        list.domains = ["blocked.example"]
        try await DeviceMailFilter(storage: deviceStorage).save(list)

        // A rule only files mail sent after it was made, so it dates from before the sample mail.
        let ruleMade = Date(timeIntervalSince1970: TimeInterval(sampleEpoch - 6 * 60 * 60))
        try await settings.update {
            $0.signature = "Sent from the sample account"
            // Its mail is left in the Inbox on purpose: the app's own rules file it when it loads.
            $0.swipeFiling.setRule(sender: cast.store.address, folderID: projects, now: ruleMade)
        }

        var bySubject: [String: String] = [:]
        for message in try await inbox.previews(limit: .max).previews { bySubject[message.subject] = message.hash }
        func hash(_ subject: String) -> String { bySubject[subject] ?? subject }

        try await flags.markRead(hash(Subject.read))
        try await flags.set(hash(Subject.starred), FlagDelta(starred: .set(true)))
        try await flags.set(hash(Subject.archived), FlagDelta(read: .set(true), archived: .set(true)))
        try await flags.setFolder(hash(Subject.filed), projects)
        try await flags.set(hash(Subject.labelled), FlagDelta(labelIds: .set([work, receipts])))
        let yesterday = Int64(now.timeIntervalSince1970 * 1000) - 86_400_000
        try await flags.set(hash(Subject.deleted), FlagDelta(trashedAt: .set(yesterday)))

        func keep(_ subject: String, to: [String], cc: [String] = [], bcc: [String] = [], minutesAgo: Int64)
            async throws
        {
            let draft = SplitMessage.Draft(
                messageID: SampleMailbox.randomID(), threadID: SampleMailbox.randomID(),
                recipientAddress: reader.address, to: to, cc: cc, bcc: bcc, subject: subject,
                bodyText: "What you wrote for \"\(subject)\".", sentAt: sampleEpoch - minutesAgo * 60)
            try await sent.keepCopy(of: draft, from: reader, deviceID: deviceID)
        }
        try await keep(Subject.sentToContact, to: [cast.ada.address], minutesAgo: 15)
        try await keep(
            Subject.sentToSeveral, to: [cast.ada.address, cast.elsewhere.address], cc: [cast.grace.address],
            bcc: [cast.newcomer.address], minutesAgo: 25)

        let draftText = "Half a thought, saved so closing the composer doesn't lose it."
        try await drafts.save(
            DraftStore.newID(),
            content: DraftContent(
                from: reader.address, to: [cast.ada.address], subject: Subject.draft, text: draftText),
            base: .new, updatedAt: sampleEpoch * 1000)
    }

    private static func contact(_ person: SoftwareAccountKeys, name: String) -> ContactRecord {
        ContactRecord(
            address: person.address, name: name, fingerprint: person.ed25519Public.base64EncodedString(),
            provenance: .userApproved, ed25519Pub: person.ed25519Public.base64EncodedString(),
            x25519Pub: person.x25519Public.base64EncodedString())
    }
}
