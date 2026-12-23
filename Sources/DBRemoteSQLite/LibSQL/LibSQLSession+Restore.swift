import DBCore
import DBSQLite

extension LibSQLSession {
    func restore(_ inspection: DumpInspection, from input: DumpReader, options: RestoreOptions, progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        guard !purpose.isReadOnly else { throw DBError.unsupported("This connection is read-only.") }
        guard inspection.format == .sql else { throw DBError.unsupported("Only an SQL file can be restored in this database.") }
        if let engine = inspection.engine, engine != .sqlite { throw DBError.unsupported("The file is for \(engine.displayName), not for SQLite.") }
        progress(DumpProgress(current: "Reading the file", totalBytes: input.size))
        let contents = try RestoreScript.survey(input)
        guard contents.statements > 0 else { throw DBError.file("The file has no statements to run.") }
        try await findHiddenTables()
        let hidden = hiddenTables
        let removals = options.replacesExisting
            ? try await RestorePlan.removals(for: contents, from: self, isHidden: { hidden.contains($0.folded) }) { "SELECT * FROM pragma_foreign_key_list(\(SQLiteLiteral.text($0)))" } : []

        let warning = try await RestorePlan.warningOfTriggers(for: contents, in: self)
        let restorer = LibSQLRestorer(server: server, dialect: dialect, input: input, removals: removals, contents: contents, progress: progress)
        var report: DumpReport
        do {
            report = try await restorer.run()
        } catch { throw (error as? HranaFailure)?.error ?? error.asDBError }
        if let warning { report.warnings.append(warning) }
        if report.bytes == input.size { report.warnings += await brokenReferences() }
        return report
    }

    /// The foreign keys are not checked while the file is restored, because a table can come before the one that it needs.
    private func brokenReferences() async -> [String] {
        guard let rows = try? await read(["SELECT \"table\", count(*) FROM pragma_foreign_key_check GROUP BY 1"])[0].rows else { return ["The foreign keys could not be checked."] }
        let tables = rows.compactMap { $0.first?.displayText }, count = rows.compactMap { $0.last?.displayText.flatMap { Int($0) } }.reduce(0, +)
        guard count > 0 else { return [] }
        return ["\(counted(count, "row")) of \(quotedList(tables)) \(count == 1 ? "points" : "point") to rows that do not exist. The file or the database already had them so."]
    }
}

/// Sends a file in groups of statements. All of them go in one transaction, if the server keeps it long enough. If it does not, nothing was
/// saved, and the file goes from its start in groups that are saved one by one.
private struct LibSQLRestorer {
    let server: HranaServer
    let dialect: LibSQLSession.Dialect
    let input: DumpReader
    let removals: [String]
    let contents: RestoreScript.Contents
    let progress: DumpProgressHandler

    private static let groupBytes = 1 << 20, groupStatements = 200
    private static let patience = Duration.seconds(600)
    /// It only counts outside of a transaction. A server that does not take it checks the keys, and says so when one fails.
    private static let withoutKeys = HranaRequest.execute("PRAGMA foreign_keys = OFF")

    private struct Group {
        var statements: [(text: String, isRows: Bool)] = []
        var bytes = 0
        /// Of the last statement.
        var line = 1
        var summary: String?
        /// Of the file, up to here.
        var offset: Int64 = 0
    }

    private struct State {
        var script: RestoreScript
        var isStarted = false
        var rows = 0
        var made: Set<String> = []
    }

    func run() async throws -> DumpReport {
        guard dialect == .streams else { return try await runInParts() }
        do { return try await runWhole() } catch let failure as HranaFailure where failure.kind == .lost { return try await runInParts() }
    }

    private func next(_ state: inout State) throws -> Group? {
        var group = Group()
        if !state.isStarted { group.statements = removals.map { ($0, false) } }
        state.isStarted = true
        while group.bytes < Self.groupBytes, group.statements.count < Self.groupStatements, let statement = try state.script.next() {
            var texts = [statement.text], isRows = false
            switch statement.action {
            case .sequence(let table): texts = RestoreScript.sequence(statement.text, of: table)
            case .insertion(let table):
                isRows = true
                state.made.insert(table.folded)
            case .creation(let kind, let name): if kind == .table || kind == .view { state.made.insert(name.folded) }
            case .other: break
            }
            group.statements += texts.map { ($0, isRows) }
            group.bytes += statement.text.utf8.count
            (group.line, group.summary) = (statement.line, statement.summary)
        }
        group.offset = state.script.offset
        return group.statements.isEmpty ? nil : group
    }

    private func report(_ state: State, _ group: Group) {
        progress(DumpProgress(current: group.summary, completedObjects: state.made.count, totalObjects: contents.relations.union(contents.filled.map(\.folded)).count,
                              bytes: group.offset, totalBytes: input.size))
    }

