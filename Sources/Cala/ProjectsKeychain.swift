import Foundation
import Security

enum ProjectsProvider: String, CaseIterable, Identifiable, Sendable {
    case vercel, sentry

    var id: String { rawValue }
    var name: String { self == .vercel ? tx("Vercel", "Vercel") : tx("Sentry", "Sentry") }
}

/// Vercel and Sentry tokens live in the Keychain helper's entries (service "Cala Mail", account "projects:<provider>"),
/// written and read only by Contents/Helpers/cala-keychain (see MailKeychain). That helper keeps its cdhash across Cala
/// updates, so macOS keeps trusting it; Cala's own ad-hoc signature changes every build, which is why the entries
/// Cala 1.5.31 and earlier wrote itself (service "Cala Projects") asked for the Mac password after every update.
///
/// Cala itself only looks at attributes and access lists, always with Keychain UI turned off for the process
/// (`SecKeychainSetUserInteractionAllowed(false)`; `kSecUseAuthenticationUIFail` alone still showed the window on the
/// file-based login keychain). The helper is asked for a token only when its entry trusts it and the keychain is
/// unlocked, so no read can bring up a macOS window. Tokens are never logged.
enum ProjectsKeychain {
    private static let uiLock = NSLock()

    private struct Helper {
        let path: String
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
        return Helper(path: url.resolvingSymlinksInPath().path, cdhashes: MailKeychainAccess.helperCDHashes(at: url),
                      team: team)
    }()

