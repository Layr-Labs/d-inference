import Foundation
import LocalAuthentication
import Security
import Testing
@testable import ProviderCore

/// The account key store. The Keychain round trip runs only with `DARKBLOOM_TEST_KEYCHAIN=1`, under a service name
/// of its own (never an install's `.route` item), and removes what it made.
@Suite("Local router account key")
struct LocalRouterAccountKeyTests {
    static let coordinator = AuthTokenStore.normalizedOrigin(of: "https://coordinator.invalid")!
    static let other = AuthTokenStore.normalizedOrigin(of: "https://other-coordinator.invalid")!

    static func key(_ secret: String, issuer: AuthTokenStore.Origin? = nil) -> LocalRouterAccountKey {
        LocalRouterAccountKey(secret: secret, issuer: issuer)
    }

    @Test func eachInstallKeepsItsKeyUnderItsOwnService() {
        #expect(KeychainLocalRouterAccountKeyStore.defaultService
            == BuildEnvironment.current.keychainServicePrefix + ".route")
        #expect(KeychainLocalRouterAccountKeyStore.defaultAccount == "account-api-key")
    }

    @Test func theInMemoryStoreSavesReplacesAndRemoves() throws {
        let store = InMemoryLocalRouterAccountKeyStore()
        #expect(try store.load() == nil)
        try store.save("sk-one", issuer: Self.other)
        try store.save("sk-two", issuer: Self.coordinator)
        #expect(try store.load() == Self.key("sk-two", issuer: Self.coordinator))
        try store.remove()
        try store.remove()
        #expect(try store.load() == nil)
    }

    @Test func aKeychainFailureNamesNoKey() {
        let error = LocalRouterAccountKeyError.keychain(operation: "read", status: errSecInteractionNotAllowed)
        #expect(error.description == "the Keychain could not read the account key (OSStatus \(errSecInteractionNotAllowed))")
    }

    // MARK: - The Keychain store's own logic, behind a fake (no real Keychain call)

    @Test func anUnentitledBuildCanReadAnExistingLoginKeyButCannotWriteOne() throws {
        let keychain = FakeKeychain(entitled: false)
        keychain.loginItems["svc.test/acct"] = Data("sk-legacy".utf8)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        // An older build saved it, with no coordinator: it is read, but goes nowhere.
        #expect(try store.load() == Self.key("sk-legacy"))
        #expect(throws: LocalRouterAccountKeyError.keychain(operation: "save", status: errSecMissingEntitlement)) {
            try store.save("sk-new", issuer: Self.coordinator)
        }
        #expect(keychain.log == ["copy dp", "copy login", "copy dp", "copy dp", "update dp"])
        #expect(keychain.loginItems["svc.test/acct"] == Data("sk-legacy".utf8))
        #expect(keychain.dataProtectionItems.isEmpty && keychain.sharedItems.isEmpty)
    }

    @Test func explicitSharedGroupCannotBeUsedForNewWrites() {
        let keychain = FakeKeychain(entitled: true)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct",
            accessGroup: KeychainAccessGroup.shared, calls: keychain.calls)
        #expect(throws: LocalRouterAccountKeyError.self) { try store.save("sk-new", issuer: Self.coordinator) }
        #expect(keychain.log.isEmpty)
    }

    @Test func aPrimaryMissTriesSharedFirstAndMigratesAfterAWrite() throws {
        let keychain = FakeKeychain(entitled: true)
        let item = "svc.test/acct"
        let key = Data("sk-shared".utf8)
        keychain.sharedItems[item] = key
        keychain.loginItems[item] = Data("sk-login".utf8)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == Self.key("sk-shared"))
        #expect(keychain.dataProtectionItems[item] == key)
        #expect(keychain.sharedItems.isEmpty)
        #expect(keychain.log == ["copy dp", "copy shared", "add dp", "delete shared", "copy dp"])
        #expect(keychain.switchReads == 0)
    }

    @Test func anEntitledBuildMigratesTheLoginKeyWithoutPrompting() throws {
        let keychain = FakeKeychain(entitled: true)
        let key = Data("sk-login".utf8)
        keychain.loginItems["svc.test/acct"] = key
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == Self.key("sk-login"))
        #expect(keychain.dataProtectionItems["svc.test/acct"] == key)
        #expect(keychain.loginItems.isEmpty)
        #expect(keychain.reads.map(\.keychain) == ["dp", "shared", "login", "dp"])
        #expect(keychain.switchChanges == [false, true])
    }

    @Test func failedMigrationKeepsTheLegacyItem() throws {
        let keychain = FakeKeychain(entitled: true)
        keychain.addFailure = errSecAuthFailed
        keychain.sharedItems["svc.test/acct"] = Data("sk-shared".utf8)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == Self.key("sk-shared"))
        #expect(keychain.sharedItems["svc.test/acct"] != nil)
        #expect(keychain.log == ["copy dp", "copy shared", "add dp", "copy dp"])
    }

    @Test func aConcurrentSaveTakesPrecedenceOverALegacyKey() throws {
        let keychain = FakeKeychain(entitled: true)
        let item = "svc.test/acct"
        keychain.competingKey = Data("sk-newer".utf8)
        keychain.sharedItems[item] = Data("sk-shared".utf8)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == Self.key("sk-newer"))
        #expect(keychain.sharedItems[item] != nil)
        #expect(keychain.log == ["copy dp", "copy shared", "add dp", "copy dp", "copy dp"])
    }

    @Test func anEntitledBuildIgnoresUnreadableLegacyItems() throws {
        let keychain = FakeKeychain(entitled: true)
        keychain.loginItems["svc.test/acct"] = Data("sk-login".utf8)
        keychain.loginNeedsApproval = true
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == nil)
        #expect(keychain.reads.map(\.keychain) == ["dp", "shared", "login"])
        #expect(keychain.prompts == 0)
    }

    @Test func aSignedBuildKeepsTheKeyInTheDataProtectionKeychainOnly() throws {
        let keychain = FakeKeychain(entitled: true)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        try store.save("sk-fake", issuer: Self.coordinator)
        #expect(try store.load() == Self.key("sk-fake", issuer: Self.coordinator))
        #expect(keychain.dataProtectionItems["svc.test/acct"] == Data("sk-fake".utf8))
        #expect(keychain.dataProtectionItems["svc.test/acct-issuer"] != nil)
        #expect(!keychain.log.contains { $0.hasSuffix("login") })
    }

    @Test func aNewItemStaysOnThisMacUnsynchronisedAndLabelled() throws {
        let keychain = FakeKeychain(entitled: true)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        try store.save("sk-fake", issuer: Self.coordinator)
        // The coordinator record first, then the key, each its own item with the same protection.
        #expect(keychain.added.map { $0[kSecAttrAccount as String] as? String } == ["acct-issuer", "acct"])
        #expect(keychain.added.map { $0[kSecAttrLabel as String] as? String }
            == ["Darkbloom account API key coordinator (local router)", "Darkbloom account API key (local router)"])
        for added in keychain.added {
            #expect(added[kSecClass as String] as? String == kSecClassGenericPassword as String)
            #expect(added[kSecAttrService as String] as? String == "svc.test")
            #expect(added[kSecAttrSynchronizable as String] as? Bool == false)
            #expect(added[kSecAttrAccessible as String] as? String == kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            #expect(added[kSecUseDataProtectionKeychain as String] as? Bool == true)
            #expect(added[kSecAttrAccessGroup as String] as? String == KeychainAccessGroup.ownKeys())
        }
        // A second save updates both items in place.
        try store.save("sk-fake-2", issuer: Self.other)
        #expect(keychain.added.count == 2 && keychain.log.suffix(2) == ["update dp", "update dp"])
    }

    @Test func aPrimaryReadOrWriteErrorDoesNotUseAnyFallback() throws {
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecNotAvailable] {
            let keychain = FakeKeychain(entitled: true, failing: status)
            let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
            #expect(throws: LocalRouterAccountKeyError.keychain(operation: "read", status: status)) { try store.load() }
            #expect(throws: LocalRouterAccountKeyError.keychain(operation: "save", status: status)) {
                try store.save("k", issuer: Self.coordinator)
            }
            #expect(keychain.log == ["copy dp", "copy dp", "update dp"])
            #expect(throws: LocalRouterAccountKeyError.keychain(operation: "remove", status: status)) { try store.remove() }
            #expect(keychain.log.suffix(3) == ["delete dp", "delete shared", "delete login"])
        }
    }

    @Test func anEmptyItemReadsAsNoKey() throws {
        let keychain = FakeKeychain(entitled: true)
        keychain.dataProtectionItems["svc.test/acct"] = Data()
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == nil)
        try store.remove()
        try store.remove()
    }

    // MARK: - A read never waits on a Keychain dialog

    /// A login-keychain item this build may not read without approval (an ad-hoc rebuild changes the binary the item
    /// trusts) would show a dialog, and a request would wait on it. The query's UI keys don't reach legacy items, so
    /// the login-keychain read runs with the legacy keychain's process-wide switch off, put back after: it fails at
    /// once instead. The data-protection read before it doesn't touch the switch.
    @Test func aLoginKeychainReadNeverWaitsOnAKeychainDialog() throws {
        let keychain = FakeKeychain(entitled: false)
        keychain.loginItems["svc.test/acct"] = Data("sk-fake".utf8)
        keychain.loginNeedsApproval = true
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(throws: LocalRouterAccountKeyError.keychain(operation: "read", status: errSecAuthFailed)) {
            try store.load()
        }
        #expect(keychain.prompts == 0)
        #expect(keychain.reads.map(\.keychain) == ["dp", "login"])
        #expect(keychain.reads.map(\.interactionAllowed) == [true, false], "off for the login keychain only")
        #expect(keychain.interactionAllowed, "the switch is put back")
        #expect(keychain.switchChanges == [false, true])
        let dataProtection = try #require(keychain.reads.first?.query)
        let context = dataProtection[kSecUseAuthenticationContext as String] as? LAContext
        let ui = dataProtection[kSecUseAuthenticationUI as String] as? String
        #expect(context?.interactionNotAllowed == true || ui == kSecUseAuthenticationUIFail as String)
    }

    /// A signed build reads the data-protection Keychain only, which the switch doesn't govern: it never reads or sets
    /// the switch, so a request in a signed build never takes its lock either.
    @Test func aSignedBuildsReadNeverTouchesTheSwitch() throws {
        let keychain = FakeKeychain(entitled: true)
        keychain.dataProtectionItems["svc.test/acct"] = Data("sk-fake".utf8)
        keychain.switchFailure = errSecNotAvailable
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == Self.key("sk-fake"))
        #expect(keychain.switchReads == 0 && keychain.switchChanges.isEmpty)
        #expect(keychain.reads.map(\.keychain) == ["dp", "dp"])
    }

    @Test func aSwitchThatIsAlreadyOffIsLeftOff() throws {
        let keychain = FakeKeychain(entitled: false)
        keychain.interactionAllowed = false
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(try store.load() == nil)
        #expect(keychain.reads.map(\.keychain) == ["dp", "login"])
        #expect(keychain.switchChanges.isEmpty)
        #expect(!keychain.interactionAllowed)
    }

    @Test func aLoginKeychainReadWhoseSwitchCantBeTurnedOffDoesNotRun() throws {
        let keychain = FakeKeychain(entitled: false)
        keychain.switchFailure = errSecNotAvailable
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        #expect(throws: LocalRouterAccountKeyError.keychain(operation: "read", status: errSecNotAvailable)) {
            try store.load()
        }
        #expect(keychain.reads.map(\.keychain) == ["dp"])
    }

    // MARK: - A change is announced

    /// Saving or removing the key posts the identity's change notification, so a running local API reads it again;
    /// a refused save posts nothing.
    @Test func savingOrRemovingTheKeyAnnouncesIt() throws {
        #expect(KeychainLocalRouterAccountKeyStore().changeNotification
            == BuildEnvironment.current.keychainServicePrefix + ".route-key-changed")
        let keychain = FakeKeychain(entitled: true)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        try store.save("sk-fake", issuer: Self.coordinator)
        #expect(keychain.announced == ["svc.test-key-changed"])
        try store.remove()
        #expect(keychain.announced == ["svc.test-key-changed", "svc.test-key-changed"])
        _ = try store.load()
        #expect(keychain.announced.count == 2, "a read announces nothing")
        let refusing = FakeKeychain(entitled: true, failing: errSecAuthFailed)
        let refused = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: refusing.calls)
        #expect(throws: LocalRouterAccountKeyError.self) { try refused.save("sk-fake", issuer: Self.coordinator) }
        #expect(throws: LocalRouterAccountKeyError.self) { try refused.remove() }
        #expect(refusing.announced.isEmpty)
    }

    @Test func removingClearsBothLegacyLocations() throws {
        let keychain = FakeKeychain(entitled: true)
        let item = "svc.test/acct"
        keychain.dataProtectionItems[item] = Data("sk-current".utf8)
        keychain.dataProtectionItems[item + "-issuer"] = Data(
            LocalRouterAccountKeyIssuer(issuer: Self.coordinator, key: "sk-current").record.utf8)
        keychain.sharedItems[item] = Data("sk-shared".utf8)
        keychain.loginItems[item] = Data("sk-login".utf8)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        try store.remove()
        #expect(keychain.log == ["delete dp", "delete dp", "delete shared", "delete login"])
        #expect(keychain.dataProtectionItems.isEmpty && keychain.sharedItems.isEmpty && keychain.loginItems.isEmpty)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_TEST_KEYCHAIN"] == "1"))
    func theKeychainStoreRoundTripsUnderATestService() throws {
        let store = KeychainLocalRouterAccountKeyStore(service: "io.darkbloom.test.local-router.\(UUID().uuidString)",
                                                       account: "account-api-key")
        defer { try? store.remove() }
        #expect(try store.load() == nil)
        try store.save("sk-keychain-fixture-one", issuer: Self.other)
        #expect(try store.load() == Self.key("sk-keychain-fixture-one", issuer: Self.other))
        try store.save("sk-keychain-fixture-two", issuer: Self.coordinator)
        #expect(try store.load() == Self.key("sk-keychain-fixture-two", issuer: Self.coordinator))
        try store.remove()
        #expect(try store.load() == nil)
    }

    // MARK: - The coordinator a key was saved for

    @Test func aKeyIsSentOnlyToTheOriginItWasSavedFor() {
        let key = Self.key("sk-fake", issuer: AuthTokenStore.normalizedOrigin(of: "https://coordinator.invalid"))
        #expect(key.issued(to: URL(string: "https://coordinator.invalid")!))
        #expect(key.issued(to: URL(string: "https://Coordinator.Invalid:443/v1/models")!))
        for other in ["http://coordinator.invalid", "https://coordinator.invalid:8443", "https://other-coordinator.invalid",
                      "https://coordinator.invalid.example", "wss://user@coordinator.invalid"] {
            #expect(!key.issued(to: URL(string: other)!), "\(other)")
        }
        #expect(!Self.key("sk-fake").issued(to: URL(string: "https://coordinator.invalid")!), "no recorded coordinator")
    }

    /// A key that an older build saved over this build's key (it writes the key only) keeps no coordinator: the record
    /// names the earlier key by its hash.
    @Test func aRecordForAnotherKeyGivesNoCoordinator() throws {
        let keychain = FakeKeychain(entitled: true)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        try store.save("sk-first", issuer: Self.coordinator)
        keychain.dataProtectionItems["svc.test/acct"] = Data("sk-replaced".utf8)
        #expect(try store.load() == Self.key("sk-replaced"))
        keychain.dataProtectionItems["svc.test/acct-issuer"] = Data("not a record".utf8)
        #expect(try store.load() == Self.key("sk-replaced"))
    }

    /// A key that can't be written leaves the saved key and its coordinator as they were: `route key` said "Not saved".
    @Test func aKeyThatCantBeWrittenLeavesTheSavedOneAsItWas() throws {
        let keychain = FakeKeychain(entitled: true)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        keychain.failingItem = ("svc.test/acct", errSecAuthFailed)
        #expect(throws: LocalRouterAccountKeyError.keychain(operation: "save", status: errSecAuthFailed)) {
            try store.save("sk-first", issuer: Self.coordinator)
        }
        keychain.failingItem = nil
        #expect(keychain.dataProtectionItems.isEmpty, "no record is left without its key")
        try store.save("sk-first", issuer: Self.coordinator)
        keychain.failingItem = ("svc.test/acct", errSecAuthFailed)
        #expect(throws: LocalRouterAccountKeyError.self) { try store.save("sk-first", issuer: Self.other) }
        keychain.failingItem = nil
        #expect(try store.load() == Self.key("sk-first", issuer: Self.coordinator))
        #expect(keychain.announced == ["svc.test-key-changed"], "only the save that took is announced")
    }

    /// A record that can't be read now is a failed read, not a key for nowhere: the router tries again later.
    @Test func aRecordThatCantBeReadFailsTheRead() throws {
        let keychain = FakeKeychain(entitled: true)
        let store = KeychainLocalRouterAccountKeyStore(service: "svc.test", account: "acct", calls: keychain.calls)
        try store.save("sk-fake", issuer: Self.coordinator)
        keychain.failingItem = ("svc.test/acct-issuer", errSecInteractionNotAllowed)
        #expect(throws: LocalRouterAccountKeyError.keychain(operation: "read", status: errSecInteractionNotAllowed)) {
            try store.load()
        }
    }
}

