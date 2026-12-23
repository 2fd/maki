/// Text written by a requester or taken from a process, made safe to show next to words of the app.
enum UntrustedText {
    private static let maximumMarks = 3

    /// One line with at most `limit` scalars. Invisible and directional characters are left out, because they could hide words
    /// or change their order.
    static func singleLine(_ text: String, limit: Int) -> String {
        var line = String.UnicodeScalarView()
        var count = 0, marks = 0
        var owesSpace = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace || scalar.properties.generalCategory == .control {
                owesSpace = count > 0
                continue
            }
            guard !isHidden(scalar) else { continue }
            // Many marks on one letter cover the lines around it.
            marks = scalar.isMark ? marks + 1 : 0
            guard marks <= maximumMarks else { continue }
            guard count + (owesSpace ? 1 : 0) < limit else {
                line.append("…")
                break
            }
            if owesSpace {
                line.append(" ")
                count += 1
                owesSpace = false
            }
            line.append(scalar)
            count += 1
        }
        return String(line)
    }

    /// The name that a requester gave, on one line, or `nil` if it does not look like a name. It could be a connection string then, and
    /// those have passwords.
    static func name(_ text: String, limit: Int) -> String? {
        let line = singleLine(text, limit: limit)
        let isName = line.unicodeScalars.allSatisfy { scalar in
            scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar.isMark || " -_.()".unicodeScalars.contains(scalar)
        }
        return isName && !line.isEmpty ? line : nil
    }

    /// Names with these characters are refused instead of cleaned: the text shown must be the text used.
    static func hasHiddenCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.generalCategory == .control || isHidden($0) }
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: true
        default: scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}

private extension Unicode.Scalar {
    var isMark: Bool {
        switch properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .spacingMark: true
        default: false
        }
    }
}
