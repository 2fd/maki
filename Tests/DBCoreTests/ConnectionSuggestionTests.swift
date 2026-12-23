import DBCore
import Foundation
import Testing

@Suite("Connection suggestions and aliases")
struct ConnectionSuggestionTests {
    @Test(arguments: [
        ("postgres://localhost/shop_production", .local), ("postgres://127.0.0.1:5433/shop", .local), ("redis://[::1]", .local),
        ("postgres://db.prod.acme.io/shop", .production), ("postgres://prod-db.acme.io/shop", .production), ("postgres://db.acme.io/shop_production", .production),
        ("postgres://prod1.acme.io/shop", .production), ("postgres://db.acme.io/shopprod", .production), ("mysql://db-prd.acme.io/shop", .production),
        ("postgres://db.staging.acme.io/shop", .staging), ("postgres://db.acme.io/shop-stg", .staging), ("postgres://preprod.acme.io/shop", .staging),
        ("postgres://pre-prod.acme.io/shop", .staging), ("postgres://uat.acme.io/shop", .staging),
        ("postgres://dev.acme.io/shop", .development), ("postgres://db.acme.io/shop_test", .development), ("postgres://non-prod.acme.io/shop", .development),
        ("postgres://nonprod.acme.io/shop", .development), ("postgres://prod.acme.io/shop_dev", .production),
        ("postgres://db.acme.io/products", .development), ("postgres://db.shop.dev/shop", .development), ("postgres://db.acme.io/shop", .development),
    ] as [(String, ConnectionEnvironment)])
    func environment(_ text: String, _ environment: ConnectionEnvironment) throws {
        #expect(try ConnectionStringParser.parse(text).config.environment == environment)
    }

    @Test func guessesAreReported() throws {
        #expect(note(try ConnectionStringParser.parse("postgres://db.acme.io/shop"), contains: "set to Development"))
        #expect(note(try ConnectionStringParser.parse("postgres://localhost/shop_production"), contains: "suggests production"))
        #expect(try ConnectionStringParser.parse("postgres://db.prod.acme.io/shop").notes.isEmpty)
        #expect(try ConnectionStringParser.parse("postgres://localhost/shop").notes.isEmpty)
    }

    @Test func credentialsNeverDecideTheEnvironment() throws {
        let parsed = try ConnectionStringParser.parse("postgres://prod:prod@db.acme.io/shop")
        #expect(parsed.config.environment == .development)
    }

    @Test(arguments: [
        ("postgres://db.acme.io/shop", "shop", "shop"), ("postgres://db.prod.acme.io/shop", "shop production", "shop-production"),
        ("postgres://db.acme.io/shop_production", "shop_production", "shop_production"), ("postgres://localhost/postgres", "Local PostgreSQL", "local-postgresql"),
        ("postgres://localhost/shop", "shop", "shop"), ("redis://cache.acme.io/3", "cache", "cache"), ("redis://localhost", "Local Redis", "local-redis"),
        ("mongodb+srv://cluster0.ab1cd.mongodb.net", "cluster0", "cluster0"), ("mysql://10.0.0.8", "MySQL", "mysql"),
        ("postgres://db.acme.io/T%C3%ADenda%20%F0%9F%9B%92%20Uno", "Tíenda 🛒 Uno", "tienda-uno"),
    ])
    func nameAndAlias(_ text: String, _ name: String, _ alias: String) throws {
        let config = try ConnectionStringParser.parse(text).config
        #expect(config.name == name)
        #expect(config.alias == alias)
    }

    @Test func defaultsForAgentsAreSafe() throws {
        #expect(try ConnectionStringParser.parse("postgres://db.acme.io/shop").config.agentAccess == .readOnly)
    }

    // MARK: Aliases

    @Test(arguments: [
        ("My Shop (prod)", "my-shop-prod"), ("  Ünïcode  Ñandú ", "unicode-nandu"), ("shop_dev", "shop_dev"), ("--rf", "rf"), ("__x__", "x"), ("", "connection"),
        ("🛒🛒", "connection"), ("a---b", "a---b"), ("a / b", "a-b"), ("Straße", "strasse"), ("Магазин", "magazin"),
    ])
    func slugs(_ text: String, _ alias: String) {
        let slug = ConnectionAlias.slugify(text)
        #expect(slug == alias)
        #expect(ConnectionAlias.problem(with: slug) == nil)
    }

    @Test func slugsAreAlwaysValid() {
        var generator = SplitMix(seed: 3)
        for _ in 0..<2_000 {
            let scalars = (0..<Int.random(in: 0...90, using: &generator)).compactMap { _ in Unicode.Scalar(UInt32.random(in: 0...0x3000, using: &generator)) }
            let slug = ConnectionAlias.slugify(String(String.UnicodeScalarView(scalars)))
            #expect(ConnectionAlias.problem(with: slug) == nil)
        }
    }

    @Test func uniqueAliases() {
        #expect(ConnectionAlias.unique("shop", among: ["blog"]) == "shop")
        #expect(ConnectionAlias.unique("shop", among: ["shop"]) == "shop-2")
        #expect(ConnectionAlias.unique("shop", among: ["shop", "shop-2", "shop-3"]) == "shop-4")
        let long = String(repeating: "a", count: ConnectionAlias.maximumLength)
        let unique = ConnectionAlias.unique(long, among: [long])
        #expect(unique != long)
        #expect(ConnectionAlias.problem(with: unique) == nil)
    }

    @Test(arguments: ["", "Shop", "my shop", "-shop", "_shop", "shop.dev", "ñandu", "a\n", String(repeating: "a", count: 65)])
    func invalidAliases(_ alias: String) { #expect(ConnectionAlias.problem(with: alias) != nil) }

    @Test func takenAliases() {
        #expect(ConnectionAlias.problem(with: "shop", among: ["shop"]) != nil)
        #expect(ConnectionAlias.problem(with: "shop", among: ["blog"]) == nil)
    }
}
