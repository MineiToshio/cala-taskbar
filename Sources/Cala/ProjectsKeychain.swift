import Foundation
import Security

enum ProjectsProvider: String, CaseIterable, Identifiable, Sendable {
    case vercel, sentry

    var id: String { rawValue }
    var name: String { self == .vercel ? tx("Vercel", "Vercel") : tx("Sentry", "Sentry") }
}

/// Vercel and Sentry tokens live in the Keychain helper's entries (service "Cala Mail", account "projects:<provider>",
/// or "projects:<provider>:<suffix>" when an older entry no longer trusts the helper), written and read only by
/// Contents/Helpers/cala-keychain (see MailKeychain). That helper keeps its cdhash across Cala updates, so macOS keeps
/// trusting it; Cala's own ad-hoc signature changes every build, which is why the entries Cala 1.5.31 and earlier
/// wrote itself (service "Cala Projects") asked for the Mac password after every update.
///
/// Cala itself only looks at attributes and access lists, always with Keychain UI turned off for the process
/// (`SecKeychainSetUserInteractionAllowed(false)`; `kSecUseAuthenticationUIFail` alone still showed the window on the
/// file-based login keychain). The helper is asked only for an entry that trusts it, with the keychain unlocked, so
/// no read can bring up a macOS window. Tokens are never logged.
enum ProjectsKeychain {
    private static let uiLock = NSLock()

    private struct Helper: @unchecked Sendable {
        let path: String
        let code: SecStaticCode?
        let cdhashes: [String]
        let team: String?
    }

    private static let helper: Helper = {
        let url = MailKeychain.helperURL
        var team: String?
        var code: SecStaticCode?
        if SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code {
            var info: CFDictionary?
            if SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess {
                team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
            }
        }
        return Helper(path: url.resolvingSymlinksInPath().path, code: code,
                      cdhashes: MailKeychainAccess.helperCDHashes(at: url), team: team)
    }()

