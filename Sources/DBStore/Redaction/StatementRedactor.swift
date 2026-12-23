import DBCore

/// A statement that is safe to store.
public struct Redaction: Sendable, Hashable {
    public var statement: String
    /// The error message of the statement, which servers often fill with parts of it.
    public var error: String?
    public var containsSecrets: Bool
}

/// Removes credentials from statements before they are stored (CON-9).
///
/// It recognises statements that manage credentials, values next to a name such as `password`, and connection strings.
/// When in doubt it removes too much. A secret in a place that nothing gives away, such as `SELECT 'hunter2'`, stays.
public enum StatementRedactor {
    /// Replaces each secret. It is not valid in any engine, so a redacted statement fails instead of setting this as a password.
    public static let marker = "<redacted secret>"

    /// `engine == nil` applies the rules of every engine.
    public static func redact(_ statement: String, error: String? = nil, engine: Engine?) -> Redaction {
        let bytes = Array(statement.utf8)
        var found = FoundSecrets()
        found.addURLPasswords(in: bytes)
        found.addKnownShapes(in: bytes)
        for dialect in StatementDialect.readings(of: engine) {
            var finder = StatementSecretFinder(dialect: dialect, found: found)
            finder.scan(bytes)
            found = finder.found
        }
        if engine == .redis || engine == nil { RedisSecretFinder.scan(bytes, into: &found) }
        if engine == .memcached || engine == nil { MemcachedSecretFinder.scan(bytes, into: &found) }
        if engine?.isKeyValue != false { ConsoleContentFinder.scan(bytes, into: &found) }
        return found.redaction(of: bytes, error: error)
    }

    /// A name that a requester gave for a connection. It may be a connection string instead, also one without a scheme.
    static func redact(connectionName: String, error: String?) -> Redaction {
        let bytes = Array(connectionName.utf8)
        var found = FoundSecrets()
        found.addURLPasswords(in: bytes)
        if found.ranges.isEmpty { found.addPassword(inAuthority: bytes.indices, of: bytes) }
        found.addKnownShapes(in: bytes)
        var finder = StatementSecretFinder(dialect: .mongo, found: found)
        finder.scanContent(bytes, bytes.indices)
        return finder.found.redaction(of: bytes, error: error)
    }
}

/// Byte ranges to remove, and the texts to look for in the error message.
struct FoundSecrets {
    private(set) var ranges: [Range<Int>] = []
    private var texts: Set<String> = []

    mutating func add(_ range: Range<Int>, texts: [ArraySlice<UInt8>]) {
        guard !range.isEmpty else { return }
        ranges.append(range)
        for text in texts where !text.isEmpty { self.texts.insert(String(decoding: text, as: UTF8.self)) }
    }

    mutating func add(_ other: FoundSecrets) {
        ranges += other.ranges
        texts.formUnion(other.texts)
    }

    func redaction(of bytes: [UInt8], error: String?) -> Redaction {
        Redaction(statement: ranges.isEmpty ? String(decoding: bytes, as: UTF8.self) : Self.replace(ranges, in: bytes),
                  error: ranges.isEmpty ? error : error.map(scrubbed), containsSecrets: !ranges.isEmpty)
    }

