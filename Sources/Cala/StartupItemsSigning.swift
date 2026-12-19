import Foundation
import Darwin
import Security

enum StartupSigning {
    static func status(forExecutableAt path: String) -> SignatureStatus {
        // Recheck at entry so direct callers also go through the path protection rules.
        let target = StartupRules.resolve(path, mountedVolumes: StartupScanner.mountedVolumes(),
                                          fs: DarwinFileProbe(), protectedHomes: [NSHomeDirectory()])
        switch target.state {
        case .notChecked, .volumeUnavailable: return .notChecked
        case .notFound: return .failed(ENOENT)
        case .noAccess: return .failed(EACCES)
        case .failed(let code): return .failed(code)
        case .undetermined: return .failed(EINVAL)
        case .present: break
        }
        guard let resolved = target.resolved else { return .failed(EINVAL) }
        let file = open(resolved, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return .notChecked }
        defer { close(file) }
        var info = stat()
        var volume = statfs()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fstatfs(file, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              volume.f_flags & UInt32(MNT_REMOVABLE | MNT_AUTOMOUNTED) == 0 else { return .notChecked }
        let mount = withUnsafeBytes(of: volume.f_mntonname) {
            String(bytes: $0.prefix(while: { $0 != 0 }), encoding: .utf8)
        }
        // Refresh the mount policy in case the path crossed a new mount after resolution.
        let excludedMounts = StartupScanner.mountedVolumes()
        guard let mount, !excludedMounts.contains("/"),
              StartupRules.protection(of: mount, mountedVolumes: excludedMounts) == nil,
              StartupRules.protection(of: resolved, mountedVolumes: excludedMounts) == nil else { return .notChecked }

        // Security can reopen the path after this check. Redirecting that lookup requires
        // local write access. It grants no new access and could cause a macOS TCC prompt.
        return validateLocalExecutable(resolved)
    }

    static func validationFailure(_ code: OSStatus) -> SignatureStatus {
        switch code {
        case errSecCSUnsigned: return .unsigned
        case errSecCSSignatureFailed: return .invalid(code)
        default: return .failed(code)
        }
    }

    private static func validateLocalExecutable(_ path: String) -> SignatureStatus {
        let url = URL(fileURLWithPath: path, isDirectory: false)
        var staticCode: SecStaticCode?
        let creation = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        if creation == errSecCSUnsigned { return .unsigned }
        guard creation == errSecSuccess else { return .failed(creation) }
        guard let staticCode else { return .failed(errSecInternalComponent) }

        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources).union(.noNetworkAccess)
        let validation = SecStaticCodeCheckValidity(staticCode, flags, nil)
        guard validation == errSecSuccess else { return validationFailure(validation) }

        var rawInfo: CFDictionary?
        let copy = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &rawInfo)
        guard copy == errSecSuccess else { return .failed(copy) }
        guard let info = rawInfo as? [String: Any] else { return .failed(errSecInternalComponent) }
        let signatureFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        if signatureFlags & 0x2 != 0 { return .adHoc }

        func matches(_ expression: String) -> Bool {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
                  let requirement else { return false }
            return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
        }

        let kind: SignerKind
        if matches("anchor apple") {
            kind = .apple
        } else if matches("anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.9]") {
            kind = .appStore
        } else if matches("anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]") {
            kind = .developerID
        } else {
            kind = .otherCertificate
        }
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let leaf = (info[kSecCodeInfoCertificates as String] as? [SecCertificate])?.first
        let summary = leaf.flatMap { SecCertificateCopySubjectSummary($0) as String? }
        let name = StartupRules.signerName(leafSummary: summary, teamID: teamID, kind: kind)
        return .valid(SignerIdentity(kind: kind, name: name, teamID: teamID))
    }
}
