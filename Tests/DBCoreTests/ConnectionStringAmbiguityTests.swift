import DBCore
import Foundation
import Testing

/// Passwords pasted without percent-encoding (CON-3).
@Suite("Connection strings: unescaped passwords")
struct ConnectionStringAmbiguityTests {
    struct Case: Sendable {
        var text: String, user: String?, password: String?, host: String, database: String?, isAmbiguous: Bool
        init(_ text: String, user: String? = "ana", password: String?, host: String = "db.acme.io", database: String? = "shop", isAmbiguous: Bool = false) {
            self.text = text
            self.user = user
            self.password = password
            self.host = host
            self.database = database
            self.isAmbiguous = isAmbiguous
        }
    }

    @Test(arguments: [
        // One reading only.
        Case("postgres://ana:p@ss@db.acme.io/shop", password: "p@ss"),
        Case("postgres://ana:p@@ss@@db.acme.io/shop", password: "p@@ss@"),
        Case("postgres://ana:p#ss@db.acme.io/shop", password: "p#ss"),
        Case("postgres://ana:p/ss@db.acme.io/shop", password: "p/ss"),
        Case("postgres://ana:p:s:s@db.acme.io/shop", password: "p:s:s"),
        Case("postgres://ana:p?ss@db.acme.io/shop", password: "p?ss"),
        Case("postgres://ana:100%@db.acme.io/shop", password: "100%"),
        Case("postgres://ana:%zz%@db.acme.io/shop", password: "%zz%"),
        Case("postgres://ana:a&b=c;d,e!$*()'~|^{}@db.acme.io/shop", password: "a&b=c;d,e!$*()'~|^{}"),
        Case("postgres://ana:[x]@db.acme.io/shop", password: "[x]"),
        Case("postgres://ana:pá$ñ@db.acme.io/shop", password: "pá$ñ"),
        Case("postgres://ana@tenant:pw@db.acme.io/shop", user: "ana@tenant", password: "pw"),
        Case("postgres://ana:p@ss@db.acme.io:5432/shop?sslmode=require", password: "p@ss"),
        Case("postgres://ana:p@ss@[2001:db8::1]:5432/shop", password: "p@ss", host: "2001:db8::1"),
        Case("postgres://ana:p@ss@db.acme.io", password: "p@ss", database: nil),
        // The part after the first `@` also reads as a host.
        Case("postgres://ana:p@ss/word@db.acme.io/shop", password: "p@ss/word", isAmbiguous: true),
        Case("postgres://ana:p@ss#word@db.acme.io/shop", password: "p@ss#word", isAmbiguous: true),
        Case("postgres://ana:p@ss?word@db.acme.io/shop", password: "p@ss?word", isAmbiguous: true),
        Case("postgres://ana:12/34@db.acme.io/shop", password: "12/34", isAmbiguous: true),
        // An `@` in a parameter is legal and separates nothing.
        Case("postgres://ana:pw@db.acme.io/shop?application_name=ana@acme.io", password: "pw"),
        Case("postgres://ana:pw@db.acme.io/shop?a=1&application_name=ana@laptop&b=2", password: "pw"),
        Case("postgres://ana:p@ss@db.acme.io/shop?application_name=ana@acme.io", password: "p@ss"),
        Case("postgres://db.acme.io/shop?application_name=ana@acme.io", user: nil, password: nil),
        // Looks like a parameter, but what follows the last `@` looks like a server.
        Case("postgres://ana:p@db.acme.io/shop?x=1@other.acme.io:5432/y", password: "p", isAmbiguous: true),
    ])
    func splitsAtTheRightPlace(_ item: Case) throws {
        let parsed = try ConnectionStringParser.parse(item.text)
        #expect(parsed.config.username == item.user)
        #expect(parsed.config.password == item.password)
        #expect(parsed.config.primaryHost?.host == item.host)
        #expect(parsed.config.database == item.database)
        #expect(note(parsed, contains: "more than one way") == item.isAmbiguous)
        if let password = item.password, password.count > 2 {
            #expect(!parsed.notes.joined().contains(password))
        }
    }

    @Test func mixedEscapesAreReported() throws {
        // A loose `%` means that nobody encoded the text, so `%20` is part of the password.
        let loose = try ConnectionStringParser.parse("postgres://ana:50%-off%20@db.acme.io/shop")
        #expect(loose.config.password == "50%-off%20")
        #expect(note(loose, contains: "mixes"))
        let mixed = try ConnectionStringParser.parse("postgres://ana:p@ss%21@db.acme.io/shop")
        #expect(mixed.config.password == "p@ss!")
        #expect(note(mixed, contains: "mixes"))
        let encoded = try ConnectionStringParser.parse("postgres://ana:p%40ss%21@db.acme.io/shop")
        #expect(encoded.config.password == "p@ss!")
        #expect(!note(encoded, contains: "mixes"))
    }

    @Test func invalidUTF8StaysAsWritten() throws {
        let parsed = try ConnectionStringParser.parse("postgres://ana:%ff%fe@db.acme.io/shop")
        #expect(parsed.config.password == "%ff%fe")
        #expect(note(parsed, contains: "mixes"))
    }

    @Test func fragmentIsReported() throws {
        let parsed = try ConnectionStringParser.parse("jdbc:mysql://db.acme.io/shop?user=ana&password=a#b")
        #expect(parsed.config.password == "a")
        #expect(note(parsed, contains: "%23"))
    }

    @Test(arguments: ["mongodb+srv://ana:<password>@c0.mongodb.net/shop", "mongodb+srv://ana:<db_password>@c0.mongodb.net/shop",
                      "postgres://ana:[YOUR-PASSWORD]@db.acme.io/shop"])
    func placeholdersAreNotPasswords(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.username == "ana")
        #expect(parsed.config.password == nil)
        #expect(note(parsed, contains: "placeholder"))
    }

    @Test func hostileInputNeverCrashesNorHangs() {
        var generator = SplitMix(seed: 7)
        let pieces = ["postgres://", "mongodb+srv://", "jdbc:", "redis://", "@", ":", "/", "?", "#", "&", "=", "%", "%4", "%00", "%41", "[", "]", ",", "'", "\"", "\\",
                      " ", "\n", "\0", "host=", "port=", "user", "a", "9", "é", "👩‍👩‍👧", "\u{301}", "\u{202E}", "<", ">", "$", "export ", "X=", "::1", "."]
        for _ in 0..<4_000 {
            let text = (0..<Int.random(in: 1...25, using: &generator)).map { _ in pieces.randomElement(using: &generator) ?? "" }.joined()
            _ = ConnectionStringParser.canParse(text)
        }
        let clock = ContinuousClock()
        for piece in ["@", "@a/", "@a?k=v", "a&b=", "://", "postgres://", "%", ",", "[", "'", "\n", "a.", "a=b\n", "::", "host=a "] {
            for prefix in ["postgres://", "", "host=", "'"] {
                let text = prefix + String(repeating: piece, count: 60_000 / piece.utf8.count)
                let elapsed = clock.measure { _ = ConnectionStringParser.canParse(text) }
                #expect(elapsed < .seconds(3), "\(prefix)\(piece)")
            }
        }
    }
}

/// Deterministic, so that a failure can be repeated.
struct SplitMix: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
