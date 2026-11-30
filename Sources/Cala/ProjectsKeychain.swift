import Foundation
import Security

enum ProjectsProvider: String, CaseIterable, Identifiable, Sendable {
    case vercel, sentry

    var id: String { rawValue }
    var name: String { self == .vercel ? tx("Vercel", "Vercel") : tx("Sentry", "Sentry") }
}

enum ProjectsKeychain {
    private static func query(_ provider: ProjectsProvider) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Cala Projects",
            kSecAttrAccount as String: provider.rawValue
        ]
    }

    static func hasToken(_ provider: ProjectsProvider) throws -> Bool {
        var lookup = query(provider)
        lookup[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(lookup as CFDictionary, &result) {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw ProjectsProblem.keychain
        }
    }

    static func token(_ provider: ProjectsProvider) throws -> String? {
        var lookup = query(provider)
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8), !token.isEmpty else { throw ProjectsProblem.keychain }
        return token
    }

    static func save(_ token: String?, for provider: ProjectsProvider) throws {
        let lookup = query(provider)
        guard let token else {
            let status = SecItemDelete(lookup as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw ProjectsProblem.keychain }
            return
        }
        let value = Data(token.utf8)
        let status = SecItemUpdate(lookup as CFDictionary, [kSecValueData as String: value] as CFDictionary)
        if status == errSecItemNotFound {
            var item = lookup
            item[kSecValueData as String] = value
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ProjectsProblem.keychain }
        } else if status != errSecSuccess {
            throw ProjectsProblem.keychain
        }
    }
}
