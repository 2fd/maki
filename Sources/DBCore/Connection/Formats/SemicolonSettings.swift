import Foundation

/// `Name=value;Other name=value`, as in ADO.NET, ODBC and the JDBC driver of BigQuery. Names are in lowercase and without spaces, `-` nor `_`.
enum SemicolonSettings {
    static func parse(_ text: Scalars) -> [String: String] {
        var result: [String: String] = [:]
        var index = text.startIndex
        while index < text.endIndex {
            guard let equals = text[index...].firstIndex(where: { $0 == "=" || $0 == ";" }) else { break }
            guard text[equals] == "=" else { index = equals + 1; continue }
            let name = ConnectionParameters.normalized(String(text[index..<equals])).filter { !$0.isWhitespace }
            let end = endOfValue(in: text, from: equals + 1)
            var value = text[(equals + 1)..<end].trimmingBlanks()
            if value.count > 1, let first = value.first, first == value.last, first == "\"" || first == "'" { value = value.dropFirst().dropLast() }
            result[name] = String(value)
            index = end + 1
        }
        return result
    }

    /// A value can be JSON or between braces, with its own `;`.
    private static func endOfValue(in text: Scalars, from start: Int) -> Int {
        guard text[start...].first == "{" else { return text[start...].firstIndex(of: ";") ?? text.endIndex }
        var depth = 0, isQuoted = false, isEscaped = false
        for index in text[start...].indices {
            let scalar = text[index]
            if isEscaped { isEscaped = false; continue }
            switch scalar {
            case "\\": isEscaped = true
            case "\"": isQuoted.toggle()
            case "{" where !isQuoted: depth += 1
            case "}" where !isQuoted: depth -= 1
            case ";" where !isQuoted && depth <= 0: return index
            default: break
            }
        }
        return text.endIndex
    }
}
