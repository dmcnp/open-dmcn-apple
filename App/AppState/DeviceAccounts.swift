import DMCNKit
import Foundation
import Observation

/// How an account's keys are protected on this device. `device` is the web's passkey: unlocking
/// is a biometric or passcode prompt. `passphrase` is the same Argon2id keystore the web uses.
enum KeyProtection: String, Codable, Sendable {
    case device, passphrase
}

/// An account this device holds keys for. There's no account list on any server: the keys are
/// the account, and this is the only record they're here.
struct DeviceAccount: Identifiable, Codable, Hashable, Sendable {
    let address: String
    /// The web host this account talks to. A browser takes this from the page it was served by;
    /// an app has to remember it, and that's why one app can serve any deployment.
    let host: String
    let protection: KeyProtection
    /// When a waiting mailbox request lapses. nil on an account.
    var petitionExpires: Date?

    var id: String { address }

    /// A request for a mailbox rather than an account: keys parked under the code an admin was given,
    /// until there's an address to move them to. The wait is a human one, so they're kept like any
    /// others, and never listed as an account.
    var petitionCode: String? {
        address.hasPrefix(Self.petitionPrefix) ? String(address.dropFirst(Self.petitionPrefix.count)) : nil
    }

    static func petition(code: String, host: String, protection: KeyProtection, expires: Date?) -> DeviceAccount {
        DeviceAccount(
            address: petitionPrefix + code, host: host, protection: protection, petitionExpires: expires)
    }

    // No real address has this shape, so it can't collide with one.
    private static let petitionPrefix = "petition:"
}

/// Where accounts' secrets live. The Keychain in the app, memory in tests and previews. A secret
/// is what `AppModel` hands it: raw key bytes for `.device`, an encrypted bundle for `.passphrase`.
protocol AccountVault: Sendable {
    func accounts() async -> [DeviceAccount]
    func save(_ account: DeviceAccount, secret: Data) async throws
    /// Asks the system for a biometric or passcode prompt when the account is `.device`.
    func read(_ account: DeviceAccount) async throws -> Data
    /// Removes the account's secret. The device key stays: it is this device's name on the
    /// mailbox, and a new one would be a device the mailbox has never seen, so forgetting an
    /// account and restoring it from a backup would shut its owner out. It opens nothing
    /// without the account's secret.
    func remove(_ account: DeviceAccount) async
    /// This device's own signing key for the account, made the first time it's asked for. Kept
    /// apart from the account's secret, so it's never in a backup, and read without a prompt.
    func deviceKey(for account: DeviceAccount) async throws -> any DeviceKey
    /// Replaces the device key with a new one and returns it. For asking to be let onto a
    /// mailbox: a key the mailbox removed is refused for good, and a device that is shut out
    /// can't tell whether its key was removed or never known, so it asks under a fresh one.
    func renewDeviceKey(for account: DeviceAccount) async throws -> any DeviceKey
    /// Keeps an account's keys where they can be read without a prompt or a passphrase, so the
    /// account is still unlocked the next time the app starts. Only for a person who has turned
    /// "Lock when I leave" off: it sets aside the protection they chose for that account.
    func keepUnlocked(_ account: DeviceAccount, keys: Data) async throws
    func unlockedKeys(for account: DeviceAccount) async -> Data?
    func lock(_ account: DeviceAccount) async
}

