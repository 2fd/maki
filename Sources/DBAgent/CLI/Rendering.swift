import DBCore
import Foundation

/// What a reply prints: the data to the standard output and, line by line, what is about the data to the standard error (CLI-3).
struct Rendering: Sendable, Hashable {
    var output = ""
    var remarks: [String] = []
}

extension Rendering {
    init(_ status: AgentStatus, as format: OutputFormat) throws {
        let grid = ResultSet(columns: ["version", "locked", "paused", "pendingRequests"].map { ResultColumn(name: $0) },
                             rows: [[.text(status.version), .bool(status.isLocked), .bool(status.isPaused), .int(Int64(status.pendingRequests))]])
        // There is only one, so in JSON it is an object and not a list.
        output = try Self.text(of: grid, as: format == .json ? .jsonl : format)
    }

    init(_ connections: [AgentConnection], as format: OutputFormat) throws {
        let grid = ResultSet(columns: (["alias", "name", "engine", "service", "environment"] + AgentAction.allCases.map(\.rawValue)).map { ResultColumn(name: $0) },
                             rows: connections.map { connection in
                                 [connection.alias, connection.name, connection.engine.rawValue, connection.service.rawValue, connection.environment.rawValue].map(DBValue.text)
                                     + AgentAction.allCases.map { .text(connection.access[$0].rawValue) }
                             })
        output = try Self.text(of: grid, as: format)
        if connections.isEmpty { remarks = ["No connection is available to agents. The user can turn on the CLI mode of each one in \(AppIdentity.appName)."] }
    }

    init(_ transfer: AgentTransfer, as format: OutputFormat) throws {
        let fields: [(name: String, value: DBValue)] = [
            ("path", .text(transfer.path)), ("format", .text(transfer.format.commandName)), ("bytes", .int(transfer.bytes)), ("objects", .int(Int64(transfer.objects))),
            ("items", transfer.items.map { .int(Int64($0)) } ?? .null),
        ]
        if format == .table {
            // The path is too long for a column.
            let lines = fields.map { ($0.name, $0.value.displayText ?? "not counted") } + transfer.warnings.map { ("warning", $0) }
            output = lines.map { $0.0.padding(toLength: 9, withPad: " ", startingAt: 0) + TerminalText.escaped($0.1) + "\n" }.joined()
        } else {
            let grid = ResultSet(columns: fields.map { ResultColumn(name: $0.name) } + [ResultColumn(name: "warnings")],
                                 rows: [fields.map(\.value) + [.json(JSONFragment.encode(transfer.warnings))]])
            output = try Self.text(of: grid, as: format == .json ? .jsonl : format)
        }
    }

    /// - Parameter isList: Writes a list even with one result, for requests where the number of results depends on the data.
    init(_ reply: AgentResult, as format: OutputFormat, isList: Bool) throws {
        let hasSeveral = reply.results.count > 1
        if format == .json {
            let documents = try reply.results.map(Self.document)
            output = documents.count == 1 && !isList ? documents[0] + "\n" : "[" + documents.joined(separator: ",\n") + "]\n"
        } else {
            for (index, result) in reply.results.enumerated() {
                let title = "Result \(index + 1)"
                if hasSeveral, format == .table { output += TerminalText.escaped(result.commandTag ?? title) + ":\n" }
                output += try Self.text(of: result, as: format)
                // Rows of different results, one after the other, cannot be told apart in CSV.
                if index < reply.results.count - 1, format != .jsonl { output += format == .csv ? "\r\n" : "\n" }
                remarks.append((hasSeveral ? "\(title): " : "") + Self.summary(of: result))
                remarks += result.notices.map { "Notice: \($0)" }
            }
        }
        remarks += reply.notes
    }

    private static func text(of result: ResultSet, as format: OutputFormat) throws -> String {
        switch format {
        case .table: try ResultExporter.string(from: result, format: .table)
        case .json: TerminalText.escapedJSON(try ResultExporter.string(from: result, format: .json))
        case .jsonl: TerminalText.escapedJSON(try ResultExporter.string(from: result, format: .jsonLines))
        case .csv: try ResultExporter.string(from: result, format: .csv)
        }
    }

    // MARK: JSON

    /// One row per line, so that a reader can take a part of it.
    private static func document(of result: ResultSet) throws -> String {
        struct Column: Encodable { var name: String; var type: String? }
        // The keys of each row must be the names in `columns`, also when two columns have the same name.
        var named = result
        for (index, key) in uniqueKeys(result.columns.map(\.name)).enumerated() { named.columns[index].name = key }
        let columns = named.columns.map { JSONFragment.encode(Column(name: $0.name, type: $0.typeName.isEmpty ? nil : $0.typeName)) }
        let rows = try text(of: named, as: .jsonl).split(separator: "\n")

        let milliseconds = (result.duration / .milliseconds(1) * 1_000).rounded() / 1_000
        var fields = [
            #""columns": [\#(columns.joined(separator: ", "))]"#,
            #""rows": [\#(rows.isEmpty ? "" : "\n    " + rows.joined(separator: ",\n    ") + "\n  ")]"#,
            #""rowCount": \#(result.rows.count)"#,
            #""truncated": \#(result.isTruncated)"#,
            #""durationMs": \#(milliseconds)"#,
        ]
        if let affected = result.affectedRows { fields.append(#""affectedRows": \#(affected)"#) }
        if let read = result.rowsRead { fields.append(#""rowsRead": \#(read)"#) }
        if let command = result.commandTag { fields.append(#""command": \#(JSONFragment.encode(command))"#) }
        if !result.notices.isEmpty { fields.append(#""notices": \#(JSONFragment.encode(result.notices))"#) }
        return "{\n  " + fields.joined(separator: ",\n  ") + "\n}"
    }

    /// `id`, `id` becomes `id`, `id_2`.
    private static func uniqueKeys(_ names: [String]) -> [String] {
        let original = Set(names)
        var used: Set<String> = []
        var next: [String: Int] = [:]
        return names.map { name in
            guard !used.insert(name).inserted else { return name }
            var number = next[name] ?? 2
            while original.contains("\(name)_\(number)") || used.contains("\(name)_\(number)") { number += 1 }
            next[name] = number + 1
            used.insert("\(name)_\(number)")
            return "\(name)_\(number)"
        }
    }

    // MARK: Remarks

    private static func summary(of result: ResultSet) -> String {
        let outcome = result.columns.isEmpty ? result.affectedRows.map { "\(rows($0)) affected" } ?? result.commandTag ?? "Done" : rows(result.rows.count)
        let milliseconds = Int((result.duration / .milliseconds(1)).rounded())
        // Not the ones above: some services charge for these.
        let details = [milliseconds > 0 ? "\(milliseconds) ms" : nil, result.rowsRead.map { "\(rows($0)) read" }].compactMap(\.self)
        return details.isEmpty ? outcome : "\(outcome) (\(details.joined(separator: ", ")))"
    }

    private static func rows(_ count: Int) -> String { count == 1 ? "1 row" : "\(count) rows" }
}
