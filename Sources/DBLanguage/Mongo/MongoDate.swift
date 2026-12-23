/// ISO 8601 conversion for BSON dates: integer arithmetic only, proleptic Gregorian calendar, UTC.
enum MongoDate {
    private static let dayMilliseconds: Int64 = 86_400_000

    /// `2024-05-01T10:20:30.123Z`; the fraction only when it is not zero. `nil` outside the years 1970 to 9999, which
    /// Extended JSON writes as a number.
    static func isoText(milliseconds: Int64) -> String? {
        guard (0...253_402_300_799_999).contains(milliseconds) else { return nil }
        let (year, month, day) = civil(fromDays: milliseconds / dayMilliseconds)
        let time = milliseconds % dayMilliseconds
        let fraction = time % 1000
        let padded = { (value: Int64, width: Int) in
            let text = String(value)
            return String(repeating: "0", count: max(0, width - text.count)) + text
        }
        return "\(padded(year, 4))-\(padded(month, 2))-\(padded(day, 2))T\(padded(time / 3_600_000, 2)):"
            + "\(padded(time / 60_000 % 60, 2)):\(padded(time / 1000 % 60, 2))\(fraction == 0 ? "" : "." + padded(fraction, 3))Z"
    }

    struct Parsed {
        var milliseconds: Int64
        /// False when the text has a time but no zone: JavaScript then uses the zone of the computer.
        var isUnambiguous: Bool
    }

    /// Reads `YYYY-MM-DD`, optionally with `Thh:mm[:ss[.fraction]]` and `Z` or `±hh[:mm]`.
    static func parse(_ text: String) -> Parsed? {
        var reader = Reader(units: Array(text.utf16))
        guard let year = reader.number(digits: 4), reader.take(.minus), let month = reader.number(digits: 2),
              reader.take(.minus), let day = reader.number(digits: 2),
              (1...12).contains(month), (1...daysInMonth(month, year: year)).contains(day) else { return nil }
        let days = days(fromYear: year, month: month, day: day) * dayMilliseconds
        if reader.isAtEnd { return Parsed(milliseconds: days, isUnambiguous: true) }

        guard reader.take(0x54 /* T */) || reader.take(0x74) || reader.take(.space), let hour = reader.number(digits: 2),
              reader.take(.colon), let minute = reader.number(digits: 2), hour < 24, minute < 60 else { return nil }
        var time = hour * 3_600_000 + minute * 60_000
        if reader.take(.colon) {
            guard let second = reader.number(digits: 2), second < 60 else { return nil }
            time += second * 1000
            if reader.take(.dot) {
                guard let fraction = reader.fraction() else { return nil }
                time += fraction
            }
        }
        if reader.isAtEnd { return Parsed(milliseconds: days + time, isUnambiguous: false) }

        if !reader.take(0x5A /* Z */), !reader.take(0x7A) {
            let isWest = reader.take(.minus)
            guard isWest || reader.take(.plus), let hours = reader.number(digits: 2), hours < 24 else { return nil }
            var offset = hours * 3_600_000
            if !reader.isAtEnd {
                _ = reader.take(.colon)
                guard let minutes = reader.number(digits: 2), minutes < 60 else { return nil }
                offset += minutes * 60_000
            }
            time -= isWest ? -offset : offset
        }
        return reader.isAtEnd ? Parsed(milliseconds: days + time, isUnambiguous: true) : nil
    }

    // Day arithmetic from Howard Hinnant's "chrono-compatible low-level date algorithms", for years from 0.

    private static func days(fromYear year: Int64, month: Int64, day: Int64) -> Int64 {
        let shifted = month <= 2 ? year - 1 : year
        let era = (shifted >= 0 ? shifted : shifted - 399) / 400
        let yearOfEra = shifted - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }

    private static func civil(fromDays days: Int64) -> (year: Int64, month: Int64, day: Int64) {
        let shifted = days + 719_468
        let era = shifted / 146_097
        let dayOfEra = shifted % 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * shiftedMonth + 2) / 5 + 1)
    }

    private static func daysInMonth(_ month: Int64, year: Int64) -> Int64 {
        switch month {
        case 2: year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
    }

    private struct Reader {
        let units: [UInt16]
        var index = 0

        var isAtEnd: Bool { index == units.count }

        mutating func take(_ unit: UInt16) -> Bool {
            guard units.unit(at: index) == unit else { return false }
            index += 1
            return true
        }

        mutating func number(digits: Int) -> Int64? {
            guard units.count - index >= digits else { return nil }
            var value: Int64 = 0
            for unit in units[index..<index + digits] {
                guard unit.isDigit else { return nil }
                value = value * 10 + Int64(unit - .zero)
            }
            index += digits
            return value
        }

        /// Milliseconds from any number of fraction digits; the ones after the third are dropped, as BSON has no room.
        mutating func fraction() -> Int64? {
            let end = units.end(from: index) { $0.isDigit }
            guard end > index else { return nil }
            var value: Int64 = 0
            for offset in 0..<3 { value = value * 10 + (index + offset < end ? Int64(units[index + offset] - .zero) : 0) }
            index = end
            return value
        }
    }
}