    /// SecTrustedApplicationCopyRequirement is exported by Security.framework but not in the public headers. With it an
    /// access-list entry is matched by its code requirement (a cdhash for ad-hoc code), as macOS does, instead of by the
    /// path it was recorded with, so moving Cala.app does not count as "would ask".
    private typealias CopyRequirement = @convention(c) (SecTrustedApplication, UnsafeMutablePointer<Unmanaged<SecRequirement>?>) -> OSStatus
    private static let copyRequirement: CopyRequirement? = {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_NOLOAD),
              let symbol = dlsym(handle, "SecTrustedApplicationCopyRequirement") else { return nil }
        return unsafeBitCast(symbol, to: CopyRequirement.self)
    }()

    /// Attributes and access lists only, never a secret; cannot show a window. `searchList`: only for experiments
    /// with a temporary keychain.
    static func probe(_ provider: ProjectsProvider, ignored: Set<String>, legacyRetired: Bool,
                      searchList: [Any]? = nil) -> ProjectsTokenProbe {
        withoutUI {
            let (entries, locked) = helperEntries(provider, searchList)
            var probe = ProjectsTokenProbe(entries: entries, locked: locked, legacy: .missing, legacyRetired: legacyRetired,
                                           ignored: ignored)
            if probe.current == .missing && !legacyRetired { probe.legacy = legacyEntry(provider, searchList) }
            return probe
        }
    }

    /// The old entry's token, only if this Cala can read it without any macOS window (in practice only the build
    /// that wrote it, or a Developer ID build of the same team). nil otherwise.
    static func readLegacy(_ provider: ProjectsProvider, searchList: [Any]? = nil) -> String? {
        withoutUI {
            var query = legacyQuery(provider, searchList)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
                  let token = String(data: data, encoding: .utf8), !token.isEmpty else { return nil }
            return token
        }
    }

    /// Best effort: macOS usually refuses (errSecInvalidOwnerEdit) because the entry belongs to an older build.
    /// Either way it never asks; the entry is ignored once retired.
    static func deleteLegacy(_ provider: ProjectsProvider) {
        _ = withoutUI { SecItemDelete(legacyQuery(provider) as CFDictionary) }
    }

    private static func legacyQuery(_ provider: ProjectsProvider, _ searchList: [Any]? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ProjectsTokenCore.legacyService,
            kSecAttrAccount as String: provider.rawValue
        ]
        if let searchList { query[kSecMatchSearchList as String] = searchList }
        return query
    }

    private static func legacyEntry(_ provider: ProjectsProvider, _ searchList: [Any]?) -> ProjectsTokenProbe.Legacy {
        var query = legacyQuery(provider, searchList)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess: return .present
        case errSecItemNotFound: return .missing
        default: return .unknown
        }
    }

    /// Every "Cala Mail" entry's attributes (no secrets), keeping this provider's. nil entries: the lookup failed.
    private static func helperEntries(_ provider: ProjectsProvider, _ searchList: [Any]?)
        -> (entries: [ProjectsTokenEntry]?, locked: Bool?) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: MailKeychainAccess.service,
            kSecReturnAttributes as String: true,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        if let searchList { query[kSecMatchSearchList as String] = searchList }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return ([], nil) }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return (nil, nil) }
        var entries: [ProjectsTokenEntry] = []
        var locked: Bool?
        var lockKnown = true
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  ProjectsTokenCore.belongs(account, to: provider.rawValue) else { continue }
            guard let ref = item[kSecValueRef as String], CFGetTypeID(ref as CFTypeRef) == SecKeychainItemGetTypeID() else {
                entries.append(ProjectsTokenEntry(account: account, modified: nil, access: .unknown))
                continue
            }
            let keychainItem = ref as! SecKeychainItem
            let inspected = inspect(keychainItem)
            if let itemLocked = inspected.locked { locked = (locked ?? false) || itemLocked } else { lockKnown = false }
            entries.append(ProjectsTokenEntry(account: account, modified: item[kSecAttrModificationDate as String] as? Date,
                                              access: ProjectsTokenCore.entryAccess(aclTrusts: inspected.acl,
                                                                                    partitionTrusts: inspected.partition,
                                                                                    asksForPassword: inspected.asks)))
        }
        return (entries, lockKnown ? locked : nil)
    }

    /// nil fields: could not be told (then the entry counts as unknown, never as "would ask").
    @available(macOS, deprecated: 10.10)
    private static func inspect(_ item: SecKeychainItem) -> (acl: Bool?, partition: Bool?, asks: Bool?, locked: Bool?) {
        var locked: Bool?
        var keychain: SecKeychain?
        if SecKeychainItemCopyKeychain(item, &keychain) == errSecSuccess, let keychain {
            var status = SecKeychainStatus()
            if SecKeychainGetStatus(keychain, &status) == errSecSuccess { locked = status & kSecUnlockStateStatus == 0 }
        }
        var access: SecAccess?
        var list: CFArray?
        guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access,
              SecAccessCopyACLList(access, &list) == errSecSuccess, let acls = list as? [SecACL] else {
            return (nil, nil, nil, locked)
        }
        var aclTrusts: Bool?
        var aclUnknown = false
        var asks = false
        var partitions: [String]?
        for acl in acls {
            let authorizations = SecACLCopyAuthorizations(acl) as? [String] ?? []
            var applications: CFArray?
            var description: CFString?
            var prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(acl, &applications, &description, &prompt) == errSecSuccess else {
                return (nil, nil, nil, locked)
            }
            if authorizations.contains(kSecACLAuthorizationDecrypt as String)
                || authorizations.contains(kSecACLAuthorizationAny as String) {
                if prompt.contains(.requirePassphase) { asks = true }
                if aclTrusts == nil { aclTrusts = false }
                guard let applications else { aclTrusts = true; continue } // no list: any application
                guard let apps = applications as? [SecTrustedApplication] else { return (nil, nil, nil, locked) }
                for app in apps {
                    switch trusts(app) {
                    case true?: aclTrusts = true
                    case false?: break
                    case nil: aclUnknown = true
                    }
                }
            }
            if authorizations.contains(kSecACLAuthorizationPartitionID as String) {
                guard let description, let ids = MailKeychainAccess.partitionIDs(description as String) else {
                    return (nil, nil, nil, locked)
                }
                partitions = (partitions ?? []) + ids
            }
        }
        // An application that could not be checked leaves the answer open unless another one already trusts the helper.
        if aclUnknown && aclTrusts != true { return (nil, nil, nil, locked) }
        return (aclTrusts, ProjectsTokenCore.partitionTrusts(partitions, cdhashes: helper.cdhashes, team: helper.team),
                aclTrusts == nil ? nil : asks, locked)
    }

    /// The access-list application is the bundled helper: by code requirement when macOS gives it, else by path.
    /// nil: could not be checked (only a failed requirement, errSecCSReqFailed, means another program).
    @available(macOS, deprecated: 10.10)
    private static func trusts(_ application: SecTrustedApplication) -> Bool? {
        if let copyRequirement, let code = helper.code {
            var requirement: Unmanaged<SecRequirement>?
            if copyRequirement(application, &requirement) == errSecSuccess, let requirement = requirement?.takeRetainedValue() {
                return ProjectsTokenCore.requirementTrusts(SecStaticCodeCheckValidity(code, [], requirement))
            }
        }
        var data: CFData?
        guard SecTrustedApplicationCopyData(application, &data) == errSecSuccess, let data = data as Data? else { return nil }
        let path = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == helper.path
    }

    /// Keychain UI off for the whole process while `body` runs (other in-process Keychain calls are attribute
    /// lookups, and the helpers are separate processes, so nothing else loses a window it needs).
    @available(macOS, deprecated: 10.10)
    private static func withoutUI<T>(_ body: () -> T) -> T {
        uiLock.lock()
        defer { uiLock.unlock() }
        var allowed: DarwinBoolean = true
        let known = SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess
        SecKeychainSetUserInteractionAllowed(false)
        defer { SecKeychainSetUserInteractionAllowed(known ? allowed.boolValue : true) }
        return body()
    }
}

