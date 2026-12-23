/// Takes the comments out of a statement with the steps of the lexer of each server (`sql_lex.cc`), one byte at a time.
struct SimpleServer {
    enum Product: CaseIterable {
        case mysql
        /// Before it had versions of six digits.
        case oldMySQL
        case mariaDB, tiDB
    }

    let product: Product
    let version: Int

    /// `nil` if it is a syntax error.
    func code(of text: [UInt8]) -> [UInt8]? {
        var code: [UInt8] = [], index = 0, isInComment = false
        func byte(_ index: Int) -> UInt8 { index < text.count ? text[index] : 0 }
        while index < text.count {
            switch byte(index) {
            case UInt8(ascii: "'"), UInt8(ascii: "\""), UInt8(ascii: "`"):
                let start = index, mark = byte(index)
                index += 1
                while true {
                    guard index < text.count else { return nil }
                    if byte(index) == mark {
                        index += 1
                        if byte(index) != mark { break }
                    } else if byte(index) == UInt8(ascii: "\\"), mark != UInt8(ascii: "`") {
                        index += 1
                    }
                    index += 1
                }
                code += text[start..<min(index, text.count)]
            case UInt8(ascii: "#"): skipLine(text, &index)
            case UInt8(ascii: "-") where byte(index + 1) == UInt8(ascii: "-") && (index + 2 >= text.count || byte(index + 2) <= 0x20): skipLine(text, &index)
            case UInt8(ascii: "/") where byte(index + 1) == UInt8(ascii: "*"):
                code.append(0x20)
                guard let start = startOfCode(text, index) else {
                    guard skipComment(text, &index, nested: hasNesting(text, index)) else { return nil }
                    continue
                }
                isInComment = true
                index = start
            case UInt8(ascii: "*") where byte(index + 1) == UInt8(ascii: "/"):
                guard isInComment else { return nil }
                isInComment = false
                code.append(0x20)
                index += 2
            default:
                code.append(byte(index))
                index += 1
            }
        }
        return isInComment ? nil : code
    }

    private func skipLine(_ text: [UInt8], _ index: inout Int) { while index < text.count, text[index] != 0x0A { index += 1 } }

    /// Where the code of the comment starts, if this server runs it.
    private func startOfCode(_ text: [UInt8], _ index: Int) -> Int? {
        let mark = text[(index + 2)...].prefix(2)
        let letter: Character? = mark.first == UInt8(ascii: "!") ? nil : mark.last == UInt8(ascii: "!") && mark.count == 2 ? Character(Unicode.Scalar(mark.first!)) : " "
        switch (letter, product) {
        case (nil, _), ("M", .mariaDB), ("T", .tiDB): break
        default: return nil
        }
        let start = index + (letter == nil ? 3 : 4)
        let digits = text[start...].prefix(product == .oldMySQL ? 5 : 6).prefix { (0x30...0x39).contains($0) }
        guard digits.count >= 5 else { return start }
        let wanted = digits.reduce(0) { $0 * 10 + Int($1 - 0x30) }
        let runs = switch product {
        case .tiDB: true
        case .mysql, .oldMySQL: wanted <= version
        case .mariaDB: wanted <= version && (letter == "M" || !(50_700...99_999).contains(wanted))
        }
        return runs ? digits.endIndex : nil
    }

    /// Only the comments that the server knows can have another one inside.
    private func hasNesting(_ text: [UInt8], _ index: Int) -> Bool {
        let rest = text[(index + 2)...]
        return rest.first == UInt8(ascii: "!") || (product == .mariaDB && rest.starts(with: "M!".utf8))
    }

    private func skipComment(_ text: [UInt8], _ index: inout Int, nested: Bool) -> Bool {
        index += 2
        while index + 1 < text.count {
            if nested, text[index...].starts(with: "/*".utf8) {
                guard skipComment(text, &index, nested: false) else { return false }
            } else if text[index...].starts(with: "*/".utf8) {
                index += 2
                return true
            } else {
                index += 1
            }
        }
        return false
    }
}