/// The Keychain calls, in memory: a data-protection Keychain (refused with `errSecMissingEntitlement` unless
/// `entitled`, as for a build without the access-group entitlement) and a login keychain, keyed by service/account,
/// with the legacy keychain's process-wide switch for asking the user.
final class FakeKeychain: @unchecked Sendable {
    private let lock = NSLock()
    let entitled: Bool
    /// When set, every data-protection call fails with this status.
    let failing: OSStatus?
    var dataProtectionItems: [String: Data] = [:]
    var sharedItems: [String: Data] = [:]
    var addFailure: OSStatus?
    /// When set, reads and writes of this one item (service/account) fail with this status.
    var failingItem: (id: String, status: OSStatus)?
    var competingKey: Data?
    var loginItems: [String: Data] = [:]
    private(set) var log: [String] = []
    private(set) var added: [[String: Any]] = []
    /// The legacy keychain's switch for asking the user, as `SecKeychainGetUserInteractionAllowed` reads it.
    var interactionAllowed = true
    /// When set, reading or setting the switch fails with this status.
    var switchFailure: OSStatus?
    private(set) var switchReads = 0
    private(set) var switchChanges: [Bool] = []
    /// The change notifications posted.
    private(set) var announced: [String] = []
    /// The login keychain's items need the user's approval for this build, as after an ad-hoc rebuild: with the
    /// switch on, a call asks (`prompts`, and the fake approves); with it off, it fails with `errSecAuthFailed`.
    var loginNeedsApproval = false
    private(set) var prompts = 0
    /// Every read: the keychain it went to, whether the switch allowed asking then, and its query.
    private(set) var reads: [(keychain: String, interactionAllowed: Bool, query: [String: Any])] = []

