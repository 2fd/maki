import DBCore
import Foundation

/// Documents of the demo shop for MongoDB: customers and product reviews.
struct DemoCollections {
    private var random = SeededGenerator(seed: 27_017)

    static func store() -> DemoDocumentStore {
        var data = DemoCollections()
        return DemoDocumentStore(collections: [data.customers(), data.reviews()])
    }

    private mutating func customers() -> DemoCollection {
        let documents = (0..<120).map { number in
            let first = ShopVocabulary.firstNames[number % ShopVocabulary.firstNames.count]
            let last = ShopVocabulary.lastNames[(number * 3) % ShopVocabulary.lastNames.count]
            let created = DemoClock.ago(days: 400 - number * 3, seconds: random.int(0...80_000))
            let place = random.pick(ShopVocabulary.places)
            var fields = [
                "\"_id\": \(objectID(created))", "\"name\": \"\(first) \(last)\"", "\"email\": \"\(ConnectionAlias.slugify(first))\(number)@example.com\"",
                "\"status\": \"\(random.pick(["active", "active", "active", "paused", "closed"]))\"", "\"age\": \(random.int(19...78))",
                #""address": {"city": "\#(place.city)", "country": "\#(place.country)", "street": "\#(random.int(1...240)) \#(place.street)"}"#,
                "\"tags\": [\(["vip", "newsletter", "wholesale", "beta"].filter { _ in random.chance(35) }.map { "\"\($0)\"" }.joined(separator: ", "))]",
                #""balance": {"$numberDecimal": "\#(random.int(0...900)).\#(random.int(10...99))"}"#,
            ]
            // Documents of one collection do not all have the same fields.
            if random.chance(30) { fields.append("\"referredBy\": \(random.chance(50) ? "null" : "\"\(random.pick(ShopVocabulary.firstNames))\"")") }
            fields.append("\"createdAt\": \(date(created))")
            return fields
        }
        return collection("customers", documents, comment: nil,
                          fieldOrder: ["_id", "name", "email", "status", "age", "address", "tags", "balance", "referredBy", "createdAt"],
                          indexes: [IndexInfo(name: "email_1", columns: ["email"], isUnique: true), IndexInfo(name: "status_1_createdAt_-1", columns: ["status", "createdAt"])])
    }

    private mutating func reviews() -> DemoCollection {
        let comments = ["Exactly what I needed.", "Good, but the box arrived open.", "The colour is darker than in the photos.", "Second one I buy. Still great.", ""]
        let documents = (0..<260).map { number in
            let written = DemoClock.ago(hours: 2_600 - number * 9, seconds: random.int(0...30_000))
            let category = random.pick(ShopVocabulary.categories)
            return [
                "\"_id\": \(objectID(written))", "\"product\": \"\(random.pick(category.items))\"", "\"category\": \"\(category.name)\"",
                "\"rating\": \(random.pick([5, 5, 5, 4, 4, 3, 2, 1]))", "\"comment\": \"\(random.pick(comments))\"", "\"verified\": \(random.chance(80))",
                "\"score\": \(Double(random.int(10...99)) / 10)", "\"createdAt\": \(date(written))",
            ]
        }
        return collection("reviews", documents, comment: nil, fieldOrder: ["_id", "product", "category", "rating", "comment", "verified", "score", "createdAt"],
                          indexes: [IndexInfo(name: "product_1", columns: ["product"])])
    }

    private func collection(_ name: String, _ documents: [[String]], comment: String?, fieldOrder: [String], indexes: [IndexInfo]) -> DemoCollection {
        DemoCollection(name: name, comment: comment, indexes: [IndexInfo(name: "_id_", columns: ["_id"], isUnique: true, isPrimary: true)] + indexes,
                       fieldOrder: fieldOrder, documents: documents.compactMap { fields in
                           let text = "{\(fields.joined(separator: ", "))}"
                           return (try? JSONValue.parse(text)).map { DemoDocument(text: text, tree: $0) }
                       })
    }

    private mutating func objectID(_ date: Date) -> String {
        "{\"$oid\": \"\(String(Int(date.timeIntervalSince1970), radix: 16))\(random.hex(16))\"}"
    }

    private func date(_ date: Date) -> String { "{\"$date\": \"\(DemoClock.text(date, separator: .standard))Z\"}" }
}
