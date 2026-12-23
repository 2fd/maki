import DBCore

/// Turns mongosh-like text into database commands (DOC-2): `db.users.find({age: {$gt: 21}}).limit(10)`,
/// `show collections`, `db.runCommand({…})` or a command document alone. JavaScript is never evaluated: whatever is
/// not in this small grammar is a `DBError.syntax` with a UTF-16 position.
public enum MongoQueryParser {
    /// Exactly one command.
    public static func parse(_ text: String) throws -> MongoCommand {
        let units = Array(text.utf16)
        let extents = MongoSplitter.extents(in: units)
        guard let first = extents.first else { throw DBError.syntax(message: "There is no command in this text.", position: nil) }
        guard extents.count == 1 else {
            throw DBError.syntax(message: "Write only one command.", position: extents[1].range.lowerBound)
        }
        return try command(in: units, range: first.range)
    }

    /// Every command, in order. Fails if any of them is invalid.
    public static func parseAll(_ text: String) throws -> [MongoCommand] {
        let units = Array(text.utf16)
        return try MongoSplitter.extents(in: units).map { try command(in: units, range: $0.range) }
    }

    private static func command(in units: [UInt16], range: Range<Int>) throws -> MongoCommand {
        var parser = CommandParser(literals: try MongoLiteralParser(units: units, range: range))
        return try parser.command()
    }
}

private struct CommandParser {
    var literals: MongoLiteralParser

    mutating func command() throws -> MongoCommand {
        let start = literals.position
        let command: MongoCommand
        if literals.isSymbol(.openBrace) {
            guard let body = try literals.value().documentValue else { throw failure("Expected a command document.", at: start) }
            command = try raw(body, at: start)
        } else {
            switch literals.name {
            case "db":
                try literals.advance()
                command = try databaseExpression()
            case "show":
                try literals.advance()
                command = try show()
            case "use": throw failure("\"use\" is not supported here. Choose the database in the connection.", at: start)
            default: throw failure("Start with db, show or a command document.", at: start)
            }
        }
        guard literals.token == nil else { throw literals.unexpected() }
        return command
    }

    private func failure(_ message: String, at position: Int) -> DBError { literals.error(message, at: position) }

    private mutating func show() throws -> MongoCommand {
        let position = literals.position
        let name = literals.name
        guard name != nil else { throw failure("Expected collections or dbs.", at: position) }
        try literals.advance()
        switch name {
        case "collections", "tables":
            return MongoCommand(kind: .listCollections, collection: nil,
                                body: ["listCollections": 1, "nameOnly": true, "authorizedCollections": true])
        case "dbs", "databases": return MongoCommand(kind: .listDatabases, collection: nil, body: ["listDatabases": 1])
        default: throw failure("Expected collections or dbs.", at: position)
        }
    }

    private func raw(_ body: MongoDocument, at position: Int) throws -> MongoCommand {
        guard !body.isEmpty else { throw failure("The command is empty.", at: position) }
        // `$db` and similar fields would redirect the command to another database than the approved one.
        guard !body.contains(where: { $0.key.utf8.first == 0x24 }) else {
            throw failure("A command cannot have top level fields that start with \"$\".", at: position)
        }
        return MongoCommand(raw: body)
    }

    /// What follows `db`: a collection and its method, or a method of the database.
    private mutating func databaseExpression() throws -> MongoCommand {
        var path: [String] = []
        while true {
            let position = literals.position
            if try literals.take(.openBracket) {
                path.append(try collectionName(literals.string(), at: position))
                try literals.expect(.closeBracket)
                continue
            }
            guard try literals.take(.dot), let name = literals.name else {
                throw failure("Expected a method such as .find(). For special names, use db.getCollection(\"name\").", at: position)
            }
            let namePosition = literals.position
            try literals.advance()
            guard literals.isSymbol(.openParen) else {
                path.append(name)
                continue
            }
            if !path.isEmpty {
                return try collectionMethod(name, collection: path.joined(separator: "."), at: namePosition)
            }
            var arguments = try arguments(of: name, at: namePosition)
            switch name {
            case "getCollection":
                let argument = try arguments.required("the collection name")
                guard let text = argument.value.stringValue else { throw failure("Expected the collection name in quotes.", at: argument.position) }
                path.append(try collectionName(text, at: argument.position))
                try arguments.finish()
            case "runCommand":
                let body = try arguments.document("the command")
                try arguments.finish()
                return try raw(body, at: namePosition)
            default: throw failure("Unsupported method. Use db.runCommand({…}) for other commands.", at: namePosition)
            }
        }
    }

    private func collectionName(_ name: String, at position: Int) throws -> String {
        guard !name.isEmpty, !name.utf8.contains(0) else { throw failure("Invalid collection name.", at: position) }
        return name
    }

    private mutating func arguments(of method: String, at position: Int) throws -> MongoArguments {
        MongoArguments(try literals.arguments(), method: method, position: position)
    }

    private mutating func collectionMethod(_ name: String, collection: String, at position: Int) throws -> MongoCommand {
        var name = name
        var position = position
        var verbosity: MongoValue?
        if name == "explain" {
            var arguments = try arguments(of: name, at: position)
            verbosity = try arguments.verbosity()
            position = literals.position
            guard try literals.take(.dot), let method = literals.name else { throw failure("Expected a method after explain().", at: position) }
            name = method
            position = literals.position
            try literals.advance()
        }
        var arguments = try arguments(of: name, at: position)
        guard var builder = try MongoCommandBuilder(method: name, collection: collection, arguments: &arguments) else {
            throw failure("Unsupported method. Use db.runCommand({…}) for other commands.", at: position)
        }
        try arguments.finish()

        while literals.isSymbol(.dot) {
            try literals.advance()
            position = literals.position
            guard let method = literals.name else { throw literals.unexpected() }
            try literals.advance()
            var arguments = try self.arguments(of: method, at: position)
            if method == "explain", builder.acceptsExplain, verbosity == nil {
                verbosity = try arguments.verbosity()
                builder.finish()
            } else if try !builder.apply(method, &arguments) {
                throw failure("Unsupported method here.", at: position)
            }
            try arguments.finish()
        }
        guard let verbosity else { return builder.command }
        return MongoCommand(kind: .explain, collection: collection,
                            body: ["explain": .document(builder.command.body), "verbosity": verbosity])
    }
}
