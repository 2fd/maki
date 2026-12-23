/// `/*!80000 … */`, `/*M!100100 … */` or `/*T! … */`: code for some servers, and a comment for the others.
struct VersionComment {
    enum Audience { case mysqlAndMariaDB, mariaDB, tiDB, nobody }

    let audience: Audience
    /// The first version that runs it. `nil` when all of them do.
    let version: Int?
    /// In the units of the scanner.
    let code: Range<Int>
    /// Not all servers end it, or read its version, in the same way.
    let isUnclear: Bool

    /// - Parameter range: Of an `executableComment` that has its end.
    init(_ range: Range<Int>, in units: [UInt16]) {
        let letter = units[range.lowerBound + 2], hasLetter = letter != .bang, end = range.upperBound - 2
        let start = range.lowerBound + (hasLetter ? 4 : 3)
        let digits = letter == Self.tiDBLetter ? 0 : units[start..<max(start, end)].prefix(6).prefix(while: \.isDigit).count
        // With fewer digits, they are part of the code.
        let versionEnd = digits < 5 ? start : start + digits
        let version = digits < 5 ? nil : units[start..<versionEnd].reduce(0) { $0 * 10 + Int($1 - .zero) }
        self.version = version
        code = versionEnd..<max(versionEnd, end)

        // Higher than any server. `mariadb-dump` starts its files with a comment like this one for its own client, with a command in it.
        let isForNoServer = version.map { $0 == 99_999 || $0 / 10 == 99_999 } ?? false, isForItsClient = units[code].first == .backslash
        audience = switch letter {
        case _ where isForNoServer: .nobody
        case .bang: .mysqlAndMariaDB
        case Self.mariaDBLetter: .mariaDB
        case Self.tiDBLetter: .tiDB
        default: .nobody
        }
        // Old servers only read five digits, and the sixth one starts a word or a number of the code.
        let hasLongVersion = digits == 6 && units[code].first?.isWordPart == true
        // For the servers that skip it, a comment with a letter is like any other one: it ends at the first `*/`.
        let hasComment = hasLetter && zip(units[code], units[code].dropFirst()).contains { $0 == .slash && $1 == .star }
        // TiDB runs them all.
        let isOnlyForTiDB = isForNoServer && !hasLetter && !isForItsClient
        // No server runs it, but not everybody who reads the file knows that.
        let hasOtherLetter = hasLetter && letter != Self.mariaDBLetter && letter != Self.tiDBLetter
        isUnclear = hasLongVersion || hasComment || isOnlyForTiDB || hasOtherLetter
    }

    private static let mariaDBLetter = UInt16(UInt8(ascii: "M")), tiDBLetter = UInt16(UInt8(ascii: "T"))
}
