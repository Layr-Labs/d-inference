import Foundation
import LocalAuthentication
import Security
import notify

/// Where the local router keeps the owner's account API key: the one credential that lets this Mac's local API pass
/// a request on to the owner's other Macs (`X-Darkbloom-Route: self`) or the network (`prefer`).
///
/// The key never leaves this store except as the `Authorization` header of the router's own upstream request. It is
/// never printed, logged, written to `local.json` or the TOML, or put in a response; errors carry no key characters.
public protocol LocalRouterAccountKeyStore: Sendable {
    /// The saved key; nil when none is saved.
    func load() throws -> String?
    /// Saves `key`, replacing any saved one.
    func save(_ key: String) throws
    /// Removes the saved key. Removing nothing is not an error.
    func remove() throws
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

    /// Reads the current epoch first. An entitled build can migrate an older item if the current one is absent.
    /// Neither a data-protection read nor a legacy login-keychain read may present an authentication dialog.
    public func load() throws -> String? {
        let primary = identity(dataProtection: true, accessGroup: accessGroup)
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
            let shared = identity(dataProtection: true, accessGroup: KeychainAccessGroup.shared)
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
            let legacy = identity(dataProtection: false, accessGroup: accessGroup)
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
        switch calls.add(item(primary, data: Data(key.utf8))) {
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

    /// Saves the key in the current epoch and posts `changeNotification`.
    public func save(_ key: String) throws {
        guard accessGroup != KeychainAccessGroup.shared else {
            throw LocalRouterAccountKeyError.keychain(operation: "save", status: errSecMissingEntitlement)
        }
        let query = identity(dataProtection: true, accessGroup: accessGroup)
        let data = Data(key.utf8)
        let attributes = [kSecValueData as String: data]
        var status = calls.update(query, attributes)
        if status == errSecItemNotFound {
            status = calls.add(item(query, data: data))
            if status == errSecDuplicateItem { status = calls.update(query, attributes) }
        }
        guard status == errSecSuccess else {
            throw LocalRouterAccountKeyError.keychain(operation: "save", status: status)
        }
        calls.announceChange(changeNotification)
    }

    /// Removes the current-epoch key and clears legacy copies on a best-effort basis.
    public func remove() throws {
        let status = calls.delete(identity(dataProtection: true, accessGroup: accessGroup))
        if accessGroup != KeychainAccessGroup.shared {
            _ = calls.delete(identity(dataProtection: true, accessGroup: KeychainAccessGroup.shared))
        }
        _ = calls.delete(identity(dataProtection: false, accessGroup: accessGroup))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw LocalRouterAccountKeyError.keychain(operation: "remove", status: status)
        }
        calls.announceChange(changeNotification)
    }

    private func item(_ identity: [String: Any], data: Data) -> [String: Any] {
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecAttrLabel as String] = "Darkbloom account API key (local router)"
        return item
    }

    private func identity(dataProtection: Bool, accessGroup: String) -> [String: Any] {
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
    private var key: String?

    public init(_ key: String? = nil) { self.key = key }

    public func load() throws -> String? { lock.withLock { key } }
    public func save(_ key: String) throws { lock.withLock { self.key = key } }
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
