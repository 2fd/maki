import DBCore
import DBPolicy
import Testing

/// A text that its parser rejects can never run. Who sent it needs the mistake, not a refusal to write.
@Suite struct UnreadableTextTests {
    struct Mistake: Sendable, CustomTestStringConvertible {
        let engine: Engine, text: String, message: String, position: Int
        init(_ engine: Engine, _ text: String, _ message: String, _ position: Int) {
            self.engine = engine
            self.text = text
            self.message = message
            self.position = position
        }
        var testDescription: String { "\(engine.rawValue): \(text)" }
    }

    @Test(arguments: [
        .init(.mongodb, "db.orders.find({at: {$gte: new Date('2024-05-01T10:20:30')}})", "Add a time zone to the date, for example Z.", 36),
        .init(.mongodb, "db.a.sortt({a: 1})", "Unsupported method. Use db.runCommand({…}) for other commands.", 5),
        .init(.redis, "GET \"a", "This quote is never closed.", 4),
        .init(.redis, "GET a\nGET 'b", "This quote is never closed.", 10),
        .init(.memcached, "set a 0 0 5", "Write the value at the end of the line, in quotes.", 11),
        .init(.memcached, "'get' a", "Unknown command.", 0),
    ] as [Mistake])
    func keepsTheMistakeOfTheParser(_ mistake: Mistake) {
        let result = assess(mistake.text, mistake.engine)
        #expect(result.syntaxError == .syntax(message: mistake.message, position: mistake.position))
        #expect(result.readOnlyViolations.first == "The command could not be read. \(mistake.message)")
        #expect(!result.isAllowedReadOnly)
        #expect(result.kind == .unknown)
    }

    @Test func messagesNeverCarryHostileText() {
        for name in ["a\u{202E}b", "a\nb", String(repeating: "x", count: 5_000)] {
            let result = assess("db.a.countDocuments({}, {'\(name.replacingOccurrences(of: "\n", with: "\\n"))': 1})", .mongodb)
            #expect(result.readOnlyViolations == ["The command could not be read. Unsupported option."])
        }
    }

    @Test func otherRefusalsAreNotSyntaxErrors() {
        for (text, engine) in [("SET a 1", Engine.redis), ("FOO", .redis), ("", .mongodb), ("db.a.deleteMany({})", .mongodb), ("delete a", .memcached), ("SELEC 1", .postgres)] {
            #expect(assess(text, engine).syntaxError == nil, "\(text)")
        }
    }
}

