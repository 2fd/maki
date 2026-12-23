/// One statement of a text typed in the editor.
struct DemoStatement {
    /// Without leading comments and blanks, nor the final semicolon.
    let text: String
    /// UTF-16 offset of `text` in the whole input.
    let offset: Int

    /// First word, in lowercase.
    var command: String { text.prefix { $0.isLetter || $0 == "_" }.lowercased() }

    /// Splits at the semicolons outside quotes and comments. It does not know dollar quotes.
    static func split(_ input: String) -> [DemoStatement] {
        let units = Array(input.utf16)
        var statements: [DemoStatement] = []
        var start: Int?, end = 0, index = 0

        func at(_ position: Int) -> Unicode.Scalar? { position < units.count ? Unicode.Scalar(units[position]) : nil }
        func skip(past first: Unicode.Scalar, _ second: Unicode.Scalar? = nil) {
            while index < units.count, at(index) != first || (second != nil && at(index + 1) != second) { index += 1 }
            index = min(units.count, index + (second == nil ? 1 : 2))
        }
        func finish() {
            if let first = start { statements.append(DemoStatement(text: String(decoding: units[first..<end], as: UTF16.self), offset: first)) }
            start = nil
        }

        while index < units.count {
            let scalar = at(index)
            switch scalar {
            case ";":
                finish()
                index += 1
                continue
            case "-" where at(index + 1) == "-":
                skip(past: "\n")
                continue
            case "/" where at(index + 1) == "*":
                index += 2
                skip(past: "*", "/")
                continue
            case " ", "\t", "\n", "\r":
                index += 1
                continue
            default: break
            }
            if start == nil { start = index }
            index += 1
            if let scalar, scalar == "'" || scalar == "\"" || scalar == "`" { skip(past: scalar) }
            end = index
        }
        finish()
        return statements
    }
}
