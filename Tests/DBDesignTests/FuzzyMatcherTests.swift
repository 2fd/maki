import DBDesign
import Foundation
import Testing

struct FuzzyMatcherTests {
    private func matched(_ query: String, _ candidate: String) -> [String]? {
        FuzzyMatcher.match(query, in: candidate).map { $0.ranges.map { String(candidate[$0]) } }
    }

    private func order(_ query: String, _ names: [String]) -> [String] { FuzzyMatcher.rank(names, query: query) { $0 }.map(\.item) }

    @Test func findsTheLettersInOrder() {
        #expect(matched("ord", "orders") == ["ord"])
        #expect(matched("uo", "user_orders") == ["u", "o"])
        #expect(matched("ORD", "customer_orders") == ["ord"])
        #expect(matched("sro", "orders") == nil)
        #expect(matched("orderss", "orders") == nil)
        #expect(matched("x", "") == nil)
    }

    @Test func aBlankQueryMatchesEverything() {
        #expect(FuzzyMatcher.match("", in: "orders") == FuzzyMatcher.match("  ", in: "orders"))
        #expect(FuzzyMatcher.match("", in: "orders")?.ranges.isEmpty == true)
        #expect(order("", ["b", "a"]) == ["b", "a"])
    }

    @Test func ignoresCaseAccentsAndSpaces() {
        #expect(matched("facturacion", "Facturación") == ["Facturación"])
        #expect(matched("ñandu", "NANDU") == ["NANDU"])
        #expect(matched("user ord", "user_orders") == ["user", "ord"])
        #expect(matched("e", "cafe\u{301}") == ["e\u{301}"])
    }

    @Test func prefersStartsRunsAndShortNames() {
        #expect(order("ord", ["records", "customer_orders", "orders_archive", "orders"]) == ["orders", "orders_archive", "customer_orders", "records"])
        #expect(order("us", ["status", "campus", "users"]).first == "users")
        #expect(order("oi", ["origin", "order_items", "orderItems"]).last == "origin")
        #expect(order("user", ["u_s_e_r", "superuser", "user"]) == ["user", "superuser", "u_s_e_r"])
    }

    @Test func picksTheBestPlaceForEachLetter() {
        // The first `o` is in `foo`, but the word that matches is the second one.
        #expect(matched("ord", "foo_orders") == ["ord"])
        #expect(matched("oi", "foo_order_items") == ["o", "i"])
        #expect(FuzzyMatcher.match("oi", in: "foo_order_items")?.ranges.first?.lowerBound == "foo_order_items".firstIndex(of: "_").map("foo_order_items".index(after:)))
    }

    @Test func rankKeepsTheOrderOfEqualsAndTheLimit() {
        #expect(order("a", ["ab", "ac", "ad"]) == ["ab", "ac", "ad"])
        #expect(FuzzyMatcher.rank(["ab", "ac", "ad"], query: "a", limit: 2) { $0 }.count == 2)
        #expect(FuzzyMatcher.rank(["ab"], query: "a", limit: -1) { $0 }.isEmpty)
    }

    @Test func highlightsTheMatch() throws {
        let match = try #require(FuzzyMatcher.match("uo", in: "user_orders"))
        let bold = match.highlighted("user_orders").runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.count
        #expect(bold == 2)
        // Ranges of another text are ignored.
        #expect(String(match.highlighted("u").characters) == "u")
    }

    @Test func largeCatalogsAndHostileNamesAreFast() {
        let names = (0..<10_000).map { "schema_\($0 % 40).customer_order_line_item_\($0)" }
        #expect(ContinuousClock().measure { _ = order("cust ord", names) } < .seconds(6))
        let hostile = String(repeating: "a", count: 1_000_000) + "b"
        let marks = "a" + String(repeating: "\u{301}", count: 500_000)
        #expect(ContinuousClock().measure {
            _ = FuzzyMatcher.match(String(repeating: "a", count: 100_000), in: hostile)
            _ = FuzzyMatcher.match("ab", in: marks)
        } < .seconds(3))
    }
}
