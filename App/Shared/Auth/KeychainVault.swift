import DMCNKit
import Foundation
import LocalAuthentication
import Security

/// Accounts' secrets in the Keychain, this device only, never in a backup or iCloud. The list of
/// accounts itself holds nothing secret, so it sits in user defaults, where reading it needs no
/// prompt: the picker can show who's here before anyone unlocks.
struct KeychainVault: AccountVault {
    private static let service = "org.dmcn.app.keys"
    private static let deviceKeyService = "org.dmcn.app.device-keys"
    private static let unlockedService = "org.dmcn.app.unlocked-keys"
    private static let indexKey = "accounts"

    func accounts() async -> [DeviceAccount] {
        guard let data = UserDefaults.standard.data(forKey: Self.indexKey) else { return [] }
        return (try? JSONDecoder().decode([DeviceAccount].self, from: data)) ?? []
    }

    func save(_ account: DeviceAccount, secret: Data) async throws {
        var query = Self.query(account.address)
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = secret
        switch account.protection {
        case .device:
            // A key that needs presence every time, and is gone if the passcode is ever removed.
            var error: Unmanaged<CFError>?
            guard
                let access = SecAccessControlCreateWithFlags(
                    nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, &error)
            else { throw KeychainError(status: errSecParam) }
            query[kSecAttrAccessControl as String] = access
        case .passphrase:
            query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        }
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        var all = await accounts().filter { $0.address != account.address }
        all.append(account)
        UserDefaults.standard.set(try JSONEncoder().encode(all), forKey: Self.indexKey)
    }

    func read(_ account: DeviceAccount) async throws -> Data {
        // Off the main actor: this call blocks for as long as the system prompt is up.
        try await Task.detached {
            var query = Self.query(account.address)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            let context = LAContext()
            context.localizedReason = "Unlock \(account.address)"
            query[kSecUseAuthenticationContext as String] = context
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
            return data
        }.value
    }

    func remove(_ account: DeviceAccount) async {
        // The device key stays (`AccountVault.remove`).
        SecItemDelete(Self.query(account.address) as CFDictionary)
        await lock(account)
        let all = await accounts().filter { $0.address != account.address }
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: Self.indexKey)
    }

    /// No presence check on this one: it signs every mailbox request, and it's worth nothing
    /// without the account's key, which has its own protection. This device only, like the rest.
    func deviceKey(for account: DeviceAccount) async throws -> any DeviceKey {
        var query = Self.deviceKeyQuery(account.address)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let found = SecItemCopyMatching(query as CFDictionary, &result)
        if found == errSecSuccess, let seed = result as? Data { return try SoftwareDeviceKey(seed: seed) }
        // Only a missing key is replaced. Any other failure may be a key that can't be read right
        // now, and a new one in its place would be a device the mailbox has never seen.
        guard found == errSecItemNotFound else { throw KeychainError(status: found) }
        let key = SoftwareDeviceKey()
        var item = Self.deviceKeyQuery(account.address)
        item[kSecValueData as String] = key.seed
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        if added == errSecDuplicateItem {
            // Another call made the key between the read and this write. That one is the key.
            let again = SecItemCopyMatching(query as CFDictionary, &result)
            guard again == errSecSuccess, let seed = result as? Data else { throw KeychainError(status: again) }
            return try SoftwareDeviceKey(seed: seed)
        }
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        return key
    }

    func renewDeviceKey(for account: DeviceAccount) async throws -> any DeviceKey {
        let key = SoftwareDeviceKey()
        let changed = SecItemUpdate(
            Self.deviceKeyQuery(account.address) as CFDictionary, [kSecValueData as String: key.seed] as CFDictionary)
        if changed == errSecSuccess { return key }
        guard changed == errSecItemNotFound else { throw KeychainError(status: changed) }
        var item = Self.deviceKeyQuery(account.address)
        item[kSecValueData as String] = key.seed
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
        return key
    }

    /// No presence check and no passphrase, by the person's choice. Still this device only, never
    /// in a backup, and unreadable while the device is locked.
    func keepUnlocked(_ account: DeviceAccount, keys: Data) async throws {
        var item = Self.unlockedQuery(account.address)
        SecItemDelete(item as CFDictionary)
        item[kSecValueData as String] = keys
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(item as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
    }

    func unlockedKeys(for account: DeviceAccount) async -> Data? {
        var query = Self.unlockedQuery(account.address)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    func lock(_ account: DeviceAccount) async {
        SecItemDelete(Self.unlockedQuery(account.address) as CFDictionary)
    }

    private static func unlockedQuery(_ address: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: unlockedService,
            kSecAttrAccount as String: address.lowercased(),
        ]
    }

    private static func deviceKeyQuery(_ address: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: deviceKeyService,
            kSecAttrAccount as String: address.lowercased(),
        ]
    }

    private static func query(_ address: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: address,
        ]
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
        switch status {
        case errSecUserCanceled, errSecAuthFailed: "Unlocking was cancelled."
        case errSecItemNotFound: VaultError.missing.errorDescription
        default: "This device couldn't reach its keychain (\(status))."
        }
    }
}

extension KeyProtection {
    /// Whether this device can ask for a biometric or its passcode at all.
    static var deviceAuthAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// What the choice is called on this device.
    static var deviceAuthName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Device passcode"
        }
    }

    static var preferred: KeyProtection { deviceAuthAvailable ? .device : .passphrase }
}
