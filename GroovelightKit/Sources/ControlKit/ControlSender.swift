import Foundation
import Security

/// Who may drive the app over its control port: a process signed by the app's own team, and only Groovelight's app or
/// command line tool.
///
/// The sender's pid travels in the request because CFMessagePort hands the receiver no audit token. That stops other
/// signed apps from using the port, but it cannot prove which process sent a message: a local process could claim
/// another process's pid. (A full fix needs an XPC connection with its audit token.)
public enum ControlSenderPolicy {
    /// The signed identifiers a sender may have: the app and its embedded tool.
    public static let identifiers = [ControlPort.appBundleIdentifier, ControlPort.appBundleIdentifier + ".cli"]

    /// The code requirement a sender must meet, or nil when this build is ad-hoc signed: ad-hoc code has no team, so
    /// there is no identity to compare (debug builds; releases are signed with a Developer ID).
    public static func requirement(teamIdentifier: String?) -> String? {
        guard let teamIdentifier, !teamIdentifier.isEmpty else { return nil }
        let names = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\" and (\(names))"
    }
}

/// Checks a requesting process against a code requirement, with a check that tests can replace.
public struct ControlSenderValidator: Sendable {
    public typealias Check = @Sendable (_ pid: Int32, _ requirement: String) -> Bool

    /// The requirement to check, or nil when there is nothing to check (ad-hoc signing).
    public let requirement: String?
    private let check: Check

    public init(requirement: String?, check: @escaping Check = ControlSenderValidator.systemCheck) {
        self.requirement = requirement
        self.check = check
    }

    /// Whether the process at `pid` may run a request. True when this build has no team identity to check.
    public func allows(pid: Int32?) -> Bool {
        guard let requirement else { return true }
        guard let pid, pid > 0 else { return false }
        return check(pid, requirement)
    }

    /// The validator for this process: the same team as the running app, and a Groovelight binary.
    public static var sameTeam: ControlSenderValidator {
        ControlSenderValidator(requirement: ControlSenderPolicy.requirement(teamIdentifier: teamIdentifier))
    }

    /// This process's team, from its own signature (nil when ad-hoc signed).
    public static var teamIdentifier: String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any] else { return nil }
        return fields[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// Asks the Security framework whether the process at `pid` satisfies `requirement`.
    public static let systemCheck: Check = { pid, requirement in
        let attributes = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess, let code else { return false }
        var parsed: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &parsed) == errSecSuccess, let parsed else { return false }
        return SecCodeCheckValidity(code, [], parsed) == errSecSuccess
    }
}
