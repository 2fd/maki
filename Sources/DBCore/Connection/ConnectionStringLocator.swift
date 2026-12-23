import Foundation

/// Finds the connection string inside pasted text: quotes, `export X=…`, shell commands, `.env` files (CON-2).
enum ConnectionStringLocator {
    struct URIMatch {
        var scheme: ConnectionScheme
        /// Text after `://`. The second entry, if any, is a longer reading for passwords with unescaped spaces.
        var bodies: [Scalars]
        /// From the scheme to the end of the longest body.
        var whole: Scalars
        /// Everything up to the end of the line.
        var rest: Scalars
    }

    struct Result {
        var first: URIMatch?
        /// Of the first match in the lines of the text.
        var line = Int.max
        var hasMore = false
        var unsupportedScheme: String?
    }

    /// - Parameter kind: what the user chose. It decides what an `https://…` is.
    static func locateURIs(in lines: [Scalars], as kind: ServiceKind? = nil) -> Result {
        var result = Result()
        for (number, line) in lines.enumerated() {
            var index = line.startIndex
            while let separator = nextSchemeSeparator(in: line, from: index) {
                index = separator + 3
                let start = schemeStart(in: line, before: separator)
                let name = String(line[start..<separator])
                guard let scheme = ConnectionScheme(name), isRecognized(scheme, start: line[index...].prefix(longestStart), as: kind) else {
                    if result.unsupportedScheme == nil, !name.isEmpty { result.unsupportedScheme = String(name.prefix(32)) }
                    continue
                }
                guard result.first == nil else {
                    result.hasMore = line.first != "#"
                    return result
                }
                let match = match(scheme, in: line, schemeStart: start, bodyStart: index)
                index = match.bodies[0].endIndex
                (result.first, result.line) = (match, number)
            }
        }
        return result
    }

    /// Any page has an `https://…`, and any file a `file://…`. Only their start is looked at, because a text may have thousands.
    private static func isRecognized(_ scheme: ConnectionScheme, start: Scalars, as kind: ServiceKind?) -> Bool {
        // Another address inside of this one is looked at by itself.
        let end = start.indices.first { start[$0].isBlank || "\"'`<>".unicodeScalars.contains(start[$0]) || start[$0...].starts(with: "://".unicodeScalars) }
        let start = start[..<(end ?? start.endIndex)]
        return switch scheme.service {
        case .web: kind == .turso || LibSQLAddress.isAddress(start) || D1Address.isAddress(start)
        case .file: SQLiteAddress.hasUsualName(start)
        case .libSQL, .d1, .bigQuery, nil: true
        }
    }
    private static let longestStart = 2048

    /// Removes what surrounds a value that is not a URI: quotes, `export`, `NAME=`, `psql`.
    static func unwrap(_ text: Scalars) -> Scalars {
        var rest = text.trimmingBlanks()
        for _ in 0..<5 {
            if let first = rest.first, let closer = closingQuote(for: first),
               let end = closingIndex(of: closer, in: rest, from: rest.startIndex + 1) {
                rest = rest[(rest.startIndex + 1)..<end].trimmingBlanks()
            } else if let value = droppingCommand(rest) ?? droppingAssignment(rest) {
                rest = value.trimmingBlanks()
            } else {
                break
            }
        }
        return rest
    }

    /// Commented lines go last: in a `.env` file they are usually old values.
    static func lines(of text: String) -> [Scalars] {
        let all = text.scalars.split { $0.properties.generalCategory == .control && $0 != "\t" }.map { $0.trimmingBlanks() }
        return all.filter { $0.first != "#" } + all.filter { $0.first == "#" }
    }

    // MARK: URIs

    private static func nextSchemeSeparator(in line: Scalars, from start: Int) -> Int? {
        var index = start
        while index + 2 < line.endIndex {
            if line[index] == ":", line[index + 1] == "/", line[index + 2] == "/" { return index }
            index += 1
        }
        return nil
    }

    private static func schemeStart(in line: Scalars, before separator: Int) -> Int {
        var start = separator
        while start > line.startIndex, line[start - 1].isASCIIAlphanumeric || "+-.".unicodeScalars.contains(line[start - 1]) { start -= 1 }
        while start < separator, !line[start].isASCIILetter { start += 1 }
        return start
    }

    private static func match(_ scheme: ConnectionScheme, in line: Scalars, schemeStart: Int, bodyStart: Int) -> URIMatch {
        let bodies = bodies(in: line, schemeStart: schemeStart, bodyStart: bodyStart)
        return URIMatch(scheme: scheme, bodies: bodies, whole: line[schemeStart..<(bodies.last?.endIndex ?? bodyStart)], rest: line[bodyStart...])
    }

