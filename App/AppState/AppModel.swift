import DMCNKit
import DMCNKitSamples
import Foundation
import Observation

/// The app before and around a session: which accounts this device holds, unlocking one, and
/// what belongs to the device rather than the account. Everything about the mailbox itself is in
/// `MailSession`, one per sign-in, so nothing of one account can reach the next.
@MainActor
@Observable
final class AppModel {
    enum Phase {
        /// Nothing read from the vault yet, so there's no telling whether this device has accounts.
        case starting
        case signedOut
        case signedIn(MailSession)
    }

    private(set) var phase: Phase = .starting
    private(set) var accounts: [DeviceAccount] = []
    /// The mailbox request waiting on an admin, if there is one.
    private(set) var pendingPetition: DeviceAccount?
    /// The address the admin chose. Set once, and claiming it is the person's own action.
    private(set) var assignedAddress: String?
    private(set) var lockReason: LockReason?
    private(set) var authError: String?
    private(set) var isBusy = false
    /// Where this device stands on the open account's mailbox, once the server has said. Nil
    /// while that isn't known: signed out, no device key, or a server that couldn't be asked.
    /// `.needsApproval` is the one a person has to act on: this device has the account's keys
    /// and the mailbox won't open for it until a device already on the account approves it.
    private(set) var deviceEnrolment: DeviceEnrolment?
    /// What this device is called in the owner's device list. The shell sets it to what the
    /// system calls the device (`OpenDMCNApp`). It is sealed to the owner before it leaves.
    var deviceName = "Apple device"

    /// Asking a device already on the account to let this one on, while that's going on.
    enum PairingState: Equatable {
        /// The request is being sent.
        case asking
        /// Sent. The person types the last four digits of `code` on a device that's on the
        /// account. `until` is when the request lapses.
        case waiting(code: String, until: Date)
        case failed(String)
    }

    private(set) var pairing: PairingState?
    /// How often a sent request checks whether this device has been let on.
    var pairingPollInterval: Duration = .seconds(3)
    private var pairingTask: Task<Void, Never>?
    /// The open account and the client it's signed in on.
    private var openMailbox: (account: DeviceAccount, client: WebHostClient, url: URL)?

    /// Whether this app makes itself the first device on a mailbox that has none. The first
    /// device closes the mailbox to every other client holding the account key until a device
    /// on the list approves it, which this app can do (`DevicesModel.approve`).
    static let claimsFirstDevice = true

    var theme: ThemePreference {
        didSet { defaults.set(theme.rawValue, forKey: "theme") }
    }
    var lockOnLeave: Bool {
        didSet {
            defaults.set(lockOnLeave, forKey: "lockOnLeave")
            guard lockOnLeave != oldValue else { return }
            let open = unlocked
            let known = accounts
            let locking = lockOnLeave
            Task {
                // On: nothing readable without the account's own protection is left behind.
                // Off: what is unlocked now stays unlocked through the app being closed.
                for account in known {
                    if locking {
                        await vault.lock(account)
                    } else if let keys = open[account.address] {
                        try? await vault.keepUnlocked(account, keys: keys.serialized())
                    }
                }
            }
        }
    }
    /// The keys of every account unlocked since the app last locked, by address. Switching
    /// between these asks for nothing. Memory only: what outlasts the app is the vault's.
    private var unlocked: [String: KeyPayload] = [:]

    func isUnlocked(_ account: DeviceAccount) -> Bool { unlocked[account.address] != nil }

    private let vault: any AccountVault
    private let transport: any HTTPTransport
    private let dataDirectory: URL
    private let defaults: UserDefaults
    /// The open account's keys, for the one thing that needs them whole: writing a backup.
    private var openKeys: KeyPayload?
    private var leftAt: Date?

    /// How long the app may sit in the background before it locks: the web's grace period.
    static let lockGrace: TimeInterval = 120

    init(
        vault: any AccountVault = InMemoryVault(),
        transport: any HTTPTransport = URLSessionTransport(),
        dataDirectory: URL = FileManager.default.temporaryDirectory.appending(path: "dmcn-preview"),
        defaults: UserDefaults = .standard
    ) {
        self.vault = vault
        self.transport = transport
        self.dataDirectory = dataDirectory
        self.defaults = defaults
        theme = ThemePreference(rawValue: defaults.string(forKey: "theme") ?? "") ?? .system
        lockOnLeave = defaults.object(forKey: "lockOnLeave") as? Bool ?? true
    }