actor InMemoryVault: AccountVault {
    private var held: [DeviceAccount: Data] = [:]
    private var deviceKeys: [String: SoftwareDeviceKey] = [:]
    private var unlocked: [String: Data] = [:]

    func keepUnlocked(_ account: DeviceAccount, keys: Data) { unlocked[account.address] = keys }
    func unlockedKeys(for account: DeviceAccount) -> Data? { unlocked[account.address] }
    func lock(_ account: DeviceAccount) { unlocked[account.address] = nil }

    func accounts() -> [DeviceAccount] {
        held.keys.sorted { $0.address < $1.address }
    }

    func save(_ account: DeviceAccount, secret: Data) {
        held[account] = secret
    }

    func read(_ account: DeviceAccount) throws -> Data {
        guard let secret = held[account] else { throw VaultError.missing }
        return secret
    }

    func remove(_ account: DeviceAccount) {
        held[account] = nil
        unlocked[account.address] = nil
    }

    func deviceKey(for account: DeviceAccount) -> any DeviceKey {
        if let key = deviceKeys[account.address] { return key }
        let key = SoftwareDeviceKey()
        deviceKeys[account.address] = key
        return key
    }

    func renewDeviceKey(for account: DeviceAccount) -> any DeviceKey {
        let key = SoftwareDeviceKey()
        deviceKeys[account.address] = key
        return key
    }
}

enum VaultError: LocalizedError {
    case missing

    var errorDescription: String? { "The keys for this account aren't on this device any more." }
}

/// Why the account picker is showing, said above the list.
enum LockReason: Equatable {
    case locked, expired, rekeyed

    var message: String {
        switch self {
        case .locked: "Locked while you were away. Unlock to continue."
        case .expired: "Your session expired. Unlock again to continue."
        case .rekeyed:
            "This account got a new key on another device, so this one can no longer sign in to it. Import a newer backup to catch up. Nothing here was deleted: the key stored on this device still opens the mail that arrived before the change."
        }
    }
}

/// A backup that opened, waiting for the person to choose how it's protected here.
/// An account's keys as a file, and the passcode that opens it. The passcode exists nowhere
/// else: it is shown once, for the person to store, and dropped with this.
struct KeyExport: Sendable, Equatable {
    /// Grouped for display, as `Passcode.format` writes it.
    let passcode: String
    let data: Data
    let filename: String
}

struct OpenedBackup: Sendable {
    let address: String
    let host: URL
    let keys: KeyPayload
}

enum ThemePreference: String, Hashable, Sendable {
    case light, dark, system
}

/// The small bucketed meter under a new passphrase.
enum PassphraseStrength: Equatable {
    case weak, fair, strong

    init(_ passphrase: String) {
        var score = 0
        if passphrase.count >= 8 { score += 1 }
        if passphrase.count >= 14 { score += 1 }
        let isASCIILetter = { (c: Character) in c.isASCII && c.isLetter }
        if passphrase.contains(where: \.isNumber), passphrase.contains(where: isASCIILetter) { score += 1 }
        if passphrase.contains(where: { !($0.isASCII && ($0.isLetter || $0.isNumber)) }) { score += 1 }
        self = score <= 1 ? .weak : score == 2 ? .fair : .strong
    }

    var fraction: Double {
        switch self {
        case .weak: 0.33
        case .fair: 0.66
        case .strong: 1
        }
    }

    var label: String {
        switch self {
        case .weak: "Weak"
        case .fair: "Fair"
        case .strong: "Strong"
        }
    }
}

/// The devices on the open account's mailbox, and everything a person does about them: seeing
/// the list, removing one, letting a new one on, and asking to join when no other device is
/// left (SPEC_EXT_DEVICES §4 to §8). One per session. The web's are DeviceManager,
/// DeviceRequests, RecoveryAlert and UnapprovedDeviceNotice.
@MainActor
@Observable
final class DevicesModel {
    struct Row: Identifiable, Equatable {
        /// The device's public key.
        let id: Data
        /// What the device called itself, or "" when it gave no name.
        let name: String
        let standing: DeviceRecord.Standing
        /// The device this app is running on.
        let mine: Bool
        let enrolledAt: Date
        let retiredAt: Date?
        let eligibleAt: Date?
    }

    enum State: Equatable {
        case loading
        case rows([Row])
        /// The mailbox has devices and this isn't one of them, so it may not read the list.
        case unapproved
        /// This server keeps no device list. Nothing to show, and nothing is wrong.
        case unsupported
        case failed(String)
    }

