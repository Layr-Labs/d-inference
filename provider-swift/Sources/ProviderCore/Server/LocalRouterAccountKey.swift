import CryptoKit
import Foundation
import LocalAuthentication
import Security
import notify

/// The owner's account API key and the coordinator origin (scheme, host and effective port) it was checked with when
/// `route key` saved it. The router sends the key to that origin only.
public struct LocalRouterAccountKey: Sendable, Equatable {
    public let secret: String
    /// nil for a key saved without one (before keys recorded it, or whose record doesn't match it): such a key goes
    /// nowhere until `route key` saves it again.
    public let issuer: AuthTokenStore.Origin?

    public init(secret: String, issuer: AuthTokenStore.Origin?) {
        self.secret = secret
        self.issuer = issuer
    }

    /// Whether the key may be sent to `url`: its recorded coordinator has the same origin.
    public func issued(to url: URL) -> Bool {
        issuer != nil && AuthTokenStore.normalizedOrigin(of: url) == issuer
    }
}

/// Where the local router keeps the owner's account API key: the one credential that lets this Mac's local API pass
/// a request on to the owner's other Macs (`X-Darkbloom-Route: self`) or the network (`prefer`).
///
/// The key never leaves this store except as the `Authorization` header of the router's own upstream request. It is
/// never printed, logged, written to `local.json` or the TOML, or put in a response; errors carry no key characters.
public protocol LocalRouterAccountKeyStore: Sendable {
    /// The saved key and its coordinator; nil when no key is saved.
    func load() throws -> LocalRouterAccountKey?
    /// Saves `key` for the coordinator at `issuer`, replacing any saved one.
    func save(_ key: String, issuer: AuthTokenStore.Origin) throws
    /// Removes the saved key. Removing nothing is not an error.
    func remove() throws
}

/// The record that binds a saved key to its coordinator. It names the key by its SHA-256, so a record left from an
/// earlier key (an older build saving a new key changes only the key) never applies to another.
struct LocalRouterAccountKeyIssuer: Codable, Equatable {
    let issuer: AuthTokenStore.Origin
    let keySHA256: String

    init(issuer: AuthTokenStore.Origin, key: String) {
        self.issuer = issuer
        keySHA256 = Self.digest(key)
    }