    func loadAccounts() async {
        let held = await vault.accounts()
        accounts = held.filter { $0.petitionCode == nil }
        pendingPetition = held.first { $0.petitionCode != nil }
        guard case .starting = phase else { return }
        if !lockOnLeave {
            // With locking off, the accounts left unlocked come back unlocked, and the one that
            // was open opens again.
            for account in accounts {
                if let data = await vault.unlockedKeys(for: account), let keys = try? KeyPayload(serialized: data) {
                    unlocked[account.address] = keys
                }
            }
            let last = defaults.string(forKey: "lastAccount")
            if let account = accounts.first(where: { $0.address == last }), isUnlocked(account) {
                await unlock(account, passphrase: nil)
            }
        }
        if case .starting = phase { phase = .signedOut }
    }

    // MARK: Getting keys onto the device

    /// Opens a backup file. Nothing is kept until `finishImport`.
    /// How a picked backup file opens, so the form asks for the right thing: the passcode made
    /// with a new export, or the passphrase chosen for an older one. Nil for a file that isn't a
    /// backup, which opening it explains.
    nonisolated static func backupProtection(of data: Data) -> BackupFile.Protection? {
        try? BackupFile(parsing: data).protection
    }

    /// `passphrase` is the file's secret, whichever kind the file says it is.
    func openBackup(_ data: Data, passphrase: String, host: String) async throws -> OpenedBackup {
        guard let url = Self.hostURL(host) else { throw AuthError.badHost }
        let contents = try await BackupFile.read(data: data, passphrase: passphrase)
        return OpenedBackup(address: contents.address, host: url, keys: contents.keys)
    }

    /// Proves the keys against the directory, then keeps them. In that order, so a backup for the
    /// wrong server leaves nothing behind.
    func finishImport(_ backup: OpenedBackup, protection: KeyProtection, passphrase: String?) async throws {
        let client = WebHostClient(baseURL: backup.host, transport: transport)
        try await client.importIdentity(backup.keys.accountKeys(address: backup.address))
        let account = DeviceAccount(address: backup.address, host: Self.hostName(backup.host), protection: protection)
        try await keep(backup.keys, for: account, passphrase: passphrase)
        await start(account: account, keys: backup.keys, client: client)
    }

    func register(localPart: String, host: String, protection: KeyProtection, passphrase: String?) async throws {
        guard let url = Self.hostURL(host) else { throw AuthError.badHost }
        let address = "\(localPart)@\(Self.hostName(url))"
        if let problem = validateChosenAddress(address) { throw AuthError.refused(problem) }
        let keys = KeyPayload.generate()
        let client = WebHostClient(baseURL: url, transport: transport)
        _ = try await client.register(keys, address: address)
        let account = DeviceAccount(address: address, host: Self.hostName(url), protection: protection)
        try await keep(keys, for: account, passphrase: passphrase)
        try await client.signIn(keys.accountKeys(address: address))
        await start(account: account, keys: keys, client: client)
    }

    private func keep(_ keys: KeyPayload, for account: DeviceAccount, passphrase: String?) async throws {
        let secret: Data
        switch account.protection {
        case .device:
            secret = keys.serialized()
        case .passphrase:
            guard let passphrase, !passphrase.isEmpty else { throw KeystoreError.passphraseRequired }
            secret = try JSONEncoder().encode(
                try await EncryptedBundle.encrypt(keys.serialized(), passphrase: passphrase))
        }
        try await vault.save(account, secret: secret)
        await loadAccounts()
    }

    // MARK: Asking for a mailbox

    /// How a mailbox is had on `host`, or nil when that can't be told yet. A wrong guess costs
    /// nothing: the form it leads to says what the server refused.
    func signupMode(host: String) async -> SignupMode? {
        guard let url = Self.hostURL(host) else { return nil }
        return try? await WebHostClient(baseURL: url, transport: transport).signupMode()
    }

    /// Files a request for a mailbox and parks the keys under its code. They're encrypted and stored
    /// before the wait starts, so closing the app can't lose what the address will be bound to.
    func requestMailbox(host: String, protection: KeyProtection, passphrase: String?) async throws {
        guard let url = Self.hostURL(host) else { throw AuthError.badHost }
        let keys = KeyPayload.generate()
        let ticket = try await WebHostClient(baseURL: url, transport: transport).createPetition(keys)
        let account = DeviceAccount.petition(
            code: ticket.code, host: Self.hostName(url), protection: protection, expires: ticket.expiresAt)
        try await keep(keys, for: account, passphrase: passphrase)
    }

