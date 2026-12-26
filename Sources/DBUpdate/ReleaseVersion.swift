/// A version of the app: three numbers, compared as numbers.
public struct ReleaseVersion: Sendable, Hashable, Comparable, CustomStringConvertible {
    public let major, minor, patch: Int

    /// Only for the exact text of a version, such as `0.10.0`. This is what makes text from outside safe to use in an address or a message:
    /// what goes there is written again from the numbers.
    public init?(_ text: String) {
        guard text.utf8.count <= 20 else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard parts.count == 3, let major = parts[0], let minor = parts[1], let patch = parts[2], major >= 0, minor >= 0, patch >= 0 else { return nil }
        (self.major, self.minor, self.patch) = (major, minor, patch)
        // Without this, `01.2.3` and `+1.2.3` would also be versions.
        guard description == text else { return nil }
    }

    public var description: String { "\(major).\(minor).\(patch)" }

    public static func < (left: Self, right: Self) -> Bool { (left.major, left.minor, left.patch) < (right.major, right.minor, right.patch) }
}
