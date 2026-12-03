import Foundation

enum RecentUsers {
    static func isValidShortName(_ name: String) -> Bool {
        let bytes = name.utf8
        guard let first = bytes.first, bytes.count <= 255, isAlphanumeric(first) else { return false }
        return bytes.dropFirst().allSatisfy { isAlphanumeric($0) || $0 == 45 || $0 == 46 || $0 == 95 }
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    static func prioritizing(_ name: String, in users: [String]) -> [String] {
        var seen = Set([Array(name.utf8)])
        return [name] + users.filter { seen.insert(Array($0.utf8)).inserted }
    }
}

struct LoginVisibility {
    static let keys = ["HiddenUsersList", "HideLocalUsers", "HideAdminUsers", "SHOWOTHERUSERS_MANAGED", "SHOWFULLNAME"]

    private let hiddenNames: [String]
    private let hidesAllLocal: Bool
    let hidesAdmins: Bool

    init?(preferences: [String: Any]) {
        func flag(_ key: String) -> Bool? {
            guard let value = preferences[key] else { return false }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
            return number.boolValue
        }
        guard let names = (preferences["HiddenUsersList"] ?? []) as? [String],
              let hideLocal = flag("HideLocalUsers"), let hideAdmins = flag("HideAdminUsers"),
              let showFullName = flag("SHOWFULLNAME"),
              flag("SHOWOTHERUSERS_MANAGED") != nil else { return nil }
        // SHOWOTHERUSERS_MANAGED only controls the Other… row; it does not hide named local accounts.
        hiddenNames = names
        hidesAllLocal = hideLocal || showFullName
        hidesAdmins = hideAdmins
    }

    func shows(names: [String], hiddenAttribute: Any?, isAdmin: Bool) -> Bool {
        guard !hidesAllLocal, !hidesAdmins || !isAdmin, let canonical = names.first,
              canonical.caseInsensitiveCompare("guest") != .orderedSame else { return false }
        if let hiddenAttribute {
            guard let values = hiddenAttribute as? [String], values.allSatisfy({ $0 == "0" }) else { return false }
        }
        return !hiddenNames.contains { hidden in names.contains { $0.caseInsensitiveCompare(hidden) == .orderedSame } }
    }
}