    /// Where this device's own request to join without approval stands.
    enum Recovery: Equatable {
        case idle
        /// Asked, and waiting out the delay. `until` is nil when this device no longer knows the
        /// date: the server is what decides, and it is asked again each time the app opens.
        case waiting(until: Date?)
        /// A device on the account removed this one while it waited.
        case cancelled
        /// The account's domain lets no device join without approval.
        case disabled
        case failed
    }

    private(set) var state = State.loading
    private(set) var recovery: Recovery
    private(set) var isBusy = false
    /// What went wrong with the last thing asked, in words for the person.
    var error: String?
    /// The name of the device just let on, to say so.
    private(set) var approved: String?
    /// Set when something asks for the device list to be shown. Settings opens on it and clears it.
    var reviewRequested = false

    let address: String
    private var requests: [IncomingPairingRequest] = []
    private let client: WebHostClient
    private let payload: KeyPayload
    private let inbox: Inbox
    private let deviceName: String
    private let defaults: UserDefaults
    private let renewDeviceKey: @Sendable () async throws -> Void

    /// `renewDeviceKey` replaces this device's key on the vault and the client alike.
    init(
        client: WebHostClient, payload: KeyPayload, address: String, deviceName: String, defaults: UserDefaults,
        renewDeviceKey: @escaping @Sendable () async throws -> Void
    ) {
        self.client = client
        self.payload = payload
        self.address = address
        self.deviceName = deviceName
        self.defaults = defaults
        self.renewDeviceKey = renewDeviceKey
        inbox = Inbox(service: client, keys: payload.accountKeys(address: address))
        recovery = .idle
        if let until = rememberedRecovery { recovery = .waiting(until: until) }
    }

    private var keys: SoftwareAccountKeys { payload.accountKeys(address: address) }

    private var rows: [Row] {
        if case .rows(let rows) = state { rows } else { [] }
    }
    /// Devices that can open the mailbox, or are waiting to.
    var current: [Row] { rows.filter { $0.standing != .removed } }
    /// Kept on the list because a removal is something the owner needs to be able to notice.
    var removed: [Row] { rows.filter { $0.standing == .removed } }
    /// Only a device on the mailbox may remove or approve another, and the relay checks it too.
    var isOnMailbox: Bool { rows.contains { $0.mine && $0.standing == .active } }
    /// Requests to be let on, shown only where they can be answered.
    var pendingRequests: [IncomingPairingRequest] { isOnMailbox ? requests : [] }
    /// The earliest a device that asked to join without approval could open the mail. Nil when
    /// none is waiting. The devices still on the account have to see such a request, or their
    /// say over it is only theoretical.
    var recoveryOpensAt: Date? {
        current.filter { $0.standing == .waiting && !$0.mine }.compactMap(\.eligibleAt).min()
    }

    /// This device first, then any device waiting to join without approval, because that one
    /// needs an answer, then the rest newest first. Removed devices last, latest removal first.
    nonisolated static func ordered(_ rows: [Row]) -> [Row] {
        func rank(_ row: Row) -> Int {
            if row.mine, row.standing != .removed { return 0 }
            switch row.standing {
            case .waiting: return 1
            case .active: return 2
            case .removed: return 3
            }
        }
        func when(_ row: Row) -> Date { row.standing == .removed ? row.retiredAt ?? .distantPast : row.enrolledAt }
        return rows.sorted { a, b in
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            if when(a) != when(b) { return when(a) > when(b) }
            return a.id.lexicographicallyPrecedes(b.id)
        }
    }

