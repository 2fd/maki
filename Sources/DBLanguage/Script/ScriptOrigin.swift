import DBCore
import Foundation

/// Where an SQL file comes from, by the comments that `pg_dump` and `mysqldump` write at its start and end, or by its syntax.
struct ScriptOrigin {
    private(set) var dialect: SQLDialect?
    /// For example `PostgreSQL 17.5`.
    private(set) var source: String?
    private(set) var database: String?
    /// The tool always ends its files with a comment, and this one does not have it.
    private(set) var isCut = false

    private static let headLength = 1 << 16, tailLength = 1 << 12

    private static let tools: [(title: String, dialect: SQLDialect, end: String?)] = [
        ("PostgreSQL database dump", .postgres, "PostgreSQL database dump complete"),
        ("PostgreSQL database cluster dump", .postgres, "PostgreSQL database cluster dump complete"),
        ("MySQL dump", .mysql, "Dump completed"),
        ("MariaDB dump", .mysql, "Dump completed"),
        ("phpMyAdmin SQL Dump", .mysql, nil),
    ]

    init(_ input: DumpReader) throws {
        let reader = try DumpReader(input.file)
        let head = String(decoding: try reader.read(upTo: Self.headLength), as: UTF8.self)
        var end: String?
        // The first line that says something wins, because the data of the file can have anything.
        for line in head.split(whereSeparator: \.isNewline).lazy.filter({ $0.hasPrefix("--") }).prefix(100) {
            let comment = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if let tool = Self.tools.first(where: { comment.hasPrefix($0.title) }), dialect == nil {
                dialect = tool.dialect
                end = tool.end
            } else if let version = Self.value(of: "Dumped from database version", in: comment) {
                source = source ?? "PostgreSQL \(version.prefix { $0 != " " })".forDisplay
            } else if let version = Self.value(of: "Server version", in: comment) {
                source = source ?? Self.product(version).forDisplay
            } else if comment.hasPrefix("Host:") || comment.hasPrefix("Database:"), let start = comment.range(of: "Database:")?.lowerBound {
                database = database ?? Self.value(of: "Database:", in: String(comment[start...]))?.trimmingCharacters(in: ["`"]).forDisplay
            }
        }
        dialect = dialect ?? Self.guess(from: head)
        if let end {
            reader.seek(to: reader.size - Int64(Self.tailLength))
            isCut = !String(decoding: try reader.read(upTo: Self.tailLength), as: UTF8.self).contains("-- \(end)")
        }
    }

    private static func value(of label: String, in comment: String) -> String? {
        guard comment.hasPrefix(label) else { return nil }
        let value = comment.dropFirst(label.count).trimmingCharacters(in: [" ", "\t", ":"])
        return value.isEmpty ? nil : value
    }

    /// `10.11.6-MariaDB-log` and `8.0.33-0ubuntu0` as `MariaDB 10.11.6` and `MySQL 8.0.33`.
    private static func product(_ version: String) -> String {
        // Old clients only accept a MariaDB that starts like this.
        let version = version.hasPrefix("5.5.5-") ? version.dropFirst(6) : version[...]
        return "\(version.contains("MariaDB") ? "MariaDB" : "MySQL") \(version.prefix { $0 != "-" && $0 != " " })"
    }

    // MARK: Syntax

    /// The dialect that explains the text, if the other one explains almost nothing.
    private static func guess(from text: String) -> SQLDialect? {
        // Every tool for SQLite starts with `PRAGMA foreign_keys=OFF`, and nobody else has this word.
        if SQLLexer.tokenize(text, dialect: .sqlite).first(where: { !$0.isTrivia && !$0.isSymbol(";") })?.keyword == "PRAGMA" { return .sqlite }
        let postgres = SQLLexer.tokenize(text, dialect: .postgres).reduce(0) { $0 + postgresEvidence($1) }
        let mysql = SQLLexer.tokenize(text, dialect: .mysql).reduce(0) { $0 + mysqlEvidence($1) }
        if postgres > 4 * mysql { return .postgres }
        return mysql > 4 * postgres ? .mysql : nil
    }

    private static func postgresEvidence(_ token: SQLToken) -> Int {
        switch token.kind {
        // The data of a `COPY` can have anything.
        case .word where token.keyword == "STDIN": 10_000
        case .word: postgresWords.contains(token.keyword ?? "") ? 1 : 0
        case .string: token.defect == nil && ["$", "E", "e"].contains(token.text.first) ? 1 : 0
        case .operator: token.isSymbol("::") ? 1 : 0
        default: 0
        }
    }

    private static func mysqlEvidence(_ token: SQLToken) -> Int {
        switch token.kind {
        case .word: mysqlWords.contains(token.keyword ?? "") ? 1 : 0
        case .quotedIdentifier, .executableComment: token.defect == nil ? 1 : 0
        default: 0
        }
    }

    private static let postgresWords: Set = [
        "BIGSERIAL", "BYTEA", "EXTENSION", "JSONB", "NEXTVAL", "PG_CATALOG", "PLPGSQL", "PUBLIC", "REGCLASS", "SEARCH_PATH", "SERIAL", "SETVAL",
        "STANDARD_CONFORMING_STRINGS", "TIMESTAMPTZ",
    ]
    private static let mysqlWords: Set = [
        "AUTO_INCREMENT", "CHARSET", "DATETIME", "DELIMITER", "ENGINE", "FOREIGN_KEY_CHECKS", "INNODB", "LONGBLOB", "LONGTEXT", "MEDIUMTEXT",
        "SQL_MODE", "TINYINT", "UNLOCK", "UNSIGNED", "UTF8MB4",
    ]
}

extension StringProtocol {
    /// Text of the file in a message for people: short, in one line, and without characters that change how the rest is shown.
    var forDisplay: String {
        String(String.UnicodeScalarView(unicodeScalars.prefix(128).map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned: "\u{FFFD}"
            default: scalar
            }
        }))
    }
}
