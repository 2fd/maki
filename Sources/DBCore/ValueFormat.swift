/// How the tables show dates, times and numbers (DAT-8). It is only about how they look: what is edited, copied, exported or filtered is the value
/// as the server gave it. So it never converts a time to another zone, nor rounds a number.
public struct ValueFormat: Sendable, Hashable {
    public enum Date: String, Sendable, CaseIterable {
        case original, dayMonthYear, dayMonthYearDots, monthDayYear, dayMonthName, monthNameDay
    }

    /// The ones without seconds, and the ones without their fraction, are shorter than the value. The inspector has all of it.
    public enum Time: String, Sendable, CaseIterable {
        case original, hours24, hours24Seconds, hours12, hours12Seconds

        fileprivate var hasSeconds: Bool { self == .hours24Seconds || self == .hours12Seconds }
        fileprivate var hasHalves: Bool { self == .hours12 || self == .hours12Seconds }
    }

    /// By what separates the thousands.
    public enum Number: String, Sendable, CaseIterable {
        case original, comma, period, space, apostrophe

        fileprivate var separators: (group: Character, decimal: Character)? {
            switch self {
            case .original: nil
            case .comma: (",", ".")
            case .period: (".", ",")
            // A narrow one, where a line cannot break.
            case .space: ("\u{202F}", ",")
            case .apostrophe: ("’", ".")
            }
        }
    }

    public var date: Date
    public var time: Time
    public var number: Number

    public init(date: Date = .original, time: Time = .original, number: Number = .original) { (self.date, self.time, self.number) = (date, time, number) }

    /// `nil` when it is shown as it is: nobody asked for another format, or it is not a date, a time or a number that this can read.
    public func text(for value: DBValue, kind: ValueKind, typeName: String) -> String? {
        switch value {
        case .int, .uint, .double, .decimal:
            // A year is a number for MySQL, and SQLite can keep a date as one.
            guard number != .original, kind != .temporal, SQLDialect.baseType(typeName) != "year" else { return nil }
            return value.displayText.flatMap(grouped)
        case .temporal(let text): return moment(text, typeName)
        // SQLite has no type of its own for dates: only the column says that it has them.
        case .text(let text) where kind == .temporal: return moment(text, typeName)
        case .null, .bool, .text, .bytes, .json: return nil
        }
    }

    // MARK: Numbers

    /// `nil` for what is not only digits, such as `NaN` or `1e+20`.
    private func grouped(_ text: String) -> String? {
        guard let separators = number.separators else { return nil }
        var reader = DigitReader(text)
        let sign = reader.skip("-") ? "-" : "", digits = reader.digits()
        let decimals = reader.skip(".") ? reader.digits() : nil
        guard !digits.isEmpty, decimals?.isEmpty != true, reader.isAtEnd else { return nil }
        var result = sign
        let first = digits.count % 3
        for (index, digit) in digits.enumerated() {
            if index > 0, index % 3 == first { result.append(separators.group) }
            result.append(digit)
        }
        if let decimals { result += String(separators.decimal) + decimals }
        return result
    }

    // MARK: Dates and times

    /// Longer than any date with its time and its zone.
    private static let maximumLength = 64
    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    private func moment(_ text: String, _ typeName: String) -> String? {
        // The time of an interval is not one of the day.
        guard date != .original || time != .original, text.utf8.count <= Self.maximumLength, !SQLDialect.baseType(typeName).hasPrefix("interval") else { return nil }
        var reader = DigitReader(text)
        guard let day = reader.day() else {
            guard let hour = reader.hour(), reader.isAtEnd else { return nil }
            return shown(hour)
        }
        let dayText = shown(day.year, day.month, day.day)
        if reader.isAtEnd { return dayText }
        guard reader.skip(" ") || reader.skip("T") else { return nil }
        let start = reader.position
        guard let hour = reader.hour(), reader.isAtEnd else { return nil }
        let hourText = shown(hour)
        guard dayText != nil || hourText != nil else { return nil }
        // What has no other format stays as it was, on its side.
        return "\(dayText ?? String(text.prefix(10))) \(hourText ?? String(text[start...]))"
    }
    private func shown(_ year: Substring, _ month: Substring, _ day: Substring) -> String? {
        // MySQL has dates without a month, or without a day.
        guard let number = Int(month), (1...12).contains(number), day != "00" else { return nil }
        let name = Self.months[number - 1], short = day.hasPrefix("0") ? day.dropFirst() : day
        return switch date {
        case .original: nil
        case .dayMonthYear: "\(day)/\(month)/\(year)"
        case .dayMonthYearDots: "\(day).\(month).\(year)"
        case .monthDayYear: "\(month)/\(day)/\(year)"
        case .dayMonthName: "\(short) \(name) \(year)"
        case .monthNameDay: "\(name) \(short), \(year)"
        }
    }