    func load() async {
        let keys = keys
        do {
            let records = try await client.devices(keys)
            let mine = await client.devicePublicKey
            state = .rows(
                Self.ordered(
                    records.map { record in
                        Row(
                            id: record.publicKey, name: record.name(keys: keys), standing: record.standing(),
                            mine: record.publicKey == mine, enrolledAt: record.enrolledAt,
                            retiredAt: record.retiredAt, eligibleAt: record.eligibleAt)
                    }))
            if isOnMailbox {
                // On the mailbox: whatever this device once asked for is settled.
                rememberedRecovery = nil
                recovery = .idle
            }
        } catch let error as APIError where error.isDeviceNotEnrolled {
            state = .unapproved
        } catch let error as APIError where error.isNoRegistry {
            state = .unsupported
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// The mailbox was listed again. Reads any new request to be let on, rereads the device
    /// list, and, for a device that asked to join by itself, asks whether that still stands.
    func mailChanged(_ previews: [MailPreview]) async {
        let asking = previews.filter { $0.subject == Pairing.requestSubject }
        let known = requests.filter { request in asking.contains { $0.hash == request.id } }
        let unread = asking.filter { preview in !known.contains { $0.id == preview.hash } }
        requests = known + (await inbox.pairingRequests(among: unread))
        await load()
        if state == .unapproved, rememberedRecovery != nil { await checkRecovery() }
    }

    /// The server said this device is on the list and still inside its wait.
    func noteWaiting() {
        if recovery == .idle { recovery = .waiting(until: rememberedRecovery) }
    }

    func remove(_ row: Row) async {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            try await client.retire(device: row.id, keys: keys)
            await load()
        } catch {
            self.error = "That device couldn't be removed. Try again in a moment."
        }
    }

    /// Lets the asking device on, once the person has typed the digits it shows.
    func approve(_ request: IncomingPairingRequest, typed: String) async {
        guard !isBusy else { return }
        guard request.isConfirmed(by: typed) else {
            error = "Enter the last four digits shown on the new device."
            return
        }
        isBusy = true
        error = nil
        defer { isBusy = false }
        do {
            try await client.approvePairing(request, payload: payload, address: address)
            requests.removeAll { $0.id == request.id }
            approved = request.name.isEmpty ? "The new device" : request.name
            await load()
        } catch {
            self.error = "That device couldn't be approved. Try again in a moment."
        }
    }

    /// Turns a request down by deleting it. The device that asked is told nothing.
    func dismiss(_ request: IncomingPairingRequest) async {
        try? await client.delete(hash: request.id, keys: keys)
        requests.removeAll { $0.id == request.id }
    }

    /// Asks for this device to join with no approval, on the account's delay. Only ever at the
    /// person's own asking: every device still on the account sees it and can stop it.
    func askToJoin() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let keys = keys
        do {
            var answer = try await client.requestRecovery(keys, name: deviceName)
            if answer == .cancelled, rememberedRecovery == nil {
                // Refused with no request of this device's standing: its key was removed some
                // time ago, and a removed key is refused for good. It asks again as a new device.
                try await renewDeviceKey()
                answer = try await client.requestRecovery(keys, name: deviceName)
            }
            apply(answer)
        } catch {
            recovery = .failed
        }
    }

    /// A device that is waiting can't read the list, so asking again is the one question it can
    /// put. The server answers without making a second request.
    private func checkRecovery() async {
        guard let answer = try? await client.requestRecovery(keys, name: deviceName) else { return }
        apply(answer)
    }

    private func apply(_ answer: DeviceRecovery) {
        switch answer {
        case .enrolled:
            rememberedRecovery = nil
            recovery = .idle
        case .waiting(let until):
            rememberedRecovery = until
            recovery = .waiting(until: until)
        case .alreadyAsked:
            recovery = .waiting(until: rememberedRecovery)
        case .cancelled:
            rememberedRecovery = nil
            recovery = .cancelled
        case .disabled:
            rememberedRecovery = nil
            recovery = .disabled
        }
    }

    /// When this device's own request said it can act. The server decides: losing this only
    /// means the date isn't shown.
    private var rememberedRecovery: Date? {
        get {
            let seconds = defaults.double(forKey: "recovery.eligibleAt.\(address)")
            return seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil
        }
        set {
            let key = "recovery.eligibleAt.\(address)"
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
    }
}