/// The single way Cala gets a Vercel or Sentry token. Each provider's token is read from the Keychain at most once per
/// Cala process and kept in memory; saving or removing it replaces that copy. Settings, the tray refresh, the Vercel
/// tab and billing all come through here.
final class ProjectsTokenStore: @unchecked Sendable {
    static let shared = ProjectsTokenStore()

    private let state = NSLock()
    private var cache = ProjectsTokenCache<ProjectsProvider>()
    /// One Keychain resolution or write at a time: concurrent readers share one helper call, and a save never
    /// interleaves with the copy of an old entry.
    private let resolving = NSLock()
    /// Entries the helper was denied in this process although they looked trusted: treated as "would ask" on save.
    private var denied = Set<String>()

    private static func retiredKey(_ provider: ProjectsProvider) -> String { "projectsLegacyTokenRetired.\(provider.rawValue)" }
    private static func ignoredKey(_ provider: ProjectsProvider) -> String { "projectsTokenIgnored.\(provider.rawValue)" }

    private func probe(_ provider: ProjectsProvider) -> ProjectsTokenProbe {
        let defaults = UserDefaults.standard
        return ProjectsKeychain.probe(provider, ignored: Set(defaults.stringArray(forKey: Self.ignoredKey(provider)) ?? []),
                                      legacyRetired: defaults.bool(forKey: Self.retiredKey(provider)))
    }

    func cachedState(_ provider: ProjectsProvider) -> ProjectsTokenState? {
        state.withLock { cache.entry(provider)?.state }
    }

    /// Whether a token is saved, without asking macOS for any secret and without any window. nil: cannot tell now.
    /// Only for an entry left by Cala 1.5.31 or earlier does it try the silent copy (Keychain UI off), since only a
    /// read can tell whether that entry still opens without the Mac password.
    func presence(_ provider: ProjectsProvider) -> ProjectsTokenState? {
        if let known = cachedState(provider) { return known }
        let plan = ProjectsTokenCore.plan(probe(provider))
        if let state = ProjectsTokenCore.state(plan) { return state }
        guard plan == .tryLegacy else { return nil }
        _ = try? token(provider)
        return cachedState(provider)
    }

    /// The token, nil when none is saved. Throws `.unreadableToken` when it must be pasted again, `.keychainRestart` /
    /// `.keychainUnverified` when the helper refused this Cala, and `.keychain` when the Keychain cannot be read right
    /// now (errors are not remembered: the next call tries again).
    func token(_ provider: ProjectsProvider) throws -> String? {
        resolving.lock()
        defer { resolving.unlock() }
        if let known = state.withLock({ cache.entry(provider) }) { return try Self.value(known) }
        let generation = state.withLock { cache.generation(provider) }
        let resolved = try resolve(provider)
        state.withLock { _ = cache.store(resolved, for: provider, generation: generation) }
        return try Self.value(resolved)
    }

