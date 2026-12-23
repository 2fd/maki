/// A value with secrets. Default printing would leak them through logs, string interpolation and `dump` (CON-9), so it only shows its
/// `description`, which must not have any.
public protocol Redacted: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension Redacted {
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["description": description]) }
}