    private static func replace(_ ranges: [Range<Int>], in bytes: [UInt8]) -> String {
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count)
        var copied = 0
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if range.lowerBound >= copied {
                output += bytes[copied..<range.lowerBound]
                output += Array(StatementRedactor.marker.utf8)
            }
            copied = max(copied, range.upperBound)
        }
        output += bytes[copied...]
        return String(decoding: output, as: UTF8.self)
    }

    /// Servers quote parts of the statement, sometimes cut in the middle of a secret. The secrets go away wherever they
    /// are, and then everything from the first quote.
    func scrubbed(_ message: String) -> String {
        // A bulk insert may hide thousands of values. Looking for each would take longer than the message is worth.
        guard texts.count <= 1_000 else { return StatementRedactor.marker }
        let bytes = Array(message.utf8)
        let ranges = texts.flatMap { bytes.ranges(of: Array($0.utf8)) }
        let message = Self.replace(ranges, in: bytes)
        guard let quote = message.firstIndex(where: { "'\"`«»„“”‘’".contains($0) }) else { return message }
        return message[..<quote] + StatementRedactor.marker
    }

    /// `scheme://user:password@host?authToken=secret`. The password may hold unescaped characters, so it ends at the last `@` (CON-3).
    mutating func addURLPasswords(in bytes: [UInt8]) {
        var index = 0
        while index + 2 < bytes.count {
            guard bytes[index] == UInt8(ascii: ":"), bytes[index + 1] == UInt8(ascii: "/"), bytes[index + 2] == UInt8(ascii: "/") else {
                index += 1
                continue
            }
            let start = index + 3
            var end = start
            while end < bytes.count, bytes[end] > UInt8(ascii: " "), !"'\"`".utf8.contains(bytes[end]) { end += 1 }
            addPassword(inAuthority: start..<end, of: bytes)
            addParameters(in: start..<end, of: bytes)
            index = end
        }
    }

    /// `?name=value&name=value`, and the `;name=value` of JDBC.
    private mutating func addParameters(in range: Range<Int>, of bytes: [UInt8]) {
        for parameter in bytes[range].split(whereSeparator: { "?&;".utf8.contains($0) }).dropFirst() {
            guard let equals = parameter.firstIndex(of: UInt8(ascii: "=")), parameter.startIndex < equals else { continue }
            let name = String(decoding: parameter[..<equals], as: UTF8.self).lowercased()
            guard SecretNames.isSecret(name) || SecretNames.isSecretParameter(name) else { continue }
            add(equals + 1..<parameter.endIndex, texts: [bytes[equals + 1..<parameter.endIndex]])
        }
    }

    /// `user:password@host`
    mutating func addPassword(inAuthority range: Range<Int>, of bytes: [UInt8]) {
        let authority = bytes[range]
        guard let colon = authority.firstIndex(where: { ":/?#".utf8.contains($0) }), bytes[colon] == UInt8(ascii: ":"),
              let at = authority.lastIndex(of: UInt8(ascii: "@")), colon < at else { return }
        add(colon + 1..<at, texts: [bytes[colon + 1..<at]])
    }
}

/// Decides which names announce a secret. Names are compared in lowercase.
enum SecretNames {
    private static let fragments = ["password", "passwd", "passphrase", "pwd", "secret", "credential", "apikey", "api_key", "accesskey",
                                    "access_key", "privatekey", "private_key", "pvtkey", "encryption_key", "keyset"]
    private static let suffixes = ["_pass", "accesstoken", "access_token", "authtoken", "auth_token", "sessiontoken", "session_token",
                                   "refreshtoken", "refresh_token", "apitoken", "api_token", "bearer_token"]
    /// Functions that take a password or a key as an argument.
    private static let functions: Set = ["crypt", "encrypt", "decrypt", "hmac", "aes_encrypt", "aes_decrypt", "des_encrypt", "des_decrypt",
                                         "pgp_sym_encrypt", "pgp_sym_decrypt", "pgp_sym_encrypt_bytea", "pgp_sym_decrypt_bytea",
                                         "decrypt_string", "decrypt_bytes", "deterministic_encrypt", "deterministic_decrypt_string",
                                         "deterministic_decrypt_bytes", "keyset_from_json", "add_key_from_raw_bytes"]
    /// Names that only mean a secret in the parameters of a URL.
    private static let parameters: Set = ["token", "jwt", "key", "sig", "signature", "x-amz-signature", "x-goog-signature", "auth"]

    static func isSecret(_ name: String) -> Bool {
        name == "pass" || suffixes.contains(where: name.hasSuffix) || fragments.contains(where: name.contains)
    }
    static func takesSecret(_ function: String) -> Bool { functions.contains(function) }
    static func isSecretParameter(_ name: String) -> Bool { parameters.contains(name) }

    /// Keys of Redis and Memcached are paths, such as `user:7:password`. A part of one announces a secret only if it ends like one,
    /// so `password-hint` does not.
    static func isSecretKey(_ key: String) -> Bool {
        key.split { ":./".contains($0) }.contains { part in
            // `passwords`, `password_hash`
            let stem = part.hasSuffix("hash") ? part.dropLast(part.hasSuffix("_hash") || part.hasSuffix("-hash") ? 5 : 4) : part.hasSuffix("s") ? part.dropLast() : part
            return [part, stem].contains { name in
                name == "pass" || suffixes.contains(where: name.hasSuffix) || fragments.contains(where: name.hasSuffix)
            }
        }
    }
}