    private static func bodies(in line: Scalars, schemeStart: Int, bodyStart: Int) -> [Scalars] {
        let opener = (isJDBC(line, schemeStart: schemeStart) ? schemeStart - 5 : schemeStart) - 1
        if opener >= line.startIndex, let closer = closingQuote(for: line[opener]),
           let end = closingIndex(of: closer, in: line, from: bodyStart) {
            let body = line[bodyStart..<end]
            // `\"` closes a value inside escaped JSON.
            return [body.last == "\\" ? body.dropLast() : body]
        }
        let rest = line[bodyStart...]
        guard let blank = rest.firstIndex(where: \.isBlank) else { return [droppingTrailingPunctuation(rest)] }
        let word = droppingTrailingPunctuation(rest[..<blank])
        return rest[blank...].contains("@") ? [word, droppingTrailingPunctuation(rest)] : [word]
    }

    private static func isJDBC(_ line: Scalars, schemeStart: Int) -> Bool {
        schemeStart - 5 >= line.startIndex && String(line[(schemeStart - 5)..<schemeStart]).lowercased() == "jdbc:"
    }

    /// A closing bracket stays when it closes one of the text: `/<database>`.
    private static func droppingTrailingPunctuation(_ text: Scalars) -> Scalars {
        let loose = [("[", "]"), ("<", ">"), ("{", "}"), ("(", ")")].filter { !text.contains($0.0) }.map { $0.1 as Unicode.Scalar }
        var result = text
        while let last = result.last, ";,\"'`”’».\\".unicodeScalars.contains(last) || loose.contains(last) { result.removeLast() }
        return result
    }

    // MARK: Servers

    /// Where each address of the text goes, whatever its scheme.
    static func servers(in text: Scalars) -> [(scheme: String, body: Scalars, server: String)] {
        var result: [(scheme: String, body: Scalars, server: String)] = [], next = nextSchemeSeparator(in: text, from: text.startIndex)
        while let separator = next {
            next = nextSchemeSeparator(in: text, from: separator + 3)
            let body = text[(separator + 3)..<(next ?? text.endIndex)].prefix(longestStart).prefix { !$0.isBlank && !"\"'`".unicodeScalars.contains($0) }
            result.append((String(text[schemeStart(in: text, before: separator)..<separator]).lowercased(), body, server(of: body)))
        }
        return result
    }

    /// The host and the port of an address without its scheme, in lowercase: `db.acme.io:5432`. To compare them, not to connect.
    static func server(of body: Scalars) -> String {
        var server = body.prefix(longestStart).prefix { !"/?#\\".unicodeScalars.contains($0) }
        if let at = server.lastIndex(of: "@") { server = server[(at + 1)...] }
        while let last = server.last, ".,;:)]}>\"'`".unicodeScalars.contains(last) { server.removeLast() }
        return String(server).lowercased()
    }

    // MARK: Quotes and prefixes

    private static func closingQuote(for scalar: Unicode.Scalar) -> Unicode.Scalar? {
        switch scalar {
        case "\"", "'", "`": scalar
        case "“": "”"
        case "‘": "’"
        case "«": "»"
        case "<": ">"
        default: nil
        }
    }

    /// The closing quote must end a word, so that quotes inside a password do not cut it.
    static func closingIndex(of closer: Unicode.Scalar, in text: Scalars, from start: Int) -> Int? {
        guard start <= text.endIndex else { return nil }
        return text[start...].indices.first { index in
            guard text[index] == closer else { return false }
            guard index + 1 < text.endIndex else { return true }
            return text[index + 1].isBlank || ",;)]}>\"'`\\".unicodeScalars.contains(text[index + 1])
        }
    }

    private static func droppingCommand(_ text: Scalars) -> Scalars? {
        guard let blank = text.firstIndex(where: \.isBlank), ["export", "set", "psql"].contains(String(text[..<blank])) else { return nil }
        return text[blank...]
    }

    private static func droppingAssignment(_ text: Scalars) -> Scalars? {
        guard let end = text.firstIndex(where: { !$0.isASCIIAlphanumeric && $0 != "_" }), end > text.startIndex,
              !LibpqConninfo.keywords.contains(String(text[..<end])),
              let sign = text[end...].firstIndex(where: { !$0.isBlank }) else { return nil }
        if text[sign] == "=" { return text[(sign + 1)...] }
        // `NAME: value`, but not `host:port`.
        if text[sign] == ":", sign + 1 < text.endIndex, text[sign + 1].isBlank { return text[(sign + 1)...] }
        return nil
    }
}