    func save(_ token: String?, for provider: ProjectsProvider) throws {
        resolving.lock()
        defer { resolving.unlock() }
        let found = probe(provider)
        guard var entries = found.entries, found.locked != true else { throw ProjectsProblem.keychain }
        let denied = state.withLock { self.denied }
        for index in entries.indices where denied.contains(entries[index].account) { entries[index].access = .wouldAsk }
        let write = ProjectsTokenCore.write(provider: provider.rawValue, entries: entries, ignored: found.ignored,
                                            removing: token == nil, suffix: String(UInt64(Date().timeIntervalSince1970 * 1000), radix: 36))
        if let token, let account = write.account { try helper { try MailKeychain.set(token, for: account, context: "projects") } }
        for account in write.delete {
            do { try helper { try MailKeychain.set(nil, for: account, context: "projects") } }
            catch { if token == nil { throw error } } // a removal must not leave a readable token behind
        }
        if !write.ignore.isEmpty {
            UserDefaults.standard.set(Array(found.ignored.union(write.ignore)).sorted(), forKey: Self.ignoredKey(provider))
        }
        retireLegacy(provider)
        state.withLock {
            let generation = cache.invalidate(provider)
            cache.store(token.map { .token($0) } ?? .missing, for: provider, generation: generation)
        }
    }

    /// Uninstall: removes the token and throws when an entry may stay, also one macOS doesn't let Cala delete.
    func removeForUninstall(_ provider: ProjectsProvider) throws {
        try save(nil, for: provider)
        let left = ProjectsKeychain.probe(provider, ignored: [], legacyRetired: false)
        guard left.entries?.isEmpty == true, left.legacy == .missing else { throw ProjectsProblem.keychain }
    }

    private static func value(_ entry: ProjectsTokenCache<ProjectsProvider>.Entry) throws -> String? {
        switch entry {
        case .token(let token): return token
        case .missing: return nil
        case .needsRepaste: throw ProjectsProblem.unreadableToken
        }
    }

    /// Helper failures as Projects problems: a refusal (77/78) asks for a restart like Mail does.
    private static func problem(_ error: Error) -> ProjectsProblem {
        switch error {
        case MailFailure.keychainRestart: .keychainRestart
        case MailFailure.keychainUnverified: .keychainUnverified
        default: .keychain
        }
    }

    private func helper<T>(_ call: () throws -> T) throws -> T {
        do { return try call() } catch { throw Self.problem(error) }
    }

    private func retireLegacy(_ provider: ProjectsProvider) {
        UserDefaults.standard.set(true, forKey: Self.retiredKey(provider))
        ProjectsKeychain.deleteLegacy(provider)
    }

    /// Runs under `resolving`, so no save can land between a check and the copy of an old entry.
    private func resolve(_ provider: ProjectsProvider) throws -> ProjectsTokenCache<ProjectsProvider>.Entry {
        switch ProjectsTokenCore.plan(probe(provider)) {
        case .none: return .missing
        case .needsRepaste: return .needsRepaste
        case .unavailable: throw ProjectsProblem.keychain
        case .readCurrent(let account):
            // Re-check right before the helper runs (it may show windows itself): still trusted and unlocked.
            guard ProjectsTokenCore.plan(probe(provider)) == .readCurrent(account) else { throw ProjectsProblem.keychain }
            do {
                guard let token = try MailKeychain.password(for: account, context: "projects"), !token.isEmpty else { return .missing }
                return .token(token)
            } catch MailFailure.keychainDenied {
                // macOS asked after all (or the read was refused): the next save must not write into this entry.
                state.withLock { _ = denied.insert(account) }
                return .needsRepaste
            } catch {
                throw Self.problem(error)
            }
        case .tryLegacy:
            guard let token = ProjectsKeychain.readLegacy(provider) else { return .needsRepaste }
            let found = probe(provider)
            if let entries = found.entries, found.locked != true {
                let write = ProjectsTokenCore.write(provider: provider.rawValue, entries: entries, ignored: found.ignored,
                                                    removing: false, suffix: String(UInt64(Date().timeIntervalSince1970 * 1000), radix: 36))
                if let account = write.account, (try? helper({ try MailKeychain.set(token, for: account, context: "projects") })) != nil {
                    retireLegacy(provider)
                    return .token(token)
                }
            }
            // Still usable in this process; the copy is tried again next launch.
            log("projects: copying the \(provider.rawValue) token into the Keychain helper's entry failed")
            return .token(token)
        }
    }
}
