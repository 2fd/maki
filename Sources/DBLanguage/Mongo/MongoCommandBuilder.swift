import DBCore

/// Arguments of a method call, consumed from left to right.
struct MongoArguments {
    private var remaining: ArraySlice<MongoLiteralParser.Argument>
    private let method: String
    private let position: Int

    init(_ arguments: [MongoLiteralParser.Argument], method: String, position: Int) {
        remaining = arguments[...]
        self.method = method
        self.position = position
    }

    var next: MongoLiteralParser.Argument? { remaining.first }

    mutating func optional() -> MongoLiteralParser.Argument? { remaining.popFirst() }

    mutating func required(_ expected: String) throws -> MongoLiteralParser.Argument {
        guard let argument = remaining.popFirst() else { throw failure("\(method)() needs \(expected).", at: position) }
        return argument
    }

    mutating func document(_ expected: String) throws -> MongoDocument {
        let argument = try required(expected)
        guard let document = argument.value.documentValue else { throw failure("Expected \(expected) as a document.", at: argument.position) }
        return document
    }

    /// An absent argument and `null` both mean "not given".
    mutating func optionalDocument(_ expected: String) throws -> MongoDocument? {
        guard let next, next.value != .null else {
            _ = optional()
            return nil
        }
        return try document(expected)
    }

    mutating func verbosity() throws -> MongoValue {
        guard let argument = optional() else { return "queryPlanner" }
        switch argument.value {
        case "queryPlanner", "executionStats", "allPlansExecution": return argument.value
        case true: return "allPlansExecution"
        case false: return "queryPlanner"
        default: throw failure("Expected \"queryPlanner\", \"executionStats\" or \"allPlansExecution\".", at: argument.position)
        }
    }

    func finish() throws {
        if let extra = remaining.first { throw failure("Too many arguments for \(method)().", at: extra.position) }
    }

    func failure(_ message: String, at position: Int) -> DBError { .syntax(message: message, position: position) }
}

/// Builds the command of a collection method and folds the cursor methods that follow into it.
struct MongoCommandBuilder {
    private(set) var command: MongoCommand
    private var chain: Chain

    private enum Chain { case find, aggregate, reads, none }

    /// `nil` when the method is not supported.
    init?(method: String, collection: String, arguments: inout MongoArguments) throws {
        let name = MongoValue.string(collection)
        var body: MongoDocument
        let kind: MongoCommand.Kind
        chain = .none
        switch method {
        case "find", "findOne":
            kind = .find
            chain = method == "find" ? .find : .none
            body = ["find": name, "filter": .document(try arguments.optionalDocument("the filter") ?? [:])]
            if let projection = try arguments.optionalDocument("the projection") { body["projection"] = .document(projection) }
            try Self.merge(&arguments, Self.findOptions, into: &body)
            if method == "findOne" {
                body["limit"] = 1
                body["singleBatch"] = true
            }
        case "aggregate":
            kind = .aggregate
            chain = .aggregate
            body = ["aggregate": name, "pipeline": .array(try Self.pipeline(&arguments)), "cursor": [:]]
            try Self.merge(&arguments, ["allowDiskUse", "collation", "hint", "maxTimeMS", "comment", "let", "bypassDocumentValidation"], into: &body)
        case "countDocuments":
            kind = .countDocuments
            let filter = try arguments.optionalDocument("the filter") ?? [:]
            var options: MongoDocument = [:]
            try Self.merge(&arguments, ["skip", "limit", "hint", "collation", "maxTimeMS", "comment"], into: &options)
            var stages: [MongoValue] = [["$match": .document(filter)]]
            for option in ["skip", "limit"] {
                if let value = options[option] { stages.append(["$\(option)": value]) }
                options[option] = nil
            }
            stages.append(["$group": ["_id": .null, "n": ["$sum": 1]]])
            body = ["aggregate": name, "pipeline": .array(stages), "cursor": [:]]
            for option in options { body.append(option.key, option.value) }
        case "count", "estimatedDocumentCount":
            kind = .count
            body = ["count": name]
            if method == "count" { body["query"] = .document(try arguments.optionalDocument("the filter") ?? [:]) }
            let options: Set<String> = method == "count" ? ["skip", "limit", "hint", "collation", "maxTimeMS", "comment"] : ["maxTimeMS", "comment"]
            try Self.merge(&arguments, options, into: &body)
        case "distinct":
            kind = .distinct
            let field = try arguments.required("the field name")
            guard case .string = field.value else { throw arguments.failure("Expected the field name in quotes.", at: field.position) }
            body = ["distinct": name, "key": field.value, "query": .document(try arguments.optionalDocument("the filter") ?? [:])]
            try Self.merge(&arguments, ["collation", "hint", "maxTimeMS", "comment"], into: &body)
        case "getIndexes":
            kind = .listIndexes
            chain = .reads
            body = ["listIndexes": name]
        case "insertOne", "insertMany":
            kind = .insert
            body = ["insert": name, "documents": .array(try Self.documents(&arguments, isList: method == "insertMany"))]
            try Self.merge(&arguments, Self.writeOptions.union(["ordered", "bypassDocumentValidation"]), into: &body)
        case "updateOne", "updateMany", "replaceOne":
            kind = .update
            var entry: MongoDocument = ["q": .document(try arguments.document("a filter"))]
            entry["u"] = try Self.update(&arguments, isReplacement: method == "replaceOne")
            entry["multi"] = .bool(method == "updateMany")
            body = ["update": name, "updates": []]
            try Self.merge(&arguments, Self.writeOptions.union(["let", "bypassDocumentValidation"]), into: &body,
                           entry: ["upsert", "arrayFilters", "collation", "hint", "sort"], &entry)
            body["updates"] = [.document(entry)]
        case "deleteOne", "deleteMany":
            kind = .delete
            var entry: MongoDocument = ["q": .document(try arguments.document("a filter")), "limit": method == "deleteOne" ? 1 : 0]
            body = ["delete": name, "deletes": []]
            try Self.merge(&arguments, Self.writeOptions.union(["let"]), into: &body, entry: ["collation", "hint"], &entry)
            body["deletes"] = [.document(entry)]
        default: return nil
        }
        command = MongoCommand(kind: kind, collection: collection, body: body)
    }

