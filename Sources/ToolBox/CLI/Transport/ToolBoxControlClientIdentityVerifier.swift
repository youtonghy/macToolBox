import Darwin
import Foundation
import Security

/// Kernel-reported identity of a process connected to the control socket.
struct ToolBoxControlPeerIdentity {
    var processIdentifier: Int32
    var effectiveUserIdentifier: uid_t
    /// Identifies one specific process instance, so unlike a bare pid it
    /// cannot be recycled by another process between accept and validation.
    var auditToken: audit_token_t?

    /// Reads the peer credentials of an accepted `AF_UNIX` socket.
    static func read(fromSocket descriptor: Int32) -> ToolBoxControlPeerIdentity? {
        var userIdentifier: uid_t = 0
        var groupIdentifier: gid_t = 0
        guard getpeereid(descriptor, &userIdentifier, &groupIdentifier) == 0 else {
            return nil
        }

        var processIdentifier: Int32 = 0
        var processIdentifierLength = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(
            descriptor,
            SOL_LOCAL,
            LOCAL_PEEREPID,
            &processIdentifier,
            &processIdentifierLength
        ) != 0 {
            processIdentifier = 0
        }

        var token = audit_token_t()
        var tokenLength = socklen_t(MemoryLayout<audit_token_t>.size)
        let tokenResult = getsockopt(
            descriptor,
            SOL_LOCAL,
            LOCAL_PEERTOKEN,
            &token,
            &tokenLength
        )
        let hasToken = tokenResult == 0
            && tokenLength == socklen_t(MemoryLayout<audit_token_t>.size)

        return ToolBoxControlPeerIdentity(
            processIdentifier: processIdentifier,
            effectiveUserIdentifier: userIdentifier,
            auditToken: hasToken ? token : nil
        )
    }
}

enum ToolBoxControlPeerDecision: Equatable {
    case accepted
    case differentUser
    case missingAuditToken
    case codeUnavailable(OSStatus)
    case requirementNotSatisfied(OSStatus)

    var isAccepted: Bool { self == .accepted }
}

/// Accepts only same-user processes whose running code satisfies the
/// designated requirement of the `toolbox` helper embedded in this app.
final class ToolBoxControlClientIdentityVerifier: @unchecked Sendable {
    let codeSigningRequirement: String

    private let requirement: SecRequirement
    private let expectedUserIdentifier: uid_t

    convenience init(expectedHelperURL: URL) throws {
        let expectedURL = expectedHelperURL.standardizedFileURL
        let values: URLResourceValues
        do {
            values = try expectedURL.resourceValues(forKeys: [
                .isRegularFileKey,
                .isSymbolicLinkKey,
                .isExecutableKey,
            ])
        } catch {
            throw ToolBoxControlTransportError.expectedHelperMissing(expectedURL.path)
        }
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              values.isExecutable == true
        else {
            throw ToolBoxControlTransportError.expectedHelperMissing(expectedURL.path)
        }

        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(expectedURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode
        else {
            throw ToolBoxControlTransportError.invalidExpectedHelper(expectedURL.path)
        }
        let validationFlags = SecCSFlags(
            rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate
        )
        guard SecStaticCodeCheckValidity(staticCode, validationFlags, nil) == errSecSuccess
        else {
            throw ToolBoxControlTransportError.invalidExpectedHelper(expectedURL.path)
        }

        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement
        else {
            throw ToolBoxControlTransportError.codeRequirementUnavailable(expectedURL.path)
        }
        var requirementText: CFString?
        guard SecRequirementCopyString(requirement, [], &requirementText) == errSecSuccess,
              let requirementText
        else {
            throw ToolBoxControlTransportError.codeRequirementUnavailable(expectedURL.path)
        }

        try self.init(
            codeSigningRequirement: requirementText as String,
            source: expectedURL.path
        )
    }

    init(
        codeSigningRequirement: String,
        expectedUserIdentifier: uid_t = geteuid(),
        source: String = "requirement"
    ) throws {
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(
            codeSigningRequirement as CFString,
            [],
            &requirement
        ) == errSecSuccess,
            let requirement
        else {
            throw ToolBoxControlTransportError.codeRequirementUnavailable(source)
        }
        self.codeSigningRequirement = codeSigningRequirement
        self.requirement = requirement
        self.expectedUserIdentifier = expectedUserIdentifier
    }

    func evaluate(_ peer: ToolBoxControlPeerIdentity) -> ToolBoxControlPeerDecision {
        guard peer.effectiveUserIdentifier == expectedUserIdentifier else {
            return .differentUser
        }
        guard var token = peer.auditToken else {
            return .missingAuditToken
        }

        let tokenData = Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
        let attributes = [kSecGuestAttributeAudit: tokenData] as CFDictionary
        var code: SecCode?
        let lookupStatus = SecCodeCopyGuestWithAttributes(nil, attributes, [], &code)
        guard lookupStatus == errSecSuccess, let code else {
            return .codeUnavailable(lookupStatus)
        }

        let validityStatus = SecCodeCheckValidity(code, [], requirement)
        guard validityStatus == errSecSuccess else {
            return .requirementNotSatisfied(validityStatus)
        }
        return .accepted
    }

    func accepts(_ peer: ToolBoxControlPeerIdentity) -> Bool {
        evaluate(peer).isAccepted
    }
}
