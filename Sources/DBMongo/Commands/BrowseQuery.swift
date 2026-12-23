import DBCore
import DBLanguage

/// Commands to browse a collection (DAT-2, DAT-3).
enum BrowseQuery {
    static func find(_ request: BrowseRequest) throws(DBError) -> MongoDocument {
        let limit = max(1, request.limit)
        var command: MongoDocument = ["find": .string(request.object.name), "filter": .document(try filter(request.filter))]
        if !request.sort.isEmpty {
            var sort = MongoDocument()
            for order in request.sort where sort[order.column] == nil {
                sort.append(try fieldName(order.column), .int32(order.ascending ? 1 : -1))
            }
            command["sort"] = .document(sort)
        }
        if request.offset > 0 { command["skip"] = .int64(Int64(request.offset)) }
        command["limit"] = .int64(Int64(limit))
        // Above the limit, the server closes the cursor by itself when the documents fit in one batch.
        command["batchSize"] = .int32(Int32(clamping: min(limit, Int(Int32.max) - 1) + 1))
        return command
    }

    /// Without a filter, the number that the server keeps. With one, documents are counted.
    static func count(_ object: ObjectRef, filter: MongoDocument) -> MongoDocument {
        guard !filter.isEmpty else { return ["count": .string(object.name)] }
        return [
            "aggregate": .string(object.name), "cursor": [:],
            "pipeline": [["$match": .document(filter)], ["$group": ["_id": .null, "n": ["$sum": 1]]]],
        ]
    }

    static func filter(_ filter: RowFilter) throws(DBError) -> MongoDocument {
        switch filter {
        case .none: return [:]
        case .raw(let text):
            guard text.contains(where: { !$0.isWhitespace }) else { return [:] }
            do {
                return try MongoDocument(extendedJSON: text)
            } catch let error as DBError {
                throw error
            } catch {
                throw .syntax(message: "The filter is not a valid document.", position: nil)
            }
        case .conditions(let conditions, let matchAll):
            var parts: [MongoValue] = []
            for condition in conditions where condition.isEnabled { parts.append(.document(try self.condition(condition))) }
            if parts.count == 1, let only = parts[0].documentValue { return only }
            return parts.isEmpty ? [:] : [matchAll ? "$and" : "$or": .array(parts)]
        }
    }

    private static func condition(_ condition: FilterCondition) throws(DBError) -> MongoDocument {
        let field = try fieldName(condition.column)
        let text = condition.value
        func test(_ test: MongoValue) -> MongoDocument { [field: test] }

        switch condition.op {
        case .equals: return test(isAny(of: LiteralText.values(shownAs: text)))
        case .notEquals: return test(["$nin": .array(LiteralText.values(shownAs: text))])
        case .lessThan: return try comparison("$lt", text, field)
        case .lessOrEqual: return try comparison("$lte", text, field)
        case .greaterThan: return try comparison("$gt", text, field)
        case .greaterOrEqual: return try comparison("$gte", text, field)
        case .contains: return test(try pattern(text, field))
        case .notContains: return test(["$not": try pattern(text, field)])
        case .startsWith: return test(try pattern(text, field, prefix: "^"))
        // `$` would also match before a final line break.
        case .endsWith: return test(try pattern(text, field, suffix: "\\z"))
        case .inList:
            let values = ListText.items(text).flatMap { $0.isQuoted ? [.string($0.text)] : LiteralText.values(shownAs: $0.text) }
            guard !values.isEmpty else { throw .syntax(message: "Type the values for “\(field)” separated by commas.", position: nil) }
            return test(isAny(of: values))
        // As in find: a missing field counts as null.
        case .isNull: return test(.null)
        case .isNotNull: return test(["$ne": .null])
        }
    }

    private static func isAny(of values: [MongoValue]) -> MongoValue {
        values.count == 1 ? ["$eq": values[0]] : ["$in": .array(values)]
    }

    /// The server only compares values of the same kind, so each meaning is a separate test.
    private static func comparison(_ comparator: String, _ text: String, _ field: String) throws(DBError) -> MongoDocument {
        let meanings = LiteralText.meanings(of: text)
        let isStrict = comparator == "$lt" || comparator == "$gt"
        // A field with the decimal 1.10 is less than the double 1.1, which is a bit more than that. So when the double is not
        // exactly the number, each one is only for the fields of its type.
        let needsTypes = LiteralText.isRounded(meanings)
        let tests: [MongoDocument] = meanings.compactMap { value in
            switch value {
            case .null, .regex: nil
            case .double where needsTypes: [field: [comparator: value, "$type": "double"]]
            case .decimal128 where needsTypes: [field: [comparator: value, "$type": ["decimal", "int", "long"]]]
            // It would say the same as its double.
            case .decimal128 where isStrict && meanings.count > 1: nil
            default: [field: .document([comparator: value])]
            }
        }
        guard let first = tests.first else { throw .syntax(message: "Type a value to compare “\(field)” with.", position: nil) }
        return tests.count == 1 ? first : ["$or": .array(tests.map(MongoValue.document))]
    }

    private static func pattern(_ text: String, _ field: String, prefix: String = "", suffix: String = "") throws(DBError) -> MongoValue {
        guard !text.isEmpty else { throw .syntax(message: "Type a text to search in “\(field)”.", position: nil) }
        var escaped = ""
        for scalar in text.unicodeScalars {
            if scalar.isASCII, !scalar.properties.isAlphabetic, scalar.properties.numericType == nil, scalar.value > 0x20 { escaped += "\\" }
            escaped.unicodeScalars.append(scalar)
        }
        return .regex(pattern: prefix + escaped + suffix, options: "i")
    }

    /// Names that start with `$` are operators: `$where` would run code.
    private static func fieldName(_ name: String) throws(DBError) -> String {
        guard !name.isEmpty, name.utf8.first != 0x24, !name.utf8.contains(0) else {
            throw .syntax(message: "“\(name)” is not a valid field name.", position: nil)
        }
        return name
    }
}

/// `a, "b, c", 3`: values separated by commas. Quoted ones may contain commas, and doubled quotes.
enum ListText {
    struct Item: Hashable {
        var text: String
        var isQuoted: Bool
    }

    static func items(_ text: String) -> [Item] {
        var items: [Item] = []
        var rest = Substring(text)
        while let start = rest.firstIndex(where: { !$0.isWhitespace }) {
            rest = rest[start...]
            if let quote = rest.first, quote == "\"" || quote == "'", let (item, end) = quotedItem(rest, quote) {
                items.append(Item(text: item, isQuoted: true))
                rest = rest[end...].dropFirst()
            } else {
                let comma = rest.firstIndex(of: ",") ?? rest.endIndex
                let item = rest[..<comma].trimmingCharacters(in: .whitespacesAndNewlines)
                if !item.isEmpty { items.append(Item(text: item, isQuoted: false)) }
                rest = rest[comma...].dropFirst()
            }
        }
        return items
    }

    /// `end` is the comma after the item, or the end. `nil` when the quotes do not wrap a whole item, as in `'70s`.
    private static func quotedItem(_ text: Substring, _ quote: Character) -> (item: String, end: Substring.Index)? {
        var item = ""
        var index = text.index(after: text.startIndex)
        while index < text.endIndex {
            let next = text.index(after: index)
            if text[index] == quote {
                guard next < text.endIndex, text[next] == quote else {
                    let end = text[next...].firstIndex { !$0.isWhitespace } ?? text.endIndex
                    return end == text.endIndex || text[end] == "," ? (item, end) : nil
                }
                index = next
            }
            item.append(text[index])
            index = text.index(after: index)
        }
        return nil
    }
}