    // MARK: Cursor methods

    var acceptsExplain: Bool { chain == .find || chain == .aggregate }

    /// Nothing can follow.
    mutating func finish() { chain = .none }

    /// False when the method does not apply to what came before.
    mutating func apply(_ method: String, _ arguments: inout MongoArguments) throws -> Bool {
        if chain == .none { return false }
        if method == "pretty" { return true }
        if method == "toArray" {
            chain = .none
            return true
        }
        let option = method == "project" ? "projection" : method
        switch chain {
        case .find where method == "count":
            command = countOfFind()
            finish()
        case .find where Self.findOptions.contains(option):
            var body = command.body
            // `allowDiskUse()` takes no argument in mongosh.
            let argument = method == "allowDiskUse" && arguments.next == nil
                ? .init(value: true, position: 0) : try arguments.required("a value")
            try Self.set(option, argument, in: &body, arguments)
            command = MongoCommand(kind: .find, collection: command.collection, body: body)
        case .aggregate where ["sort", "limit", "skip", "projection"].contains(option):
            let argument = try arguments.required("a value")
            try Self.check(option, argument, arguments)
            var body = command.body
            let stage: MongoValue = .document([option == "projection" ? "$project" : "$\(option)": argument.value])
            body["pipeline"] = .array((body["pipeline"]?.arrayValue ?? []) + [stage])
            command = MongoCommand(kind: .aggregate, collection: command.collection, body: body)
        default: return false
        }
        return true
    }

    private func countOfFind() -> MongoCommand {
        let find = command.body
        var body: MongoDocument = ["count": find["find"] ?? .null, "query": find["filter"] ?? [:]]
        for option in ["skip", "limit", "hint", "collation", "maxTimeMS", "comment"] { body[option] = find[option] }
        return MongoCommand(kind: .count, collection: command.collection, body: body)
    }

    // MARK: Options

    private static let findOptions: Set<String> = [
        "sort", "limit", "skip", "projection", "hint", "collation", "maxTimeMS", "allowDiskUse", "comment", "let", "min", "max", "batchSize",
    ]
    private static let writeOptions: Set<String> = ["writeConcern", "comment"]

    /// Copies the options document into the command. Unknown options are errors: ignoring one could change what runs.
    private static func merge(_ arguments: inout MongoArguments, _ allowed: Set<String>, into body: inout MongoDocument) throws {
        var entry: MongoDocument = [:]
        try merge(&arguments, allowed, into: &body, entry: [], &entry)
    }