    /// Attributes and access lists only, never a secret; cannot show a window.
    /// `searchList`: only for experiments with a temporary keychain.
    static func probe(_ provider: ProjectsProvider, legacyRetired: Bool, searchList: [Any]? = nil) -> ProjectsTokenProbe {
        withoutUI {
            let current = currentEntry(provider, searchList)
            let legacy: ProjectsTokenProbe.Legacy = current == .missing && !legacyRetired
                ? legacyEntry(provider, searchList) : .missing
            return ProjectsTokenProbe(current: current, legacy: legacy, legacyRetired: legacyRetired)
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

    private static func currentEntry(_ provider: ProjectsProvider, _ searchList: [Any]?) -> ProjectsTokenProbe.Current {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: MailKeychainAccess.service,
            kSecAttrAccount as String: ProjectsTokenCore.account(provider.rawValue),
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        if let searchList { query[kSecMatchSearchList as String] = searchList }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let result, CFGetTypeID(result) == SecKeychainItemGetTypeID() else { return .unknown }
        let access = inspect(result as! SecKeychainItem)
        return ProjectsTokenCore.current(exists: true, aclTrusts: access.acl, partitionTrusts: access.partition,
                                         locked: access.locked)
    }

    @available(macOS, deprecated: 10.10)
    private static func inspect(_ item: SecKeychainItem) -> (acl: Bool?, partition: Bool?, locked: Bool?) {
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
            return (nil, nil, locked)
        }
        var aclTrusts: Bool?
        var partitions: [String]?
        var partitionReadable = true
        for acl in acls {
            let authorizations = SecACLCopyAuthorizations(acl) as? [String] ?? []
            var applications: CFArray?
            var description: CFString?
            var prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(acl, &applications, &description, &prompt) == errSecSuccess else { return (nil, nil, locked) }
            if authorizations.contains(kSecACLAuthorizationDecrypt as String)
                || authorizations.contains(kSecACLAuthorizationAny as String) {
                if aclTrusts == nil { aclTrusts = false }
                guard let apps = applications as? [SecTrustedApplication] else { aclTrusts = true; continue } // any app
                if apps.contains(where: { path(of: $0) == helper.path }) { aclTrusts = true }
            }
            if authorizations.contains(kSecACLAuthorizationPartitionID as String) {
                if let description, let ids = MailKeychainAccess.partitionIDs(description as String) {
                    partitions = (partitions ?? []) + ids
                } else {
                    partitionReadable = false
                }
            }
        }
        let partition = partitionReadable
            ? ProjectsTokenCore.partitionTrusts(partitions, cdhashes: helper.cdhashes, team: helper.team) : nil
        return (aclTrusts, partition, locked)
    }

    @available(macOS, deprecated: 10.10)
    private static func path(of application: SecTrustedApplication) -> String? {
        var data: CFData?
        guard SecTrustedApplicationCopyData(application, &data) == errSecSuccess, let data = data as Data? else { return nil }
        let path = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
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
    /// One Keychain resolution at a time, so concurrent readers share one helper call.
    private let resolving = NSLock()

    private static func retiredKey(_ provider: ProjectsProvider) -> String { "projectsLegacyTokenRetired.\(provider.rawValue)" }

    func cachedState(_ provider: ProjectsProvider) -> ProjectsTokenState? {
        state.withLock { cache.entry(provider)?.state }
    }

    /// Whether a token is saved, without asking macOS for any secret and without any window. nil: cannot tell now.
    /// Only for an entry left by Cala 1.5.31 or earlier does it try the silent copy (Keychain UI off), since only a
    /// read can tell whether that entry still opens without the Mac password.
    func presence(_ provider: ProjectsProvider) -> ProjectsTokenState? {
        if let known = cachedState(provider) { return known }
        let probe = ProjectsKeychain.probe(provider, legacyRetired: UserDefaults.standard.bool(forKey: Self.retiredKey(provider)))
        let plan = ProjectsTokenCore.plan(probe)
        if let state = ProjectsTokenCore.state(plan) { return state }
        guard plan == .tryLegacy else { return nil }
        _ = try? token(provider)
        return cachedState(provider)
    }

    /// The token, nil when none is saved. Throws `.unreadableToken` when it must be pasted again and `.keychain` when
    /// the Keychain cannot be read right now (not remembered: the next call tries again).
    func token(_ provider: ProjectsProvider) throws -> String? {
        resolving.lock()
        defer { resolving.unlock() }
        while true {
            let (known, generation) = state.withLock { (cache.entry(provider), cache.generation(provider)) }
            if let known { return try Self.value(known) }
            let resolved = try resolve(provider)
            // A save during the read wins: loop to return what it stored.
            if state.withLock({ cache.store(resolved, for: provider, generation: generation) }) { return try Self.value(resolved) }
        }
    }

    func save(_ token: String?, for provider: ProjectsProvider) throws {
        do { try MailKeychain.set(token, for: ProjectsTokenCore.account(provider.rawValue)) }
        catch { throw ProjectsProblem.keychain }
        retireLegacy(provider)
        state.withLock {
            let generation = cache.invalidate(provider)
            cache.store(token.map { .token($0) } ?? .missing, for: provider, generation: generation)
        }
    }

    private static func value(_ entry: ProjectsTokenCache<ProjectsProvider>.Entry) throws -> String? {
        switch entry {
        case .token(let token): return token
        case .missing: return nil
        case .needsRepaste: throw ProjectsProblem.unreadableToken
        }
    }

    private func retireLegacy(_ provider: ProjectsProvider) {
        UserDefaults.standard.set(true, forKey: Self.retiredKey(provider))
        ProjectsKeychain.deleteLegacy(provider)
    }

    private func resolve(_ provider: ProjectsProvider) throws -> ProjectsTokenCache<ProjectsProvider>.Entry {
        let retired = UserDefaults.standard.bool(forKey: Self.retiredKey(provider))
        let account = ProjectsTokenCore.account(provider.rawValue)
        switch ProjectsTokenCore.plan(ProjectsKeychain.probe(provider, legacyRetired: retired)) {
        case .none: return .missing
        case .needsRepaste: return .needsRepaste
        case .unavailable: throw ProjectsProblem.keychain
        case .readCurrent:
            do {
                guard let token = try MailKeychain.password(for: account), !token.isEmpty else { return .missing }
                return .token(token)
            } catch MailFailure.keychainDenied {
                return .needsRepaste
            } catch {
                throw ProjectsProblem.keychain
            }
        case .tryLegacy:
            guard let token = ProjectsKeychain.readLegacy(provider) else { return .needsRepaste }
            do {
                try MailKeychain.set(token, for: account)
                retireLegacy(provider)
            } catch {
                // Still usable in this process; the copy is tried again next launch.
                log("projects: copying the \(provider.rawValue) token into the Keychain helper's entry failed")
            }
            return .token(token)
        }
    }
}