    /// The record as the Keychain item holds it.
    var record: String {
        // Encoding two strings and an integer cannot fail.
        String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self)
    }

    /// The coordinator `record` names for `key`; nil when it is unreadable or names another key.
    static func issuer(in record: String, for key: String) -> AuthTokenStore.Origin? {
        guard let value = try? JSONDecoder().decode(Self.self, from: Data(record.utf8)),
              value.keySHA256 == digest(key) else { return nil }
        return value.issuer
    }

    private static func digest(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum LocalRouterAccountKeyError: Error, Equatable, CustomStringConvertible {
    /// A Keychain call failed; the status only, never the item's data.
    case keychain(operation: String, status: OSStatus)

    public var description: String {
        switch self {
        case .keychain(let operation, let status):
            return "the Keychain could not \(operation) the account key (OSStatus \(status))"
        }
    }
}

/// The account key in the macOS Keychain, as a generic password that stays on this Mac (never synchronised).
///
/// Signed builds keep it in the data-protection Keychain under the current epoch's access group.
/// The legacy login keychain can still be read by builds without the entitlement.
public struct KeychainLocalRouterAccountKeyStore: LocalRouterAccountKeyStore {
    public static let defaultService = BuildEnvironment.current.keychainServicePrefix + ".route"
    public static let defaultAccount = "account-api-key"

    public let service: String
    public let account: String
    public let accessGroup: String
    /// The item beside the key that records its coordinator (`LocalRouterAccountKeyIssuer`).
    var issuerAccount: String { account + "-issuer" }

    /// The Darwin notification posted when the key is saved or removed, so a running local API, which keeps the key in
    /// memory, reads it again: one per identity, `<keychain prefix>.route-key-changed` for the default service.
    public var changeNotification: String { service + "-key-changed" }

    /// The `SecItem` calls; a fake in tests.
    let calls: KeychainItemCalls

    public init(service: String = Self.defaultService, account: String = Self.defaultAccount,
                accessGroup: String = KeychainAccessGroup.ownKeys()) {
        self.init(service: service, account: account, accessGroup: accessGroup, calls: .system)
    }

    init(service: String, account: String, accessGroup: String = KeychainAccessGroup.ownKeys(), calls: KeychainItemCalls) {
        self.service = service
        self.account = account
        self.accessGroup = accessGroup
        self.calls = calls
    }

    /// The key and the coordinator its record names. A key without a matching record (one an older build saved, or a
    /// copy migrated from an older location) has no coordinator.
    public func load() throws -> LocalRouterAccountKey? {
        guard let key = try loadKey() else { return nil }
        let issuer = try readIssuerRecord().flatMap { LocalRouterAccountKeyIssuer.issuer(in: $0, for: key) }
        return LocalRouterAccountKey(secret: key, issuer: issuer)
    }

    /// Reads the current epoch first. An entitled build can migrate an older item if the current one is absent.
    /// Neither a data-protection read nor a legacy login-keychain read may present an authentication dialog.
    private func loadKey() throws -> String? {
        let primary = identity(dataProtection: true, accessGroup: accessGroup, account: account)
        let (status, key) = read(primary)
        switch status {
        case errSecSuccess:
            return key
        case errSecMissingEntitlement:
            return try readLegacy(migrateTo: nil)
        case errSecItemNotFound:
            break
        default:
            throw LocalRouterAccountKeyError.keychain(operation: "read", status: status)
        }

        if accessGroup != KeychainAccessGroup.shared {
            let shared = identity(dataProtection: true, accessGroup: KeychainAccessGroup.shared, account: account)
            let (status, key) = read(shared)
            switch status {
            case errSecSuccess:
                return key.flatMap { migrate($0, from: shared, to: primary) }
            case errSecItemNotFound, errSecMissingEntitlement:
                break
            default:
                throw LocalRouterAccountKeyError.keychain(operation: "read", status: status)
            }
        }
        return try? readLegacy(migrateTo: primary)
    }

    /// The coordinator record, read in the current epoch only: only a build that writes the record saves keys, always
    /// there. nil when there is none, or this build can't use the data-protection Keychain.
    private func readIssuerRecord() throws -> String? {
        let (status, record) = read(identity(dataProtection: true, accessGroup: accessGroup, account: issuerAccount))
        switch status {
        case errSecSuccess: return record
        case errSecItemNotFound, errSecMissingEntitlement: return nil
        default: throw LocalRouterAccountKeyError.keychain(operation: "read", status: status)
        }
    }

    private func read(_ identity: [String: Any]) -> (OSStatus, String?) {
        var query = identity
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if query[kSecUseDataProtectionKeychain as String] as? Bool == true {
            let context = LAContext()
            context.interactionNotAllowed = true
            if context.interactionNotAllowed {
                query[kSecUseAuthenticationContext as String] = context
            } else {
                // LocalAuthentication can be unavailable, while Security still accepts the query.
                query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            }
        }
        let (status, data) = calls.copyMatching(query)
        let key = data.flatMap { String(data: $0, encoding: .utf8) }
        return (status, key?.isEmpty == false ? key : nil)
    }

    private func readLegacy(migrateTo primary: [String: Any]?) throws -> String? {
        try withoutAskingTheUser {
            let legacy = identity(dataProtection: false, accessGroup: accessGroup, account: account)
            let (status, key) = read(legacy)
            switch status {
            case errSecSuccess:
                guard let primary, let key else { return key }
                return migrate(key, from: legacy, to: primary)
            case errSecItemNotFound:
                return nil
            default:
                throw LocalRouterAccountKeyError.keychain(operation: "read", status: status)
            }
        }
    }

    private func migrate(_ key: String, from fallback: [String: Any], to primary: [String: Any]) -> String? {
        guard accessGroup != KeychainAccessGroup.shared else { return key }
        // A concurrent save in the current epoch must keep its newer value.
        switch calls.add(item(primary, data: Data(key.utf8), label: Self.keyLabel)) {
        case errSecSuccess:
            _ = calls.delete(fallback)
        case errSecDuplicateItem:
            let (status, current) = read(primary)
            return status == errSecSuccess ? current : nil
        default:
            break
        }
        return key
    }

    /// Saves the key and its coordinator record in the current epoch and posts `changeNotification`. The record goes
    /// first, so a key is never read with a record it wasn't saved with; if the key then can't be written, the previous
    /// record is put back and nothing changes.
    public func save(_ key: String, issuer: AuthTokenStore.Origin) throws {
        guard accessGroup != KeychainAccessGroup.shared else {
            throw LocalRouterAccountKeyError.keychain(operation: "save", status: errSecMissingEntitlement)
        }
        let previous = try? readIssuerRecord()
        try saveItem(LocalRouterAccountKeyIssuer(issuer: issuer, key: key).record, account: issuerAccount,
                     label: Self.issuerLabel)
        do {
            try saveItem(key, account: account, label: Self.keyLabel)
        } catch {
            if let previous {
                try? saveItem(previous, account: issuerAccount, label: Self.issuerLabel)
            } else {
                _ = calls.delete(identity(dataProtection: true, accessGroup: accessGroup, account: issuerAccount))
            }
            throw error
        }
        calls.announceChange(changeNotification)
    }

    private static let keyLabel = "Darkbloom account API key (local router)"
    private static let issuerLabel = "Darkbloom account API key coordinator (local router)"

    private func saveItem(_ value: String, account: String, label: String) throws {
        let query = identity(dataProtection: true, accessGroup: accessGroup, account: account)
        let data = Data(value.utf8)
        let attributes = [kSecValueData as String: data]
        var status = calls.update(query, attributes)
        if status == errSecItemNotFound {
            status = calls.add(item(query, data: data, label: label))
            if status == errSecDuplicateItem { status = calls.update(query, attributes) }
        }
        guard status == errSecSuccess else {
            throw LocalRouterAccountKeyError.keychain(operation: "save", status: status)
        }
    }

    /// Removes the current-epoch key and its coordinator record, and clears legacy copies on a best-effort basis.
    public func remove() throws {
        _ = calls.delete(identity(dataProtection: true, accessGroup: accessGroup, account: issuerAccount))
        let status = calls.delete(identity(dataProtection: true, accessGroup: accessGroup, account: account))
        if accessGroup != KeychainAccessGroup.shared {
            _ = calls.delete(identity(dataProtection: true, accessGroup: KeychainAccessGroup.shared, account: account))
        }
        _ = calls.delete(identity(dataProtection: false, accessGroup: accessGroup, account: account))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw LocalRouterAccountKeyError.keychain(operation: "remove", status: status)
        }
        calls.announceChange(changeNotification)
    }

    private func item(_ identity: [String: Any], data: Data, label: String) -> [String: Any] {
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = label
        return item
    }

    private func identity(dataProtection: Bool, accessGroup: String, account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// One login-keychain read at a time turns the switch off, as it is the whole process's.
    private static let userInteractionSwitch = NSLock()

    /// Runs `read` with the legacy keychain's switch for asking the user off, then puts back what was set. A switch
    /// that can't be read or turned off means no read. The current-epoch read never needs the switch.
    private func withoutAskingTheUser<T>(_ read: () throws -> T) throws -> T {
        try Self.userInteractionSwitch.withLock {
            let (status, allowed) = calls.userInteractionAllowed()
            guard status == errSecSuccess else {
                throw LocalRouterAccountKeyError.keychain(operation: "read", status: status)
            }
            if allowed {
                let turnedOff = calls.setUserInteractionAllowed(false)
                guard turnedOff == errSecSuccess else {
                    throw LocalRouterAccountKeyError.keychain(operation: "read", status: turnedOff)
                }
            }
            defer { if allowed { _ = calls.setUserInteractionAllowed(true) } }
            return try read()
        }
    }
}

/// The calls the Keychain store makes (the four `SecItem` calls, the legacy keychain's switch for asking the user, and
/// the change notification), so tests can run its logic (the fallback, the attributes) against a fake instead of a
/// real Keychain.
struct KeychainItemCalls: Sendable {
    var copyMatching: @Sendable ([String: Any]) -> (OSStatus, Data?)
    var add: @Sendable ([String: Any]) -> OSStatus
    var update: @Sendable ([String: Any], [String: Any]) -> OSStatus
    var delete: @Sendable ([String: Any]) -> OSStatus
    /// The legacy keychain's process-wide switch for asking the user, and setting it. Deprecated, but the only one
    /// legacy (login keychain) items follow: the query's UI keys apply to the data-protection keychain only
    /// (`SecItem.h`).
    var userInteractionAllowed: @Sendable () -> (OSStatus, Bool)
    var setUserInteractionAllowed: @Sendable (Bool) -> OSStatus
    /// Posts a Darwin notification (`notify_post`).
    var announceChange: @Sendable (String) -> Void

    static let system = KeychainItemCalls(
        copyMatching: { query in
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            return (status, result as? Data)
        },
        add: { SecItemAdd($0 as CFDictionary, nil) },
        update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
        delete: { SecItemDelete($0 as CFDictionary) },
        userInteractionAllowed: {
            var allowed: DarwinBoolean = true
            let status = SecKeychainGetUserInteractionAllowed(&allowed)
            return (status, allowed.boolValue)
        },
        setUserInteractionAllowed: { SecKeychainSetUserInteractionAllowed($0) },
        announceChange: { _ = notify_post($0) })
}

/// An account key held in memory: tests, and callers that must not touch the Keychain.
public final class InMemoryLocalRouterAccountKeyStore: LocalRouterAccountKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: LocalRouterAccountKey?

    /// `issuer`: the coordinator the key was saved for; nil for a key without one.
    public init(_ key: String? = nil, issuer: AuthTokenStore.Origin? = nil) {
        self.key = key.map { LocalRouterAccountKey(secret: $0, issuer: issuer) }
    }

    public func load() throws -> LocalRouterAccountKey? { lock.withLock { key } }
    public func save(_ key: String, issuer: AuthTokenStore.Origin) throws {
        lock.withLock { self.key = LocalRouterAccountKey(secret: key, issuer: issuer) }
    }
    public func remove() throws { lock.withLock { key = nil } }
}

/// What a saved account key may look like: the rules `darkbloom route key` checks before it saves one.
public enum LocalRouterAccountKeyFormat {
    public static let maximumLength = 512

    /// Why `key` cannot be an account key, in plain words; nil when it can be one.
    public static func refusal(_ key: String) -> String? {
        if key.isEmpty { return "no key was given" }
        if key.count > maximumLength { return "that is longer than any Darkbloom API key" }
        if key.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value >= 0x7F }) {
            return "an API key has no spaces, line breaks or non-ASCII characters"
        }
        if key.hasPrefix(LocalEndpoint.tokenPrefix) {
            return "that is this Mac's local API key; use an account API key from the Darkbloom console"
        }
        return nil
    }
}
