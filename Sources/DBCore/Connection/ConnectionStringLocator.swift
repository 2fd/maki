import Foundation

/// Finds the connection string inside pasted text: quotes, `export X=…`, shell commands, `.env` files (CON-2).
enum ConnectionStringLocator {
    struct URIMatch {
        var scheme: ConnectionScheme
        /// Text after `://`. The second entry, if any, is a longer reading for passwords with unescaped spaces.
        var bodies: [Scalars]
    }

    struct Result {
        var first: URIMatch?
        var hasMore = false
        var unsupportedScheme: String?
    }

    static func locateURIs(in text: String) -> Result {
        var result = Result()
        for line in lines(of: text) {
            var index = line.startIndex
            while let separator = nextSchemeSeparator(in: line, from: index) {
                index = separator + 3
                let start = schemeStart(in: line, before: separator)
                let name = String(line[start..<separator])
                guard let scheme = ConnectionScheme(name) else {
                    if result.unsupportedScheme == nil, !name.isEmpty { result.unsupportedScheme = String(name.prefix(32)) }
                    continue
                }
                guard result.first == nil else {
                    result.hasMore = line.first != "#"
                    return result
                }
                let match = URIMatch(scheme: scheme, bodies: bodies(in: line, schemeStart: start, bodyStart: index))
                index = match.bodies[0].endIndex
                result.first = match
            }
        }
        return result
    }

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

    private static func bodies(in line: Scalars, schemeStart: Int, bodyStart: Int) -> [Scalars] {
        let opener = isJDBC(line, schemeStart: schemeStart) ? schemeStart - 6 : schemeStart - 1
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

    private static func droppingTrailingPunctuation(_ text: Scalars) -> Scalars {
        var result = text
        while let last = result.last, ";,)}>\"'`”’».\\".unicodeScalars.contains(last) || (last == "]" && !result.contains("[")) {
            result.removeLast()
        }
        return result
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
    private static func closingIndex(of closer: Unicode.Scalar, in text: Scalars, from start: Int) -> Int? {
        text[start...].indices.first { index in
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
