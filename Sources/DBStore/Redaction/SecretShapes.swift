/// Credentials that say what they are by themselves, wherever they are: somebody can paste one in the editor, alone or with the name of a
/// variable before it.
extension FoundSecrets {
    /// What the tokens of Cloudflare and Google start with. Turso gives a JWT, whose first part is a JSON object: `eyJ` is `{"` in Base64.
    private static let prefixes = ["cfut_", "cfat_", "cfk_", "cfoat_", "ya29.", "GOCSPX-", "eyJ"].map { Array($0.utf8) }
    /// Shorter ones are words, or the start of a JSON object.
    private static let shortestToken = 24

    mutating func addKnownShapes(in bytes: [UInt8]) {
        addPrivateKeys(in: bytes)
        var index = 0
        while index < bytes.count {
            guard bytes[index].isTokenByte else {
                index += 1
                continue
            }
            let end = bytes[index...].firstIndex { !$0.isTokenByte } ?? bytes.count
            let token = bytes[index..<end]
            if token.count >= Self.shortestToken, Self.prefixes.contains(where: token.starts(with:)) { add(index..<end, texts: [token]) }
            index = end
        }
    }

    /// `-----BEGIN PRIVATE KEY-----` to the line that ends it. Without that line, to the next quote or the end of the text.
    private mutating func addPrivateKeys(in bytes: [UInt8]) {
        let opening = Array("-----BEGIN ".utf8), closing = Array("-----END ".utf8), kind = Array("PRIVATE KEY-----".utf8)
        var index = 0
        while let start = bytes[index...].firstRange(of: opening) {
            let label = bytes[start.upperBound...].prefix(40)
            guard let name = label.firstRange(of: kind) else {
                index = start.upperBound
                continue
            }
            let rest = bytes[name.upperBound...]
            let end = if let mark = rest.firstRange(of: closing) {
                bytes[mark.upperBound...].prefix(40).firstRange(of: kind)?.upperBound ?? mark.upperBound
            } else {
                rest.firstIndex { "'\"`".utf8.contains($0) } ?? bytes.count
            }
            add(start.lowerBound..<end, texts: [bytes[start.lowerBound..<end], bytes[name.upperBound..<end]])
            index = end
        }
    }
}

private extension UInt8 {
    /// Base64 for URLs, and the dots of a JWT.
    var isTokenByte: Bool { (isWordByte && self < 0x80 && self != UInt8(ascii: "$")) || self == UInt8(ascii: "-") || self == UInt8(ascii: ".") }
}