    /// Update and delete options split between the command and its only entry.
    private static func merge(_ arguments: inout MongoArguments, _ allowed: Set<String>, into body: inout MongoDocument,
                              entry allowedInEntry: Set<String>, _ entry: inout MongoDocument) throws {
        guard let position = arguments.next?.position, let options = try arguments.optionalDocument("the options") else { return }
        for option in options {
            let argument = MongoLiteralParser.Argument(value: option.value, position: position)
            if allowed.contains(option.key) {
                try set(option.key, argument, in: &body, arguments)
            } else if allowedInEntry.contains(option.key) {
                entry[option.key] = option.value
            } else {
                // The message reaches the user and the agent as it is, so it only quotes what looks like an option.
                let isPlain = option.key.utf8.count <= 40 && option.key.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
                throw arguments.failure(isPlain ? "Unsupported option \"\(option.key)\"." : "Unsupported option.", at: position)
            }
        }
    }

    private static func set(_ option: String, _ argument: MongoLiteralParser.Argument, in body: inout MongoDocument,
                            _ arguments: MongoArguments) throws {
        try check(option, argument, arguments)
        guard option == "limit", let limit = argument.value.integerValue else {
            body[option] = argument.value
            return
        }
        let isFind = body.first?.key == "find"
        guard limit >= 0 || isFind else { throw arguments.failure("Invalid value for limit.", at: argument.position) }
        // As in mongosh: zero means no limit, and a negative limit asks for a single batch.
        body["limit"] = limit == 0 ? nil : limit > 0 ? argument.value : .int64(Int64(clamping: limit.magnitude))
        if isFind { body["singleBatch"] = limit < 0 ? true : nil }
    }

    private static func check(_ option: String, _ argument: MongoLiteralParser.Argument, _ arguments: MongoArguments) throws {
        let isValid = switch option {
        case "sort", "projection", "collation", "min", "max", "let": argument.value.documentValue != nil
        case "limit": argument.value.integerValue != nil
        case "skip", "maxTimeMS", "batchSize": argument.value.integerValue.map { $0 >= 0 } ?? false
        case "hint": argument.value.documentValue != nil || argument.value.stringValue != nil
        default: true
        }
        guard isValid else { throw arguments.failure("Invalid value for \(option).", at: argument.position) }
    }

    // MARK: Method arguments

    /// An array of stages, or the stages one by one.
    private static func pipeline(_ arguments: inout MongoArguments) throws -> [MongoValue] {
        guard let first = arguments.optional() else { return [] }
        var stages = first.value.arrayValue ?? [first.value]
        if first.value.arrayValue == nil {
            while let stage = arguments.optional() { stages.append(stage.value) }
        }
        guard stages.allSatisfy({ $0.documentValue != nil }) else {
            throw arguments.failure("Every stage of a pipeline is a document.", at: first.position)
        }
        return stages
    }

    private static func documents(_ arguments: inout MongoArguments, isList: Bool) throws -> [MongoValue] {
        if !isList { return [.document(try arguments.document("a document"))] }
        let argument = try arguments.required("an array of documents")
        guard let documents = argument.value.arrayValue, !documents.isEmpty, documents.allSatisfy({ $0.documentValue != nil }) else {
            throw arguments.failure("Expected an array of documents.", at: argument.position)
        }
        return documents
    }

    /// The server replaces the whole document when an update has no operators, so each method checks its own form.
    private static func update(_ arguments: inout MongoArguments, isReplacement: Bool) throws -> MongoValue {
        let argument = try arguments.required(isReplacement ? "a replacement" : "an update")
        let startsWithOperator = { (field: MongoDocument.Field) in field.key.utf8.first == 0x24 }
        switch argument.value {
        case .document(let document) where isReplacement:
            guard !document.contains(where: startsWithOperator) else {
                throw arguments.failure("A replacement cannot have update operators.", at: argument.position)
            }
        case .document(let document):
            guard !document.isEmpty, document.allSatisfy(startsWithOperator) else {
                throw arguments.failure("An update needs operators such as $set. To replace a document, use replaceOne().", at: argument.position)
            }
        case .array(let stages) where !isReplacement && stages.allSatisfy { $0.documentValue != nil } && !stages.isEmpty: break
        default: throw arguments.failure("Expected a document.", at: argument.position)
        }
        return argument.value
    }
}
