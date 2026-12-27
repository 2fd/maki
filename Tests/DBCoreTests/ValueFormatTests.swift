import DBCore
import Testing

/// DAT-8: how the tables show dates, times and numbers.
struct ValueFormatTests {
    private func date(_ text: String, _ date: ValueFormat.Date = .original, _ time: ValueFormat.Time = .original, type: String = "timestamp") -> String? {
        ValueFormat(date: date, time: time).text(for: .temporal(text), kind: .temporal, typeName: type)
    }
    private func number(_ value: DBValue, _ number: ValueFormat.Number, kind: ValueKind = .decimal, type: String = "numeric") -> String? {
        ValueFormat(number: number).text(for: value, kind: kind, typeName: type)
    }

    @Test func nothingChangesUntilItIsAskedFor() {
        for value in [DBValue.temporal("2026-01-31 14:30:05"), .int(1_234_567), .decimal("1234.5"), .text("a"), .null] {
            #expect(ValueFormat().text(for: value, kind: .other, typeName: "") == nil)
        }
        // Each one is only about its own values.
        #expect(date("14:30:05", .dayMonthYear) == nil && date("2026-01-31", .original, .hours12) == nil)
        #expect(number(.temporal("2026-01-31"), .comma) == nil)
    }

    @Test func dates() {
        let shown = ValueFormat.Date.allCases.map { date("2026-01-05", $0) }
        #expect(shown == [nil, "05/01/2026", "05.01.2026", "01/05/2026", "5 Jan 2026", "Jan 5, 2026"])
    }

    @Test func times() {
        let shown = ValueFormat.Time.allCases.map { date("14:30:05.123456", .original, $0) }
        #expect(shown == [nil, "14:30", "14:30:05", "2:30 PM", "2:30:05 PM"])
        #expect(date("00:05", .original, .hours12) == "12:05 AM" && date("12:00:00", .original, .hours12) == "12:00 PM" && date("09:07", .original, .hours24Seconds) == "09:07:00")
    }

    /// As each server writes them. The zone is never lost.
    @Test func bothTogether() {
        #expect(date("2026-01-31 14:30:05.12+00", .dayMonthYear, .hours24) == "31/01/2026 14:30+00")
        #expect(date("2026-01-31 14:30:05-03:30", .monthNameDay, .hours12Seconds) == "Jan 31, 2026 2:30:05 PM -03:30")
        #expect(date("2026-01-31T14:30:05.120Z", .dayMonthName, .hours24Seconds) == "31 Jan 2026 14:30:05Z")
        #expect(date("2026-01-31 14:30:05 UTC", .original, .hours12) == "2026-01-31 2:30 PM UTC")
        #expect(date("2026-01-31T14:30:05.12", .dayMonthYear) == "31/01/2026 14:30:05.12")
    }

    @Test func whatItCannotReadStays() {
        for text in ["infinity", "-infinity", "0044-03-15 BC", "10000-01-01", "2026-13-01", "0000-00-00", "2026-05-00", "now", ""] { #expect(date(text, .dayMonthName, .hours12) == nil, "\(text)") }
        // An amount of time, and not a time of the day.
        for text in ["838:59:59", "-01:00:00", "35:00:00"] { #expect(date(text, .dayMonthYear, .hours12, type: "time") == nil, "\(text)") }
        #expect(date("02:03:04", .dayMonthYear, .hours12, type: "interval") == nil && date("02:03:04", .dayMonthYear, .hours12, type: "interval(3)") == nil)
    }

    /// SQLite.
    @Test func theColumnSaysThatATextIsADate() {
        let format = ValueFormat(date: .dayMonthYear, number: .comma), text = DBValue.text("2026-01-31")
        #expect(format.text(for: text, kind: .temporal, typeName: "DATE") == "31/01/2026")
        #expect(format.text(for: text, kind: .text, typeName: "TEXT") == nil)
        #expect(format.text(for: .int(1_704_067_200), kind: .temporal, typeName: "DATETIME") == nil)
    }

    @Test func numbers() {
        let shown = ValueFormat.Number.allCases.map { number(.decimal("-1234567.8900"), $0) }
        #expect(shown == [nil, "-1,234,567.8900", "-1.234.567,8900", "-1\u{202F}234\u{202F}567,8900", "-1’234’567.8900"])
        #expect(number(.int(123), .comma) == "123" && number(.int(-1_234), .comma) == "-1,234" && number(.int(100_000), .comma) == "100,000")
        #expect(number(.uint(.max), .comma) == "18,446,744,073,709,551,615" && number(.double(0.5), .period) == "0,5")
        // More digits than any native number has.
        #expect(number(.decimal("12345678901234567890123.00001"), .comma) == "12,345,678,901,234,567,890,123.00001")
    }

    @Test func whatIsNotOnlyDigitsStays() {
        for value in [DBValue.decimal("NaN"), .double(.infinity), .double(1e30), .text("1234567"), .bool(true)] { #expect(number(value, .comma) == nil, "\(value)") }
        #expect(number(.int(2026), .comma, kind: .integer, type: "year") == nil)
    }

    @Test func eachOptionIsAnExample() {
        #expect(ValueFormat.Date.allCases.map(\.displayName) == ["As in the database", "31/01/2026", "31.01.2026", "01/31/2026", "31 Jan 2026", "Jan 31, 2026"])
        #expect(ValueFormat.Time.allCases.map(\.displayName) == ["As in the database", "14:30", "14:30:05", "2:30 PM", "2:30:05 PM"])
        #expect(ValueFormat.Number.allCases.map(\.displayName) == ["As in the database", "1,234,567.89", "1.234.567,89", "1\u{202F}234\u{202F}567,89", "1’234’567.89"])
    }
}