    /// Asks where the request stands. Stops at an assigned address: claiming unlocks the keys, which
    /// may mean a Face ID prompt, and that should come from a tap, not a timer.
    func checkPetition() async {
        guard let pending = pendingPetition, let code = pending.petitionCode, assignedAddress == nil,
            let url = Self.hostURL(pending.host)
        else { return }
        do {
            let status = try await WebHostClient(baseURL: url, transport: transport).petitionStatus(code: code)
            if case .assigned(let address) = status { assignedAddress = address }
        } catch let error as APIError where error.status == 404 {
            // Expired, or finished elsewhere. Either way this code is spent.
            await cancelPetition()
            authError = error.message
        } catch {
            // A failed check is only a missed check: the next one may answer.
        }
    }

    /// Takes the address the admin assigned: claims it, moves the keys to it, and signs in. The keys
    /// move before signing in, so a failed sign-in leaves an account to unlock, not a lost one.
    func claimPetition(passphrase: String?) async throws {
        guard let pending = pendingPetition, let code = pending.petitionCode, let address = assignedAddress,
            let url = Self.hostURL(pending.host)
        else { return }
        let keys = try await keys(of: pending, passphrase: passphrase)
        let client = WebHostClient(baseURL: url, transport: transport)
        _ = try await client.completePetition(code: code, address: address, keys: keys)
        let account = DeviceAccount(address: address, host: pending.host, protection: pending.protection)
        try await vault.save(account, secret: try await vault.read(pending))
        await vault.remove(pending)
        assignedAddress = nil
        await loadAccounts()
        try await client.signIn(keys.accountKeys(address: address))
        await start(account: account, keys: keys, client: client)
    }

    /// Drops the request and its keys. Nothing was created, so there's nothing else to undo.
    func cancelPetition() async {
        guard let pending = pendingPetition else { return }
        await vault.remove(pending)
        assignedAddress = nil
        await loadAccounts()
    }

    // MARK: Unlocking

    func unlock(_ account: DeviceAccount, passphrase: String?) async {
        guard !isBusy, let url = Self.hostURL(account.host) else { return }
        isBusy = true
        authError = nil
        defer { isBusy = false }
        do {
            // An account unlocked earlier opens on the keys already held, with nothing asked.
            let held = unlocked[account.address]
            let keys = if let held { held } else { try await keys(of: account, passphrase: passphrase) }
            let client = WebHostClient(baseURL: url, transport: transport)
            try await client.signIn(keys.accountKeys(address: account.address))
            await start(account: account, keys: keys, client: client)
        } catch is AccountRekeyedError {
            unlocked[account.address] = nil
            await vault.lock(account)
            lockReason = .rekeyed
        } catch {
            authError = error.localizedDescription
        }
    }

    private func keys(of account: DeviceAccount, passphrase: String?) async throws -> KeyPayload {
        let secret = try await vault.read(account)
        switch account.protection {
        case .device:
            return try KeyPayload(serialized: secret)
        case .passphrase:
            let bundle = try JSONDecoder().decode(EncryptedBundle.self, from: secret)
            return try KeyPayload(serialized: try await bundle.decrypt(passphrase: passphrase ?? ""))
        }
    }

    /// Deletes this device's keys for an account. The picker asks first: it's not signing out.
    func forget(_ account: DeviceAccount) {
        unlocked[account.address] = nil
        Task {
            await vault.remove(account)
            try? FileManager.default.removeItem(at: Self.directory(for: account.address, in: dataDirectory))
            await loadAccounts()
        }
    }

