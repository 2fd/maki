import DBCore
import DBLanguage
import Foundation
import Testing

@Suite struct MongoQueryParserTests {
    /// Relaxed Extended JSON of the command body.
    private func body(_ text: String) throws -> String { try MongoQueryParser.parse(text).body.extendedJSON() }

    @Test(arguments: [
        ("db.users.find()", #"{"find":"users","filter":{}}"#),
        ("db.users.find({age: {$gt: 21}}).sort({_id: -1}).limit(10);",
         #"{"find":"users","filter":{"age":{"$gt":21}},"sort":{"_id":-1},"limit":10}"#),
        ("db.users.find({}, {name: 1}).skip(5).hint('a_1').pretty().toArray()",
         #"{"find":"users","filter":{},"projection":{"name":1},"skip":5,"hint":"a_1"}"#),
        ("db.users.find().projection({a: 0}).limit(-3)", #"{"find":"users","filter":{},"projection":{"a":0},"limit":3,"singleBatch":true}"#),
        ("db.users.find().project({a: 0}).limit(0)", #"{"find":"users","filter":{},"projection":{"a":0}}"#),
        ("db.users.findOne({a: 1})", #"{"find":"users","filter":{"a":1},"limit":1,"singleBatch":true}"#),
        ("db.users.find({a: 1}).limit(5).count()", #"{"count":"users","query":{"a":1},"limit":5}"#),
        ("db.users.count({a: 1})", #"{"count":"users","query":{"a":1}}"#),
        ("db.users.estimatedDocumentCount()", #"{"count":"users"}"#),
        ("db.users.countDocuments({a: 1}, {limit: 9})",
         #"{"aggregate":"users","pipeline":[{"$match":{"a":1}},{"$limit":9},{"$group":{"_id":null,"n":{"$sum":1}}}],"cursor":{}}"#),
        ("db.users.distinct('city', {a: 1})", #"{"distinct":"users","key":"city","query":{"a":1}}"#),
        ("db.users.aggregate([{$match: {a: 1}}], {allowDiskUse: true})",
         #"{"aggregate":"users","pipeline":[{"$match":{"a":1}}],"cursor":{},"allowDiskUse":true}"#),
        ("db.users.aggregate({$match: {}}, {$out: 'x'})", #"{"aggregate":"users","pipeline":[{"$match":{}},{"$out":"x"}],"cursor":{}}"#),
        ("db.users.aggregate().sort({a: 1}).project({b: 1}).limit(2)",
         #"{"aggregate":"users","pipeline":[{"$sort":{"a":1}},{"$project":{"b":1}},{"$limit":2}],"cursor":{}}"#),
        ("db.users.insertOne({a: 1})", #"{"insert":"users","documents":[{"a":1}]}"#),
        ("db.users.insertMany([{a: 1}, {a: 2},], {ordered: false})", #"{"insert":"users","documents":[{"a":1},{"a":2}],"ordered":false}"#),
        ("db.users.updateOne({a: 1}, {$set: {b: 2}}, {upsert: true})",
         #"{"update":"users","updates":[{"q":{"a":1},"u":{"$set":{"b":2}},"multi":false,"upsert":true}]}"#),
        ("db.users.updateMany({}, [{$set: {b: 2}}])", #"{"update":"users","updates":[{"q":{},"u":[{"$set":{"b":2}}],"multi":true}]}"#),
        ("db.users.replaceOne({a: 1}, {b: 2})", #"{"update":"users","updates":[{"q":{"a":1},"u":{"b":2},"multi":false}]}"#),
        ("db.users.deleteOne({a: 1})", #"{"delete":"users","deletes":[{"q":{"a":1},"limit":1}]}"#),
        ("db.users.deleteMany({}, {writeConcern: {w: 1}})", #"{"delete":"users","deletes":[{"q":{},"limit":0}],"writeConcern":{"w":1}}"#),
        ("db.users.getIndexes()", #"{"listIndexes":"users"}"#),
        ("db.users.find({a: 1}).explain('executionStats')",
         #"{"explain":{"find":"users","filter":{"a":1}},"verbosity":"executionStats"}"#),
        ("db.users.explain().aggregate([])", #"{"explain":{"aggregate":"users","pipeline":[],"cursor":{}},"verbosity":"queryPlanner"}"#),
        ("show collections", #"{"listCollections":1,"nameOnly":true,"authorizedCollections":true}"#),
        ("show dbs", #"{"listDatabases":1}"#),
        ("db.runCommand({ping: 1})", #"{"ping":1}"#),
        (#"{ "find": "users", "limit": 5 }"#, #"{"find":"users","limit":5}"#),
    ]) func buildsTheCommand(text: String, expected: String) throws {
        #expect(try body(text) == expected)
    }

    @Test(arguments: [
        (#"db.getCollection("my-users").find()"#, "my-users"), (#"db["a b"].find()"#, "a b"), ("db.fs.files.find()", "fs.files"),
        (#"db.getCollection('fs').files.find()"#, "fs.files"), ("db /* x */ . users // y\n .find()", "users"),
        ("{explain: {count: 'c'}}", "c"), ("db.runCommand({aggregate: 1, pipeline: [], cursor: {}})", nil), ("show dbs", nil),
    ] as [(String, String?)]) func findsTheCollection(text: String, collection: String?) throws {
        #expect(try MongoQueryParser.parse(text).collection == collection)
    }

    @Test func reportsTheKind() throws {
        #expect(try MongoQueryParser.parse("db.a.countDocuments()").kind == .countDocuments)
        #expect(try MongoQueryParser.parse("db.a.find().count()").kind == .count)
        #expect(try MongoQueryParser.parse("{find: 'a'}").kind == .find)
        #expect(try MongoQueryParser.parse("{dropDatabase: 1}").kind == .other)
        #expect(try MongoQueryParser.parse("db.a.find().explain()").kind == .explain)
        let databases = try MongoQueryParser.parse("{listDatabases: 1}")
        #expect(databases.kind == .listDatabases && databases.requiresAdminDatabase && databases.name == "listDatabases")
    }

    @Test func readsRelaxedLiterals() throws {
        let filter = try MongoQueryParser.parse("""
            db.a.find({ // comment
              'single': 'it\\'s', "double": "\\u00e9\\x41\\u{1F600}\\ud83d\\ude00", /* block */
              re: /a\\/[/]b/mi, n: [1, -2, +3, 1.5, .5, 5., 1e3, 0xff, 1_000, 10n, 3000000000, -2147483648, Infinity, -Infinity],
              $or: [], 1: true, id: ObjectId('0123456789abcdef01234567'), long: NumberLong('9007199254740993'), int: NumberInt(3),
              dec: NumberDecimal("1.10"), date: ISODate("2024-05-01T10:20:30.5Z"), day: new Date("2024-05-01"), ms: new Date(5),
              uuid: UUID("00112233-4455-6677-8899-AABBCCDDEEFF"), bin: BinData(0, "AQI="), ts: Timestamp(1, 2), ts2: Timestamp({t: 1, i: 2}),
              min: MinKey, max: MaxKey(), dbl: Double(3), nothing: null,
            })
            """).body["filter"]?.documentValue
        let expected: MongoDocument = [
            "single": "it's", "double": "éA😀😀", "re": .regex(pattern: "a\\/[/]b", options: "im"),
            "n": [1, -2, 3, .double(1.5), .double(0.5), .double(5), .double(1000), 255, 1000, .int64(10), .int64(3_000_000_000), .int32(.min),
                  .double(.infinity), .double(-.infinity)],
            "$or": [], "1": true, "id": .objectID(MongoObjectID(hex: "0123456789abcdef01234567")!), "long": .int64(9_007_199_254_740_993), "int": 3,
            "dec": .decimal128(MongoDecimal128("1.10")!), "date": .date(milliseconds: 1_714_558_830_500), "day": .date(milliseconds: 1_714_521_600_000),
            "ms": .date(milliseconds: 5),
            "uuid": .binary(Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]), subtype: 4),
            "bin": .binary(Data([1, 2]), subtype: 0), "ts": .timestamp(seconds: 1, increment: 2), "ts2": .timestamp(seconds: 1, increment: 2),
            "min": .minKey, "max": .maxKey, "dbl": .double(3), "nothing": .null,
        ]
        #expect(filter?.map(\.key) == expected.map(\.key))
        for field in expected { #expect(filter?[field.key] == field.value, "\(field.key)") }
    }

    @Test func currentTimeAndNewIdentifiers() throws {
        let before = Int64(Date().timeIntervalSince1970 * 1000)
        let document = try MongoDocument(extendedJSON: "{a: new Date(), b: ISODate(), c: ObjectId(), d: UUID()}")
        guard case .date(let first) = document["a"], case .date(let second) = document["b"] else { return #expect(Bool(false)) }
        #expect(first >= before && second >= first && second - before < 60_000)
        #expect(document["c"]?.typeName == "objectId" && document["d"]?.typeName == "binData")
    }

    @Test(arguments: [
        ("db.a.find({x: y})", 14), ("db.a.find({x: 1 + 1})", 16), ("db.a.find(function() {})", 10), ("db.a.find({x: () => 1})", 14),
        ("db.a.find({[x]: 1})", 11), ("db.a.find({x: `a`})", 14), ("db.a.find({x: 'a)", 14), ("db.a.find({x: 1}", 16), ("db.a.find({x: /a})", 14),
        ("db.a.find({x: /a/g})", 17), ("db.a.find({x: ObjectId('12')})", 23), ("db.a.find({x: eval('1')})", 14), ("db.a.find({x: Date('2020')})", 14),
        ("db.a.find({x: undefined})", 14), ("db.a.find({x: 1, x: 2})", 17), ("db.a.find({x: new Date('2020-01-01T00:00:00')})", 23),
        ("db.a.find({}, {}, {foo: 1})", 18), ("db.a.find({}, {}, {}, 1)", 22), ("db.a.find(1)", 10), ("db.a.find().sort(1)", 17),
        ("db.a.find().limit('x')", 18), ("db.a.find().skip(-1)", 17), ("db.a.find().map({})", 12), ("db.a.find().explain().limit(1)", 22),
        ("db.a.find().toArray().length", 28), ("db.a.find()[0]", 11), ("db.a.find", 9), ("db.a", 4), ("db", 2), ("db.my-coll.find()", 5),
        ("db.a.drop()", 5), ("db.dropDatabase()", 3), ("db.getCollection('')", 17), ("db.getCollection(\"a\\0b\").find()", 17),
        ("db.a.updateOne({a: 1}, {b: 2})", 23), ("db.a.updateOne({a: 1})", 5), ("db.a.updateMany({}, {})", 20), ("db.a.replaceOne({}, {$set: {a: 1}})", 20),
        ("db.a.deleteMany()", 5), ("db.a.insertMany({a: 1})", 16), ("db.a.insertOne([{a: 1}])", 15), ("db.a.aggregate([1])", 15),
        ("db.a.count({}, {limit: -1})", 15), ("db.a.countDocuments({}, {limit: -1})", 24),
        ("{}", 0), ("{find: 'a', $db: 'other'}", 0), ("db.runCommand({ping: 1, $readPreference: {}})", 3), ("db.runCommand('ping')", 14),
        ("show users", 5), ("use other", 0), ("SELECT 1", 0), ("db.a.find() db.b.find()", 12), ("db.a.find(); db.b.find()", 13), ("/* open", 0),
        ("db.a.find({x: 1}) /* open", 18), ("x", 0),
    ]) func rejectsWithAPosition(text: String, position: Int) {
        #expect(syntaxErrorPosition { _ = try MongoQueryParser.parse(text) } == position, "\(text)")
    }

    @Test func parsesSeveralCommands() throws {
        let commands = try MongoQueryParser.parseAll("db.a.find()\ndb.b.insertOne({x: 1});\n\nshow dbs")
        #expect(commands.map(\.name) == ["find", "insert", "listDatabases"])
        #expect(try MongoQueryParser.parseAll(" // nothing\n").isEmpty)
        #expect(syntaxErrorPosition { _ = try MongoQueryParser.parseAll("show dbs\ndb.a.find({x: })") } == 23)
        #expect(throws: DBError.self) { try MongoQueryParser.parse("") }
    }

    /// Everything that shows an error trusts these messages.
    @Test func messagesOnlyQuotePlainNames() {
        func message(_ option: String) -> String? {
            do { _ = try MongoQueryParser.parse("db.a.find({}, {}, {'\(option)': 1})") } catch DBError.syntax(let message, _) { return message } catch {}
            return nil
        }
        #expect(message("foo") == "Unsupported option \"foo\".")
        for option in ["a\u{202E}b", "a\\nb", "a b", "ñ", String(repeating: "x", count: 5_000)] { #expect(message(option) == "Unsupported option.") }
    }

    @Test func rejectsTextOverTheSizeLimit() {
        let text = "db.a.find({x: '" + String(repeating: "a", count: 16 * 1024 * 1024) + "'})"
        #expect(syntaxErrorPosition { _ = try MongoQueryParser.parse(text) } == 0)
    }
}
