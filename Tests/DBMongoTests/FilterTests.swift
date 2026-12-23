import DBCore
import DBLanguage
import Foundation
import Testing
@testable import DBMongo

struct FilterTests {
    private static let oid = MongoObjectID(hex: "65f1a0b2c3d4e5f601234567").map(MongoValue.objectID) ?? .null

    static let cases: [(FilterOperator, String, MongoDocument)] = [
        // A field may hold the number or its text.
        (.equals, "42", ["f": ["$in": [42, "42"]]]),
        (.equals, "1.10", ["f": ["$in": [.double(1.1), .decimal128(MongoDecimal128("1.10")!), "1.10"]]]),
        (.greaterOrEqual, "1.5", ["$or": [["f": ["$gte": .double(1.5)]], ["f": ["$gte": .decimal128(MongoDecimal128("1.5")!)]], ["f": ["$gte": "1.5"]]]]),
        (.greaterThan, "NumberDecimal(\"1.5\")", ["f": ["$gt": .decimal128(MongoDecimal128("1.5")!)]]),
        (.equals, "hello", ["f": ["$eq": "hello"]]),
        (.equals, "\"42\"", ["f": ["$eq": "42"]]),
        (.equals, "", ["f": ["$eq": ""]]),
        (.equals, "true", ["f": ["$in": [true, "true"]]]),
        (.equals, "65f1a0b2c3d4e5f601234567", ["f": ["$in": [oid, "65f1a0b2c3d4e5f601234567"]]]),
        (.equals, "ObjectId(\"65f1a0b2c3d4e5f601234567\")", ["f": ["$eq": oid]]),
        (.equals, "NumberLong(5)", ["f": ["$eq": .int64(5)]]),
        (.equals, "{a: 1}", ["f": ["$eq": ["a": 1]]]),
        (.notEquals, "x", ["f": ["$nin": ["x"]]]),
        (.greaterThan, "2024-05-01", ["$or": [["f": ["$gt": .date(milliseconds: 1_714_521_600_000)]], ["f": ["$gt": "2024-05-01"]]]]),
        (.lessThan, "-1.5", ["$or": [["f": ["$lt": .double(-1.5)]], ["f": ["$lt": "-1.5"]]]]),
        // The double nearest to 1.10 is another number, so each type has its own test.
        (.lessThan, "1.10", ["$or": [
            ["f": ["$lt": .double(1.1), "$type": "double"]], ["f": ["$lt": .decimal128(MongoDecimal128("1.10")!), "$type": ["decimal", "int", "long"]]], ["f": ["$lt": "1.10"]],
        ]]),
        (.greaterThan, "2.50", ["$or": [["f": ["$gt": .double(2.5)]], ["f": ["$gt": "2.50"]]]]), (.lessThan, "0.0", ["$or": [["f": ["$lt": .double(0)]], ["f": ["$lt": "0.0"]]]]),
        (.lessOrEqual, "m", ["f": ["$lte": "m"]]), (.greaterOrEqual, "null", ["f": ["$gte": "null"]]),
        (.contains, "a.b*", ["f": .regex(pattern: #"a\.b\*"#, options: "i")]),
        (.notContains, "x", ["f": ["$not": .regex(pattern: "x", options: "i")]]),
        (.startsWith, "(é", ["f": .regex(pattern: #"^\(é"#, options: "i")]), (.endsWith, "z$", ["f": .regex(pattern: #"z\$\z"#, options: "i")]),
        (.inList, "1, 'a, b', x", ["f": ["$in": [1, "1", "a, b", "x"]]]), (.inList, "x", ["f": ["$eq": "x"]]),
        (.isNull, "", ["f": .null]), (.isNotNull, "", ["f": ["$ne": .null]]),
    ]

    @Test(arguments: cases.indices) func conditions(_ index: Int) throws {
        let (op, value, expected) = Self.cases[index]
        #expect(try BrowseQuery.filter(.conditions([FilterCondition(column: "f", op: op, value: value)], matchAll: true)) == expected)
    }

    // MARK: Numbers

    /// What a number field has to be to pass the filter, as the server compares: by value and exactly, whatever the types.
    private func passes(_ value: MongoValue, _ filter: MongoDocument) throws -> Bool {
        if let parts = filter["$or"]?.arrayValue { return try parts.compactMap(\.documentValue).contains { try passes(value, $0) } }
        let tests = try #require(filter["f"]?.documentValue)
        return tests.allSatisfy { test in
            if test.key == "$type" { return (test.value.arrayValue ?? [test.value]).contains(.string(value.typeName)) }
            guard let field = exact(value), let limit = exact(test.value) else { return false }
            return switch test.key {
            case "$lt": field < limit
            case "$lte": field <= limit
            case "$gt": field > limit
            case "$gte": field >= limit
            default: false
            }
        }
    }

    private func exact(_ value: MongoValue) -> Decimal? {
        switch value {
        case .double(let number): Decimal(string: String(format: "%.36e", number))
        case .decimal128(let number): Decimal(string: number.description)
        default: value.integerValue.map { Decimal($0) }
        }
    }

    /// The doubles of some are a bit more than the number and the ones of others a bit less.
    @Test(arguments: ["1.10", "0.1", "0.7", "4.35", "19.99", "2.50", "-0.3", "1e23", "9007199254740993.0"]) func comparisonsKnowTheLimit(_ text: String) throws {
        let limit = try #require(Decimal(string: text)), step = Decimal(string: "0.01")!
        for (op, isRight) in [(.lessThan, { $0 < limit }), (.lessOrEqual, { $0 <= limit }), (.greaterThan, { $0 > limit }), (.greaterOrEqual, { $0 >= limit })]
            as [(FilterOperator, (Decimal) -> Bool)] {
            let filter = try BrowseQuery.filter(.conditions([FilterCondition(column: "f", op: op, value: text)], matchAll: true))
            for number in [limit - step, limit, limit + step] {
                let decimal = try #require(MongoDecimal128("\(number)"))
                #expect(try passes(.decimal128(decimal), filter) == isRight(number), "\(op) \(text), decimal \(number)")
            }
            // As the grid shows it, a double is the shortest number that reads back as itself.
            let double = try #require(Double(text))
            #expect(try passes(.double(double), filter) == isRight(limit), "\(op) \(text), double")
            for number: Int64 in [0, 5, 9_007_199_254_740_992, 9_007_199_254_740_993] {
                #expect(try passes(.int64(number), filter) == isRight(Decimal(number)), "\(op) \(text), int64 \(number)")
            }
        }
    }

    // MARK: Binary data

    /// The grid shows bytes as hexadecimal digits, without the subtype.
    @Test(arguments: [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 128] as [UInt8]) func bytesAsTheGridShowsThem(_ subtype: UInt8) throws {
        for data in [Data([0x00, 0xFF, 0x10, 0x01]), Data((0..<18).map { $0 * 7 }), Data()] {
            let value = MongoValue.binary(data, subtype: subtype), text = try #require(DBValue(value).displayText)
            for (op, name) in [(FilterOperator.equals, "$in"), (.notEquals, "$nin"), (.inList, "$in")] {
                let filter = try BrowseQuery.filter(.conditions([FilterCondition(column: "f", op: op, value: text)], matchAll: true))
                #expect(filter["f"]?.documentValue?[name]?.arrayValue?.contains(value) == true)
            }
        }
    }

    @Test func otherHexadecimalTexts() throws {
        func values(_ op: FilterOperator, _ text: String) throws -> [MongoValue] {
            let test = try BrowseQuery.filter(.conditions([FilterCondition(column: "f", op: op, value: text)], matchAll: true))["f"]?.documentValue?.first?.value
            return test?.arrayValue ?? [test].compactMap(\.self)
        }
        // It can still be a number or a text.
        #expect(try Array(values(.equals, "0x10").prefix(3)) == [16, "0x10", .binary(Data([16]), subtype: 0)])
        for text in ["0x1", "0xzz", "1x10", "0x1é", "00ff"] { #expect(try !values(.equals, text).contains { if case .binary = $0 { true } else { false } }) }
        // With its literal, exactly one.
        #expect(try values(.equals, #"BinData(3, "AP8QAQ==")"#) == [.binary(Data([0x00, 0xFF, 0x10, 0x01]), subtype: 3)])
        // Binary data has no order that makes sense here.
        #expect(try BrowseQuery.filter(.conditions([FilterCondition(column: "f", op: .lessThan, value: "0x10")], matchAll: true)) == ["$or": [["f": ["$lt": 16]], ["f": ["$lt": "0x10"]]]])
    }

    // MARK: Whole filters

    @Test func combinations() throws {
        let a = FilterCondition(column: "a", value: "x"), b = FilterCondition(column: "b.c", value: "y")
        let off = FilterCondition(column: "z", value: "z", isEnabled: false)
        #expect(try BrowseQuery.filter(.conditions([a, off, b], matchAll: true)) == ["$and": [["a": ["$eq": "x"]], ["b.c": ["$eq": "y"]]]])
        #expect(try BrowseQuery.filter(.conditions([a, b], matchAll: false)) == ["$or": [["a": ["$eq": "x"]], ["b.c": ["$eq": "y"]]]])
        #expect(try BrowseQuery.filter(.conditions([off], matchAll: true)).isEmpty)
        #expect(try BrowseQuery.filter(.raw(" \n")).isEmpty && BrowseQuery.filter(.none).isEmpty)
        #expect(try BrowseQuery.filter(.raw("{age: {$gt: 21}}")) == ["age": ["$gt": 21]])
    }

    @Test func refusals() {
        for (column, op, value) in [("$where", FilterOperator.equals, "1"), ("", .equals, "1"), ("a\0", .equals, "1"), ("a", .contains, ""), ("a", .inList, " , ")] {
            #expect(throws: DBError.self) { try BrowseQuery.filter(.conditions([FilterCondition(column: column, op: op, value: value)], matchAll: true)) }
        }
        for raw in ["{", "[1]", "name = 1", "{a: 1} {b: 2}"] { #expect(throws: DBError.self) { try BrowseQuery.filter(.raw(raw)) } }
        #expect(throws: DBError.self) { try BrowseQuery.find(BrowseRequest(object: ObjectRef(name: "a"), sort: [SortOrder(column: "$x")])) }
    }
}