    private func start(account: DeviceAccount, keys: KeyPayload, client: WebHostClient) async {
        // Without a device key the account key still opens a mailbox that has no devices on it,
        // so a keychain that can't be reached costs the proof, not the sign-in. A mailbox that
        // does have devices will refuse this one, and the session is told why so it doesn't
        // send the person off to approve a device that is already approved.
        let deviceKey = try? await vault.deviceKey(for: account)
        await client.use(deviceKey: deviceKey)
        // Signed in, so unlocked: switching away and back asks for nothing.
        unlocked[account.address] = keys
        if !lockOnLeave { try? await vault.keepUnlocked(account, keys: keys.serialized()) }
        defaults.set(account.address, forKey: "lastAccount")
        do {
            let services = try await SessionServices.live(
                host: account.host, client: client, payload: keys, address: account.address,
                directory: Self.directory(for: account.address, in: dataDirectory))
            openKeys = keys
            openMailbox = Self.hostURL(account.host).map { (account, client, $0) }
            // Asking is how a device learns where it stands: one already on the mailbox is told
            // so, and one that's shut out finds out here. A server that can't be asked right now
            // says nothing about this device, so the answer stays unknown and the next open asks.
            // It runs beside the first load and never ahead of it: the mailbox doesn't wait on it.
            let name = deviceName
            let accountKeys = services.keys
            async let standing = try? client.enrolThisDevice(
                accountKeys, name: name, claimFirst: Self.claimsFirstDevice)
            let vault = vault
            let devices = DevicesModel(
                client: client, payload: keys, address: account.address, deviceName: name, defaults: defaults,
                renewDeviceKey: { await client.use(deviceKey: try await vault.renewDeviceKey(for: account)) })
            let session = await start(services, deviceKeyUnreadable: deviceKey == nil, devices: devices)
            let answer = await standing
            // The person may have signed out, or opened another account, while it was asked.
            guard case .signedIn(let open) = phase, open === session else { return }
            deviceEnrolment = answer
            // The list was first read beside the request to join, so it may be from before it.
            if case .enrolled = answer { await devices.load() }
            if answer == .waiting { devices.noteWaiting() }
        } catch {
            authError = error.localizedDescription
        }
    }

    @discardableResult
    func start(
        _ services: SessionServices, deviceKeyUnreadable: Bool = false, devices: DevicesModel? = nil
    ) async -> MailSession {
        lockReason = nil
        authError = nil
        let session = MailSession(
            services: services, deviceKeyUnreadable: deviceKeyUnreadable, devices: devices, preferences: defaults)
        phase = .signedIn(session)
        await session.refresh()
        return session
    }

    // MARK: Getting this device approved

    /// Asks a device already on the account to let this one on (SPEC_EXT_DEVICES §8), and waits
    /// for it. The person's own action: it puts a request in front of every device on the account.
    ///
    /// This device has the account's keys already, so being let on is all it needs. It finds out
    /// by asking the mailbox where it stands. The keys the approving device sends back to the
    /// throwaway address are never read, and are deleted once this device is on.
    func askToPair() {
        guard pairingTask == nil, let open = openMailbox, let keys = openKeys,
            case .signedIn(let session) = phase
        else { return }
        pairing = .asking
        let accountKeys = keys.accountKeys(address: open.account.address)
        pairingTask = Task {
            defer { pairingTask = nil }
            let until: Date
            let request: PairingRequest
            do {
                // A fresh key every time it asks. If the mailbox removed this device, its old
                // key is refused for good, and a device that is shut out can't tell which it is.
                let device = try await vault.renewDeviceKey(for: open.account)
                await open.client.use(deviceKey: device)
                request = try await WebHostClient.askToPair(
                    baseURL: open.url, transport: transport, account: open.account.address,
                    device: device.publicKey, name: deviceName)
                guard !Task.isCancelled else { return }
                until = request.expiresAt
                pairing = .waiting(code: request.code, until: until)
            } catch {
                if !Task.isCancelled { pairing = .failed("The request couldn't be sent. Try again in a moment.") }
                return
            }
            while Date() < until {
                try? await Task.sleep(for: pairingPollInterval)
                guard !Task.isCancelled else { return }
                // Never as the first device: this is a mailbox that has devices already.
                let standing = try? await open.client.enrolThisDevice(accountKeys, claimFirst: false)
                guard !Task.isCancelled else { return }
                if case .enrolled = standing {
                    deviceEnrolment = standing
                    await request.discardAnswer()
                    // The code stays up until the mail is there to take its place.
                    await session.refresh()
                    if !Task.isCancelled { pairing = nil }
                    return
                }
            }
            pairing = .failed("That code has run out. Ask again for a new one.")
        }
    }

    /// Stops waiting on a request. The request itself lapses by itself within minutes.
    func stopPairing() {
        pairingTask?.cancel()
        pairingTask = nil
        pairing = nil
    }

    /// Signs in to an in-memory account holding one of every state a screen can show. In release
    /// builds too: it is how someone with no account, an app reviewer among them, sees the app.
    /// Nothing in it reaches a server.
    func exploreSampleMail() async {
        do {
            await start(SessionServices.sample(try await SampleAccount()))
        } catch {
            authError = "Couldn't set up the sample mail: \(error.localizedDescription)"
        }
    }

    // MARK: Leaving

    /// Locks the open account: its keys are dropped, and unlocking it asks again. Other accounts
    /// that are unlocked stay so.
    func signOut() async {
        if let open = openMailbox?.account {
            unlocked[open.address] = nil
            await vault.lock(open)
        }
        await showAccounts()
    }