    init(entitled: Bool, failing: OSStatus? = nil) {
        self.entitled = entitled
        self.failing = failing
    }

    private func keychain(_ query: [String: Any]) -> (name: String, refusal: OSStatus?) {
        if query[kSecUseDataProtectionKeychain as String] as? Bool == true {
            let group = query[kSecAttrAccessGroup as String] as? String
            #expect(group != nil)
            let name = group == KeychainAccessGroup.shared ? "shared" : "dp"
            return (name, failing ?? (entitled ? nil : errSecMissingEntitlement))
        }
        return ("login", nil)
    }

    private func id(_ query: [String: Any]) -> String {
        "\(query[kSecAttrService as String] as? String ?? "")/\(query[kSecAttrAccount as String] as? String ?? "")"
    }

    /// A login item this build needs approval for: asked for when the switch allows it, else refused.
    private func approval(_ name: String) -> OSStatus? {
        guard name == "login", loginNeedsApproval else { return nil }
        guard interactionAllowed else { return errSecAuthFailed }
        prompts += 1
        return nil
    }

    private func items(_ name: String) -> [String: Data] {
        switch name {
        case "dp": dataProtectionItems
        case "shared": sharedItems
        default: loginItems
        }
    }

    private func setItem(_ name: String, _ id: String, _ data: Data?) {
        switch name {
        case "dp": dataProtectionItems[id] = data
        case "shared": sharedItems[id] = data
        default: loginItems[id] = data
        }
    }

