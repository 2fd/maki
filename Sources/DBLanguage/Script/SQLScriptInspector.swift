import DBCore
import Foundation

/// What an SQL file will do, read without a connection (DMP-7).
public struct SQLScriptInspection: Sendable, Hashable {
    /// The warnings start with the refusals.
    public var dump: DumpInspection
    /// Why the file cannot be restored (DMP-10), for people. Usually empty.
    public var refusals: [String]
    /// The statements that do not work inside a transaction, or that end it (DMP-9). In MySQL, any `CREATE` ends it.
    public var transactionBlockers: [String]

    public var canRunInTransaction: Bool { transactionBlockers.isEmpty }
    /// Whether a restore can put everything in a transaction of its own. A `BEGIN` and a `COMMIT` of the file do no harm, because it leaves them out.
    /// `pg_dump` writes them around large objects.
    public var fitsInOneTransaction: Bool { transactionBlockers.allSatisfy(Self.isLeftOut) }

    static func isLeftOut(_ blocker: String) -> Bool { ["BEGIN", "START", "COMMIT", "END"].contains { blocker.hasSuffix(": \($0)") } }

    /// Joins what the dialects see in the same file.
    fileprivate mutating func add(_ other: SQLScriptInspection) {
        dump.objects.addMissing(other.dump.objects)
        dump.isDestructive = dump.isDestructive || other.dump.isDestructive
        dump.addsRows = dump.addsRows || other.dump.addsRows
        dump.replacement = dump.replacement ?? other.dump.replacement
        dump.warnings.addMissing(other.dump.warnings)
        refusals.addMissing(other.refusals)
        transactionBlockers.addMissing(other.transactionBlockers)
    }
}

public enum SQLScriptInspector {
    /// Reads the whole file once, or twice if nothing in it tells the engine. The position of `input` stays as it is.
    ///
    /// Throws when the file cannot be restored to its end: see `SQLScriptReader`.
    /// - Parameter dialect: Of the server that will get the file. `nil` guesses it.
    @concurrent
    public static func inspect(_ input: DumpReader, dialect: SQLDialect? = nil) async throws -> SQLScriptInspection {
        let origin = try ScriptOrigin(input)
        if let dialect = dialect ?? origin.dialect {
            return inspection([try await survey(input, dialect).result(from: origin, engine: dialect.engine)])
        }
        var readings: [ScriptSurvey.Result] = [], failure: (any Error)?
        for dialect in SQLDialect.allCases where dialect.has(.scripts) {
            do {
                readings.append(try await survey(input, dialect).result(from: origin, engine: nil))
            } catch DBError.cancelled {
                throw DBError.cancelled
            } catch {
                failure = failure ?? error
            }
        }
        guard !readings.isEmpty else { throw failure ?? DBError.file("The file cannot be read.") }
        var inspection = inspection(readings)
        inspection.dump.warnings.append("The file does not say whether it is for PostgreSQL, MySQL or SQLite.")
        return inspection
    }

    private static func inspection(_ readings: [ScriptSurvey.Result]) -> SQLScriptInspection {
        var inspection = readings[0].inspection
        for other in readings.dropFirst() { inspection.add(other.inspection) }
        inspection.dump.warnings += ScriptWarnings.texts(of: readings.map(\.warnings))
        return inspection
    }

    private static func survey(_ input: DumpReader, _ dialect: SQLDialect) async throws -> ScriptSurvey {
        var script = try SQLScriptReader(input, dialect: dialect)
        var survey = ScriptSurvey(dialect: dialect)
        var lastPause = script.offset
        while let item = try script.next() {
            try survey.observe(item)
            // A file of several GB must not keep a thread of the pool for itself.
            if script.offset - lastPause > 1 << 24 {
                lastPause = script.offset
                await Task.yield()
            }
        }
        return survey
    }
}
