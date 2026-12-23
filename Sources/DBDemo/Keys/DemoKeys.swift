import DBCore
import Foundation

/// Keys of the demo shop for Redis and Memcached.
struct DemoKeys {
    private var random = SeededGenerator(seed: 6_379)
    private var entries: [Data: DemoEntry] = [:]

    static func redis() -> DemoKeyspace {
        var keys = DemoKeys()
        keys.addRedisStrings()
        keys.addRedisCollections()
        return DemoKeyspace(engine: .redis, entries: keys.entries)
    }

    static func memcached() -> DemoKeyspace {
        var keys = DemoKeys()
        keys.addMemcachedItems()
        return DemoKeyspace(engine: .memcached, entries: keys.entries)
    }

    private mutating func add(_ key: String, _ value: DemoKeyValue, ttl: Int? = nil, _ attributes: [String: String]) {
        entries[Data(key.utf8)] = DemoEntry(value: value, ttl: ttl.map { .seconds($0) }, attributes: attributes)
    }

    private mutating func addRedisStrings() {
        for _ in 1...60 {
            add("session:\(random.hex(16))", .string(session()), ttl: random.int(120...86_400), ["encoding": "raw"])
        }
        for id in 1...45 {
            add("cache:product:\(id)", .string(product(id)), ttl: random.int(10...900), ["encoding": "raw"])
        }
        for _ in 1...24 {
            // 192.0.2.0/24 is reserved for documentation.
            add("ratelimit:192.0.2.\(random.int(1...254))", .string(Data(String(random.int(1...100)).utf8)), ttl: random.int(1...60), ["encoding": "int"])
        }
        add("config:maintenance", .string(Data("off".utf8)), ["encoding": "embstr"])
        add("counter:orders", .string(Data("10420".utf8)), ["encoding": "int"])
        // A key and a value that are not text.
        entries[Data([0x74, 0x6D, 0x70, 0x3A, 0xFF, 0x00, 0x9C])] = DemoEntry(value: .string(Data(random.bytes(48))), attributes: ["encoding": "raw"])
    }

    private mutating func addRedisCollections() {
        for id in 1...40 {
            let name = "\(random.pick(ShopVocabulary.firstNames)) \(random.pick(ShopVocabulary.lastNames))"
            let fields = [("name", name), ("email", "user\(id)@example.com"), ("plan", random.pick(["free", "plus", "business"])),
                          ("logins", String(random.int(1...900))), ("last_seen", DemoClock.text(DemoClock.ago(hours: random.int(1...300))))]
            add("user:\(id):profile", .hash(fields.map { (Data($0.utf8), Data($1.utf8)) }), ["encoding": "listpack"])
            if random.chance(50) {
                let items = (1...random.int(1...6)).map { _ in Data("product:\(random.int(1...45))".utf8) }
                add("user:\(id):cart", .list(items), ttl: 604_800, ["encoding": "listpack"])
            }
        }
        add("queue:emails", .list((1...640).map { Data(#"{"id":\#($0),"template":"order-shipped"}"#.utf8) }), ["encoding": "quicklist"])
        add("online:users", .set((1...35).map { Data("user:\($0 * 4)".utf8) }), ["encoding": "hashtable"])
        let scores = (1...80).map { (member: Data("user:\($0)".utf8), score: Double(random.int(100...9_900)) / 10) }
        add("leaderboard:weekly", .sortedSet(scores.sorted { ($0.score, $0.member.readable) < ($1.score, $1.member.readable) }), ["encoding": "skiplist"])
        add("events:orders", .stream((0..<120).map { number in
            let moment = Int(DemoClock.ago(seconds: (120 - number) * 97).timeIntervalSince1970) * 1_000
            return ("\(moment)-0", #"{"order":"\#(10_300 + number)","type":"\#(random.pick(["created", "paid", "shipped"]))"}"#)
        }), ["encoding": "stream"])
        add("feature:flags", .hash([("new-checkout", "1"), ("dark-mode", "1"), ("gift-cards", "0")].map { (Data($0.utf8), Data($1.utf8)) }), ["encoding": "listpack"])
    }

    private mutating func addMemcachedItems() {
        for id in 1...70 { addItem("product:\(id)", product(id), ttl: random.int(30...3_600)) }
        for _ in 1...50 { addItem("session_\(random.hex(12))", session(), ttl: random.int(600...7_200)) }
        for name in ["home", "category_kitchen", "category_office", "footer"] {
            addItem("fragment:\(name)", Data("<section class=\"\(name)\"><h2>Example fragment</h2></section>".utf8), ttl: nil)
        }
    }

    private mutating func addItem(_ key: String, _ value: Data, ttl: Int?) {
        add(key, .string(value), ttl: ttl, ["flags": random.pick(["0", "0", "2", "16"]), "cas": String(random.int(1_000...90_000))])
    }

    private mutating func product(_ id: Int) -> Data {
        let category = random.pick(ShopVocabulary.categories)
        return Data(#"{"id":\#(id),"name":"\#(random.pick(category.items))","category":"\#(category.name)","price":"\#(random.int(4...180)).90"}"#.utf8)
    }

    private mutating func session() -> Data {
        Data(#"{"user_id":\#(random.int(1...140)),"csrf":"example-\#(random.hex(8))","created_at":"\#(DemoClock.text(DemoClock.ago(hours: random.int(0...20))))"}"#.utf8)
    }
}