    /// The zone always stays: without it, it would be another time.
    private func shown(_ hour: DigitReader.Hour) -> String? {
        // In MySQL, a time can also be longer than a day.
        guard time != .original, let number = Int(hour.hour), number < 24 else { return nil }
        var result = time.hasHalves ? "\((number + 11) % 12 + 1):\(hour.minute)" : "\(hour.hour):\(hour.minute)"
        if time.hasSeconds { result += ":\(hour.second ?? "00")" }
        if time.hasHalves { result += number < 12 ? " AM" : " PM" }
        return result + (time.hasHalves && !hour.zone.isEmpty && !hour.zone.hasPrefix(" ") ? " " : "") + hour.zone
    }
}

/// Reads dates and numbers as the servers write them. By hand, because the grid does it for each cell while it scrolls, and a `Regex` takes many times longer.
private struct DigitReader {
    struct Hour { let hour, minute: Substring, second: Substring?, zone: Substring }

    private let text: String
    private(set) var position: String.Index

    init(_ text: String) { (self.text, position) = (text, text.startIndex) }

    var isAtEnd: Bool { position == text.endIndex }

    mutating func skip(_ character: Unicode.Scalar) -> Bool {
        guard !isAtEnd, text.utf8[position] == UInt8(ascii: character) else { return false }
        position = text.utf8.index(after: position)
        return true
    }

    /// As many as there are, up to a limit.
    mutating func digits(atMost limit: Int = .max) -> Substring {
        let start = position
        var count = 0
        while count < limit, !isAtEnd, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(text.utf8[position]) {
            position = text.utf8.index(after: position)
            count += 1
        }
        return text[start..<position]
    }

    private mutating func digits(exactly count: Int) -> Substring? {
        let digits = digits(atMost: count)
        return digits.utf8.count == count ? digits : nil
    }

    /// `2026-01-31`. If it is not there, nothing was read.
    mutating func day() -> (year: Substring, month: Substring, day: Substring)? {
        let start = position
        guard let year = digits(exactly: 4), skip("-"), let month = digits(exactly: 2), skip("-"), let day = digits(exactly: 2) else {
            position = start
            return nil
        }
        return (year, month, day)
    }

    /// `14:30`, `14:30:05.123+00`, `14:30:05Z`, `14:30:05 UTC`
    mutating func hour() -> Hour? {
        guard let hour = digits(exactly: 2), skip(":"), let minute = digits(exactly: 2) else { return nil }
        var second: Substring?
        if skip(":") {
            second = digits(exactly: 2)
            guard second != nil, !skip(".") || !digits().isEmpty else { return nil }
        }
        let start = position
        _ = skip(" ")
        if skip("+") || skip("-") {
            repeat { guard digits(exactly: 2) != nil else { return nil } } while skip(":") || !isAtEnd
        } else if !skip("Z"), position != start || !isAtEnd {
            guard skip("U"), skip("T"), skip("C") else { return nil }
        }
        return Hour(hour: hour, minute: minute, second: second, zone: text[start..<position])
    }
}
extension ValueFormat.Date {
    /// An example, of a day that cannot be a month.
    public var displayName: String { self == .original ? "As in the database" : ValueFormat(date: self).text(for: .temporal("2026-01-31"), kind: .temporal, typeName: "date") ?? "" }
}

extension ValueFormat.Time {
    public var displayName: String { self == .original ? "As in the database" : ValueFormat(time: self).text(for: .temporal("14:30:05"), kind: .temporal, typeName: "time") ?? "" }
}

extension ValueFormat.Number {
    public var displayName: String { self == .original ? "As in the database" : ValueFormat(number: self).text(for: .decimal("1234567.89"), kind: .decimal, typeName: "numeric") ?? "" }
}