    var calls: KeychainItemCalls {
        KeychainItemCalls(
            copyMatching: { query in
                self.lock.withLock {
                    let (name, refusal) = self.keychain(query)
                    self.log.append("copy \(name)")
                    self.reads.append((name, self.interactionAllowed, query))
                    if let refusal { return (refusal, nil) }
                    if let failing = self.failingItem, failing.id == self.id(query) { return (failing.status, nil) }
                    guard let data = self.items(name)[self.id(query)] else { return (errSecItemNotFound, nil) }
                    if let refusal = self.approval(name) { return (refusal, nil) }
                    return (errSecSuccess, data)
                }
            },
            add: { item in
                self.lock.withLock {
                    let (name, refusal) = self.keychain(item)
                    self.log.append("add \(name)")
                    if let refusal { return refusal }
                    if let failing = self.failingItem, failing.id == self.id(item) { return failing.status }
                    if let failure = self.addFailure { return failure }
                    if let competingKey = self.competingKey {
                        self.setItem(name, self.id(item), competingKey)
                        return errSecDuplicateItem
                    }
                    guard self.items(name)[self.id(item)] == nil else { return errSecDuplicateItem }
                    self.added.append(item)
                    self.setItem(name, self.id(item), item[kSecValueData as String] as? Data)
                    return errSecSuccess
                }
            },
            update: { query, attributes in
                self.lock.withLock {
                    let (name, refusal) = self.keychain(query)
                    self.log.append("update \(name)")
                    if let refusal { return refusal }
                    if let failing = self.failingItem, failing.id == self.id(query) { return failing.status }
                    guard self.items(name)[self.id(query)] != nil else { return errSecItemNotFound }
                    if let refusal = self.approval(name) { return refusal }
                    self.setItem(name, self.id(query), attributes[kSecValueData as String] as? Data)
                    return errSecSuccess
                }
            },
            delete: { query in
                self.lock.withLock {
                    let (name, refusal) = self.keychain(query)
                    self.log.append("delete \(name)")
                    if let refusal { return refusal }
                    guard self.items(name)[self.id(query)] != nil else { return errSecItemNotFound }
                    if let refusal = self.approval(name) { return refusal }
                    self.setItem(name, self.id(query), nil)
                    return errSecSuccess
                }
            },
            userInteractionAllowed: {
                self.lock.withLock {
                    self.switchReads += 1
                    return (self.switchFailure ?? errSecSuccess, self.interactionAllowed)
                }
            },
            setUserInteractionAllowed: { allowed in
                self.lock.withLock {
                    if let failure = self.switchFailure { return failure }
                    self.switchChanges.append(allowed)
                    self.interactionAllowed = allowed
                    return errSecSuccess
                }
            },
            announceChange: { name in self.lock.withLock { self.announced.append(name) } })
    }
}
