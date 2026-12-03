import Foundation
import Darwin.membership
import OpenDirectory
import OSLog

private let log = Logger(subsystem: "local.cala.login-focus", category: "daemon")
private let domain = "com.apple.loginwindow" as CFString
private let recentUsersKey = "RecentUsers" as CFString

private func localUserStatus(_ name: String) throws -> Int32 {
    let hiddenAttribute = "dsAttrTypeNative:IsHidden"
    let attributes = [kODAttributeTypeUniqueID, kODAttributeTypeRecordName, hiddenAttribute]
    let node = try ODNode(session: ODSession.default(), name: "/Local/Default")
    let record = try node.record(withRecordType: kODRecordTypeUsers, name: name, attributes: attributes)
    let details = try record.recordDetails(forAttributes: attributes)
    guard let names = details[kODAttributeTypeRecordName] as? [String], let canonical = names.first,
          canonical.utf8.elementsEqual(name.utf8),
          let uidText = (details[kODAttributeTypeUniqueID] as? [String])?.first,
          let uid = Int32(uidText), uid >= 500 else { return ENOENT }
    var preferences: [String: Any] = [:]
    for key in LoginVisibility.keys {
        // The effective value includes system-managed preferences.
        preferences[key] = CFPreferencesCopyAppValue(key as CFString, domain)
    }
    guard let visibility = LoginVisibility(preferences: preferences),
          visibility.shows(names: names, hiddenAttribute: details[hiddenAttribute], isAdmin: false) else { return EACCES }
    if visibility.hidesAdmins {
        let key = kODAttributeTypePrimaryGroupID
        let admins = try node.record(withRecordType: kODRecordTypeGroups, name: "admin", attributes: [key])
        guard let gidText = try admins.values(forAttribute: key).first as? String,
              let gid = UInt32(gidText) else { return EACCES }
        var user = UUID().uuid
        var group = UUID().uuid
        var member: Int32 = 0
        guard mbr_uid_to_uuid(UInt32(uid), &user) == 0, mbr_gid_to_uuid(gid, &group) == 0,
              mbr_check_membership(&user, &group, &member) == 0, member == 0 else { return EACCES }
    }
    return 0
}

private final class LoginFocusService: NSObject, LoginFocusXPC, NSXPCListenerDelegate {
    // All connections share one lock for the read/modify/write of RecentUsers.
    private let lock = NSLock()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Any local client can reorder visible local accounts. This only selects a login row;
        // loginwindow still authenticates the user, and the service exposes no other writes.
        connection.exportedInterface = NSXPCInterface(with: LoginFocusXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func version(withReply reply: @escaping (Int32, Int32) -> Void) {
        reply(loginFocusRevision, loginFocusProtocol)
    }

    func prioritize(_ shortName: String, before deadline: UInt64, withReply reply: @escaping (Int32) -> Void) {
        let result = updateRecentUsers(shortName, before: deadline)
        if result != 0 { log.error("RecentUsers update failed (code \(result, privacy: .public))") }
        reply(result)
    }

    private func updateRecentUsers(_ name: String, before deadline: UInt64) -> Int32 {
        guard RecentUsers.isValidShortName(name) else { return EINVAL }
        lock.lock()
        defer { lock.unlock() }
        guard DispatchTime.now().uptimeNanoseconds < deadline else { return ETIMEDOUT }
        guard CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost) else { return EIO }
        let status = (try? localUserStatus(name)) ?? ENOENT
        guard status == 0 else { return status }
        let value = CFPreferencesCopyValue(recentUsersKey, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
        guard let users = (value ?? [] as CFArray) as? [String] else { return EIO }
        let updated = RecentUsers.prioritizing(name, in: users)
        // An expired request should not move the selection after Cala has already fallen back.
        guard DispatchTime.now().uptimeNanoseconds < deadline else { return ETIMEDOUT }
        CFPreferencesSetValue(recentUsersKey, updated as CFArray, domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost)
        return CFPreferencesSynchronize(domain, kCFPreferencesAnyUser, kCFPreferencesAnyHost) ? 0 : EIO
    }
}

guard geteuid() == 0, CommandLine.arguments.count == 2 else {
    log.fault("Login focus daemon requires its system launch job")
    exit(EXIT_FAILURE)
}
let label = CommandLine.arguments[1]
guard label.hasSuffix(loginFocusServiceSuffix),
      CommandLine.arguments[0] == "/Library/PrivilegedHelperTools/" + label else {
    log.fault("Login focus daemon received an invalid launch job")
    exit(EXIT_FAILURE)
}
let listener = NSXPCListener(machServiceName: label)
private let service = LoginFocusService()
listener.delegate = service
listener.resume()
withExtendedLifetime((listener, service)) { dispatchMain() }
