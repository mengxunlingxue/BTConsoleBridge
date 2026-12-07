import Foundation
import Security

/// Use the requirement from the installed sibling, including its code hash for local ad-hoc builds.
public enum LocalCodeIdentity {
    public static func requirement(for location: URL) throws -> String {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var description: CFString?
        let flags = SecCSFlags()
        let status = SecStaticCodeCreateWithPath(location as CFURL, flags, &code)
        guard status == errSecSuccess, let code else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        let load = SecCodeCopyDesignatedRequirement(code, flags, &requirement)
        guard load == errSecSuccess, let requirement else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(load)) }
        let format = SecRequirementCopyString(requirement, flags, &description)
        guard format == errSecSuccess, let description else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(format)) }
        return description as String
    }
}
