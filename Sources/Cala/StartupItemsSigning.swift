import Foundation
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
        // Security can interpret directories as bundles and look for other files inside them.
        guard DarwinFileProbe().lstat(resolved) == .file else { return .failed(EFTYPE) }

        let url = URL(fileURLWithPath: resolved, isDirectory: false)
        var staticCode: SecStaticCode?
        let creation = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        if creation == errSecCSUnsigned { return .unsigned }
        guard creation == errSecSuccess else { return .failed(creation) }
        guard let staticCode else { return .failed(errSecInternalComponent) }

        let flags = SecCSFlags(rawValue: kSecCSDoNotValidateResources)
        let validation = SecStaticCodeCheckValidity(staticCode, flags, nil)
        if validation == errSecCSUnsigned { return .unsigned }
        if validation == errSecCSStaticCodeNotFound || validation == errSecCSSignatureNotVerifiable {
            return .failed(validation)
        }
        guard validation == errSecSuccess else { return .invalid(validation) }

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