    /// The server takes the transaction away from a client that has it for five seconds, if another one wants to write. It says so in each statement of the next
    /// request, and then nothing of the file was saved.
    private func failure(_ error: HranaError, _ change: (inout ServerError) -> Void = { _ in }) -> any Error {
        guard case .server(var failure) = server.error(error) else { return server.error(error) }
        change(&failure)
        return error.saysThatTheTransactionIsLost ? HranaFailure(kind: .lost, error: .server(failure)) : DBError.server(failure)
    }

    /// What the server says of a group, and its rows.
    private func check(_ answer: HranaResponse, _ group: Group, firstStep: Int) throws -> Int {
        if let error = answer.error ?? answer.stepErrors.lazy.compactMap(\.self).first {
            // Without its place in the file, nobody finds it.
            let index = (answer.stepErrors.firstIndex { $0 != nil } ?? 0) - firstStep
            let text = group.statements.indices.contains(index) ? String(group.statements[index].text.prefix(80)).printable(limit: 60) : ""
            let place = "Before line \(group.line + 1)\(text.isEmpty ? "" : ", in “\(text.prefix { $0 != "'" && $0 != "(" })…”")"
            throw failure(error) { $0.message = "\(place): \($0.message)" }
        }
        guard answer.steps.count >= firstStep + group.statements.count else { throw HranaServer.unreadable }
        var rows = 0
        for (index, statement) in group.statements.enumerated() {
            guard let step = answer.steps[firstStep + index] else { throw HranaFailure(kind: .lost, error: .connection("The server ended the transaction. Nothing was changed.")) }
            if statement.isRows { rows += step.affectedRows ?? 0 }
        }
        return rows
    }

    // MARK: In one transaction

    private func runWhole() async throws -> DumpReport {
        let stream = HranaStream(server)
        var state = State(script: try RestoreScript(input))
        do {
            let start = try await stream.pipeline([Self.withoutKeys, .execute("BEGIN IMMEDIATE")], timeout: Self.patience)
            if let error = start[1].error { throw failure(error) }
            while let group = try next(&state) {
                let steps = group.statements.enumerated().map { HranaStep($1.text, if: $0 == 0 ? .isInTransaction : .ok($0 - 1)) }
                state.rows += try check(try await stream.pipeline([.batch(steps)], timeout: Self.patience)[0], group, firstStep: 0)
                report(state, group)
            }
        } catch let failure as HranaFailure where failure.kind == .lost {
            // What is left of it must not be in the way of the next one.
            await stream.close()
            throw failure
        } catch {
            // Without a COMMIT, whatever arrived goes away.
            await stream.close()
            throw ((error as? HranaFailure)?.error ?? error.asDBError).adding("Nothing was changed.")
        }
        do {
            let end = try await stream.pipeline([.execute("COMMIT"), .close], timeout: Self.patience)
            if let error = end[0].error {
                await stream.close()
                let failure = failure(error)
                throw failure is HranaFailure ? failure : failure.asDBError.adding("Nothing was changed.")
            }
        } catch let failure as HranaFailure where failure.kind == .doubtful {
            throw DBError.outcomeUnknown("The connection was lost while the changes were saved. All of the file is in the database, or nothing of it.")
        }
        return DumpReport(objects: state.made.count, items: state.rows, bytes: input.size, warnings: state.script.warnings)
    }

    // MARK: In parts

    private func runInParts() async throws -> DumpReport {
        var state = State(script: try RestoreScript(input)), saved: (line: Int, offset: Int64)?
        func savedPart() -> String { saved.map { "What the file has until line \($0.line) is saved." } ?? "Nothing was changed." }
        while true {
            if Task.isCancelled {
                guard let saved else { throw DBError.cancelled }
                return DumpReport(objects: state.made.count, items: state.rows, bytes: saved.offset, warnings: ["The restore was stopped. \(savedPart())"])
            }
            do {
                guard let group = try next(&state) else { break }
                let last = group.statements.count
                let steps = [HranaStep("BEGIN IMMEDIATE")] + group.statements.enumerated().map { HranaStep($1.text, if: .ok($0)) }
                    + [HranaStep("COMMIT", if: .ok(last)), HranaStep("ROLLBACK", if: .not(.ok(last + 1)))]
                let requests = [Self.withoutKeys, .batch(steps)] + (dialect == .streams ? [HranaRequest.close] : [])
                let path = dialect == .streams ? "v3/pipeline" : "v2/pipeline"
                let answer = try await server.pipeline(requests, baton: nil, at: server.address, path: path, timeout: Self.patience).responses[1]
                state.rows += try check(answer, group, firstStep: 1)
                guard answer.steps.indices.contains(last + 1), answer.steps[last + 1] != nil else { throw HranaServer.unreadable }
                saved = (group.line, group.offset)
                report(state, group)
            } catch let failure as HranaFailure where failure.kind == .doubtful {
                throw DBError.outcomeUnknown("\(failure.error == .cancelled ? "The restore was stopped." : failure.error.localizedDescription) \(savedPart()) It is not known if the next part is too.")
            } catch {
                throw ((error as? HranaFailure)?.error ?? error.asDBError).adding(savedPart())
            }
        }
        return DumpReport(objects: state.made.count, items: state.rows, bytes: input.size, warnings: state.script.warnings)
    }
}
