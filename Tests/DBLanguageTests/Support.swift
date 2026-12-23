import DBCore
import DBLanguage
import Testing

func significant(_ text: String, _ dialect: SQLDialect) -> [SQLToken] {
    SQLLexer.tokenize(text, dialect: dialect).filter { $0.kind != .whitespace }
}

/// Text of every token except whitespace.
func pieces(_ text: String, _ dialect: SQLDialect) -> [String] { significant(text, dialect).map(\.text) }

func kinds(_ text: String, _ dialect: SQLDialect) -> [SQLToken.Kind] { significant(text, dialect).map(\.kind) }

func slice(_ text: String, _ range: Range<Int>) -> String {
    String(decoding: Array(text.utf16)[range], as: UTF16.self)
}

/// Position of the syntax error thrown by `body`; records an issue when it throws anything else or nothing.
func syntaxErrorPosition(sourceLocation: SourceLocation = #_sourceLocation, _ body: () throws -> Void) -> Int? {
    do {
        try body()
        Issue.record("no error was thrown", sourceLocation: sourceLocation)
    } catch DBError.syntax(_, let position) {
        return position
    } catch {
        Issue.record("unexpected error: \(error)", sourceLocation: sourceLocation)
    }
    return nil
}

/// Deterministic, so a failure can be reproduced from its seed.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
