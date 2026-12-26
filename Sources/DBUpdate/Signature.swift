import DBCore
import Foundation
import Security

/// Who has to have signed something, in the language of code requirements of Apple (UPD-5).
public struct SignatureCheck: Sendable {
    let requirement: String
    /// Asks Apple whether the certificate was revoked.
    var asksForRevocation = true

    init(requirement: String) { self.requirement = requirement }

    /// Signed with the Developer ID Application certificate of a team, and notarized.
    private init(team: String, identifier: String?) {
        let who = [
            identifier.map { #"identifier "\#($0)""# },
            "anchor apple generic",
            // The intermediate certificate of Developer ID, and the kind for apps.
            "certificate 1[field.1.2.840.113635.100.6.2.6] exists",
            "certificate leaf[field.1.2.840.113635.100.6.1.13] exists",
            #"certificate leaf[subject.OU] = "\#(team)""#,
            "notarized",
        ]
        self.init(requirement: who.compactMap(\.self).joined(separator: " and "))
    }

    public static func app(_ identifier: String = AppIdentity.bundleIdentifier, team: Team) -> SignatureCheck { SignatureCheck(team: team.identifier, identifier: identifier) }
    /// A disk image has no identifier of its own: `codesign` takes the name of the file.
    static func diskImage(team: Team) -> SignatureCheck { SignatureCheck(team: team.identifier, identifier: nil) }

    /// Without the question to Apple. For a second look at what already passed, when the network may be gone.
    var withoutNetwork: SignatureCheck {
        var check = self
        check.asksForRevocation = false
        return check
    }

    /// Everything counts: the executable of each architecture, the resources, the code inside, and files that should not be there.
    ///
    /// With one thread: its own way to use several waits for ever when many checks hold all of them, and the app is small.
    func check(_ url: URL) throws(UpdateError) {
        var code: SecStaticCode?, rule: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess, let rule else { throw .notTrusted }
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { throw .notTrusted }
        var flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures | kSecCSRestrictSymlinks | kSecCSRestrictSidebandData
                                         | kSecCSSingleThreaded)
        if asksForRevocation { flags.insert(.enforceRevocationChecks) }
        switch SecStaticCodeCheckValidity(code, flags, rule) {
        case errSecSuccess: return
        case errSecCSReqFailed, errSecCSUnsigned: throw .notTrusted
        default: throw .modified
        }
    }
}

/// The ten characters with which Apple names a developer.
public struct Team: Sendable, Hashable {
    let identifier: String

    /// It goes into a requirement, so nothing else is accepted.
    init?(_ identifier: String) {
        guard identifier.wholeMatch(of: /[A-Z0-9]{10}/) != nil else { return nil }
        self.identifier = identifier
    }

    /// The team that signed the app that is running, according to macOS. `nil` for an ad-hoc signature, or if its files are not the ones that
    /// were opened.
    public static func ofThisApp() -> Team? {
        var code: SecCode?, onDisk: SecStaticCode?, apple: SecRequirement?, information: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              // Without a certificate of Apple, a signature can say that it is of any team.
              SecRequirementCreateWithString("anchor apple generic" as CFString, [], &apple) == errSecSuccess, let apple,
              SecCodeCheckValidity(code, [], apple) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &onDisk) == errSecSuccess, let onDisk,
              SecCodeCopySigningInformation(onDisk, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String else { return nil }
        return Team(team)
    }
}