    /// Closes the open mailbox and goes to the picker, leaving every unlocked account unlocked.
    /// Drops everything decrypted first; telling the host can wait on the network.
    func showAccounts() async {
        guard case .signedIn(let session) = phase else { return }
        await session.putAwayDraft()
        phase = .signedOut
        openKeys = nil
        deviceEnrolment = nil
        openMailbox = nil
        pairingTask?.cancel()
        pairingTask = nil
        pairing = nil
        await loadAccounts()
        await session.close()
    }

    /// Opens another account. One that is unlocked already opens straight away, and the one
    /// being left stays unlocked. Otherwise its unlock is on the picker, and that's where this
    /// leaves the person.
    func switchTo(_ account: DeviceAccount) async {
        guard isUnlocked(account), case .signedIn(let leaving) = phase else {
            await showAccounts()
            return
        }
        // The mailbox being left stays on screen until the other one is ready to take its
        // place, so the picker never shows in between.
        await leaving.putAwayDraft()
        pairingTask?.cancel()
        pairingTask = nil
        pairing = nil
        deviceEnrolment = nil
        await unlock(account, passphrase: nil)
        if case .signedIn(let now) = phase, now !== leaving {
            await leaving.close()
        } else {
            // It couldn't be opened. The picker is where the reason is shown.
            await showAccounts()
        }
    }

    /// The app left the foreground. A quick glance elsewhere doesn't lock it; a longer stay does.
    func didLeave(at date: Date = Date()) {
        leftAt = date
    }

    /// Back in the foreground. Away long enough, it locks; otherwise the open mailbox is looked at
    /// again, since mail may have come while the app was away (#29).
    func didReturn(at date: Date = Date()) async {
        guard let left = leftAt else { return }
        leftAt = nil
        if lockOnLeave, date.timeIntervalSince(left) >= Self.lockGrace {
            // Every account, not only the open one, and also when the picker is what was left open.
            unlocked.removeAll()
            guard case .signedIn = phase else { return }
            await showAccounts()
            lockReason = .locked
            return
        }
        if case .signedIn(let session) = phase { await session.refresh() }
    }

    /// The open account's keys as a file, under a passcode made here. The same file the web
    /// client exports, and each call makes a new passcode: a file never shares one with another.
    func exportKey() throws -> KeyExport {
        guard case .signedIn(let session) = phase, let openKeys else { throw AuthError.noKeys }
        let passcode = Passcode.generate()
        let data = try BackupFile.make(address: session.address, keys: openKeys, passcode: passcode)
        return KeyExport(
            passcode: passcode, data: data, filename: "dmcn-keystore-\(Self.fileSafe(session.address)).json")
    }

    // MARK: Addresses

    private static func directory(for address: String, in base: URL) -> URL {
        base.appending(path: fileSafe(address), directoryHint: .isDirectory)
    }

    private static func fileSafe(_ address: String) -> String {
        String(address.map { $0.isASCII && ($0.isLetter || $0.isNumber || "._@-".contains($0)) ? $0 : "_" })
    }

    private static func hostName(_ url: URL) -> String {
        url.host(percentEncoded: false) ?? url.absoluteString
    }

    /// `mail.example.org`, or a pasted `https://mail.example.org/`, as the host's base URL.
    /// Debug builds also take `http://` to this machine, for a dmcnd running locally in dev mode.
    static func hostURL(_ input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        // Both lowercased: neither cares about case, and `HTTP://LOCALHOST` is still this machine.
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
            var host = url.host(percentEncoded: true)?.lowercased(), !host.isEmpty,
            scheme == "https" || (scheme == "http" && allowsPlainHTTP(to: host))
        else { return nil }
        // An IPv6 literal comes back from host() without its brackets, and the URL needs them.
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        return URL(string: "\(scheme)://\(host)\(url.port.map { ":\($0)" } ?? "")/")
    }

    /// Plain HTTP never leaves this machine, and never ships: a release build always says no.
    private static func allowsPlainHTTP(to host: String) -> Bool {
        #if DEBUG
            ["localhost", "127.0.0.1", "::1"].contains(host)
        #else
            false
        #endif
    }
}

enum AuthError: LocalizedError {
    case badHost, noKeys, refused(String)

    var errorDescription: String? {
        switch self {
        case .badHost: "That server address doesn't look right."
        case .noKeys: "There are no keys to back up in this session."
        case .refused(let reason): reason
        }
    }
}
