import DBCore
import DBNet

/// Looks at everything that a statement reaches: the views that it reads, the functions that it calls, and what those reach in turn (BQ-4). A
/// `SELECT` can send data to other services through them, and neither its type nor the token that only reads stops it.
struct CodeInspector: Sendable {
    struct Findings: Sendable {
        /// Sentences, each one enough to refuse the statement.
        var concerns: [String] = []
        /// It reads data that is not in BigQuery, so nobody knows how much.
        var readsOutside = false
        /// Where it has data, apart from the region where it runs. Google does not say whether a trial counts what is copied from there.
        fileprivate(set) var otherRegions: Set<String> = []
    }

    private enum Item: Hashable, Sendable {
        case table(ObjectPath), routine(ObjectPath)
        /// Of tables that have no address of their own: `events_*`.
        case dataset(ObjectPath)

        var isDataset: Bool { if case .dataset = self { true } else { false } }
    }

    /// How sure it is that a name is a table or a function.
    private enum Certainty: Int, Sendable {
        /// It can be the name of a column.
        case low
        /// It is one, but maybe of another project.
        case high
        /// The text says its project too, or BigQuery itself said it.
        case written, full
    }

    private enum Answer: Sendable {
        case table(TableResource), routine(RoutineResource), region(String?)
        case missing
        case refused
        /// BigQuery could not say it now.
        case unanswered(DBError)
    }

    let service: BigQueryService
    /// More than these in a statement are to keep the app busy, or are too many to check.
    var limit = 200
    private static let parallel = 8

    init(_ service: BigQueryService) { self.service = service }

    /// - Parameters:
    ///   - region: Where the statement will run.
    ///   - isThorough: goes on after the first reason, to have all of them, and what BigQuery could not answer is one more.
    /// - Throws: what BigQuery could not answer, unless it is thorough.
    func inspect(_ statement: CodeReading, _ trial: Trial, in region: String, isThorough: Bool) async throws -> Findings {
        var findings = Findings()
        var seen: Set<Item> = [], pending: [Item: Certainty] = [:]
        func add(_ item: Item, _ certainty: Certainty) {
            guard !seen.contains(item), (pending[item]?.rawValue ?? -1) < certainty.rawValue else { return }
            pending[item] = certainty
        }
        func note(_ code: CodeReading, _ subject: String, in project: String?) {
            findings.concerns += code.effects.map { "\(subject) \($0)." }
            if code.isLegacySQL { findings.concerns.append("\(subject) uses legacy SQL.") }
            if code.isAmbiguous { findings.concerns.append("\(subject) has code that BigQuery and this app could read in different ways.") }
            func startsWithAlias(_ parts: [String]) -> Bool { code.aliases.contains(parts[0].lowercased()) }
            // An agent can make an alias on purpose, to pass a table for a column. Nobody writes a view for that.
            let trustsAliases = isThorough || project != nil
            if let parts = code.strangeNames.filter({ !trustsAliases || !startsWithAlias($0) }).min(by: { $0.lexicographicallyPrecedes($1) }) {
                let name = parts.joined(separator: ".").prefix(200)
                findings.concerns.append("\(subject) uses “\(name)”, which this app cannot check, because it has other parts than a project, a dataset and a name."
                    + (startsWithAlias(parts) ? " If it is a column, write UNNEST(\(name))." : ""))
            }
            for parts in code.tables {
                let certainty: Certainty = parts.count == 1 || startsWithAlias(parts) ? .low : parts.count == 3 ? .written : .high
                for path in paths(parts, in: project) where !path.isSystem { add(.table(path), certainty) }
            }
            for parts in code.routines {
                for path in paths(parts, in: project) { add(.routine(path), parts.count == 1 ? .low : .high) }
            }
        }
        /// Where the organization allows it, BigQuery does not refuse such a statement: it copies the data first, and no limit covers what that costs.
        func compare(_ place: String?, _ name: String) {
            guard let place, place.lowercased() != region.lowercased(), findings.otherRegions.insert(place.lowercased()).inserted else { return }
            findings.concerns.append("\(name) is in \(place) and the statement would run in \(region), so BigQuery could copy the data to that region and charge for it.")
        }

        for table in trial.tables where !table.isSystem {
            add(table.name.hasSuffix("*") ? .dataset(ObjectPath(project: table.project, dataset: table.dataset, name: "*")) : .table(table), .full)
        }
        for routine in trial.routines { add(.routine(routine), .full) }
        note(statement, "The statement", in: nil)
        // One is enough to say that nobody knows what the statement costs, and the next questions would most likely fail too.
        var isUnanswered = false
        while !pending.isEmpty, isThorough || findings.concerns.isEmpty, !isUnanswered {
            let items = pending
            guard seen.count + items.count <= limit else {
                findings.concerns.append("The statement uses more than \(limit) tables, views and functions, which are too many to check.")
                break
            }
            seen.formUnion(items.keys)
            pending = [:]
            for (item, answer) in try await look(at: Array(items.keys), keepsFailures: isThorough) {
                let name = switch item { case .table(let path), .routine(let path), .dataset(let path): "“\(path)”" }
                switch answer {
                case .region(let place): compare(place, name)
                // Only its region was asked, and BigQuery said already that its tables are there.
                case .missing where item.isDataset, .refused where item.isDataset: break
                case .missing: if items[item] == .full { findings.concerns.append("\(name) could not be checked, because BigQuery does not find it.") }
                case .refused: if items[item] != .low { findings.concerns.append("\(name) could not be checked, because this account cannot read its definition.") }
                case .unanswered(let error):
                    guard !isUnanswered else { break }
                    isUnanswered = true
                    findings.concerns.append("\(name) could not be checked, because BigQuery did not answer: \(error.localizedDescription.prefix(300))")
                case .table(let table):
                    if items[item] == .written || items[item] == .full { compare(table.location, name) }
                    if table.isExternal { findings.readsOutside = true }
                    guard table.isView else { break }
                    guard let query = table.query else { findings.concerns.append("The view \(name) could not be checked, because this account cannot read its query."); break }
                    if table.isLegacyView { findings.concerns.append("The view \(name) uses legacy SQL.") } else {
                        note(CodeReading(query), "The view \(name)", in: table.path.project)
                    }
                case .routine(let routine):
                    if let concern = Self.concern(about: routine, name) { findings.concerns.append(concern) } else if routine.language == "SQL" {
                        note(CodeReading(routine.body ?? ""), "The function \(name)", in: routine.path.project)
                    }
                }
            }
        }
        return findings
    }

    private static func concern(about routine: RoutineResource, _ name: String) -> String? {
        if routine.isRemote { return "\(name) is a remote function: it sends data to another service." }
        if routine.isSpark || routine.type == "PROCEDURE" { return "\(name) is a procedure, which this app does not check." }
        switch routine.language {
        case "SQL": return routine.body?.isEmpty == false ? nil : "\(name) could not be checked, because this account cannot read its code."
        // It runs without network.
        case "JAVASCRIPT": return nil
        case "PYTHON": return "\(name) runs Python, which can use other services."
        default: return "\(name) is written in \(routine.language.prefix(30)), which this app does not check."
        }
    }

    // MARK: Names

    /// Where a name can be. One without a project is of the project of the view or function that has it, and in a statement, of the one that pays,
    /// or of the one of the default dataset.
    private func paths(_ parts: [String], in project: String?) -> [ObjectPath] {
        let place = service.place
        switch parts.count {
        case 3: return [ObjectPath(project: parts[0], dataset: parts[1], name: parts[2])]
        case 2: return Set([project, place.payingProject, place.project].compactMap(\.self)).map { ObjectPath(project: $0, dataset: parts[0], name: parts[1]) }
        // Only a statement has a default dataset.
        case 1 where project == nil: return place.dataset.map { [ObjectPath(project: place.project, dataset: $0, name: parts[0])] } ?? []
        default: return []
        }
    }

    // MARK: Asking

    private func look(at items: [Item], keepsFailures: Bool) async throws -> [(Item, Answer)] {
        func answer(_ item: Item) async throws -> (Item, Answer) {
            do { return (item, try await look(at: item)) } catch let error as DBError where keepsFailures && error != .cancelled {
                try Task.checkCancellation()
                return (item, .unanswered(error))
            }
        }
        return try await withThrowingTaskGroup(of: (Item, Answer).self) { group in
            var rest = items[...], answers: [(Item, Answer)] = []
            for item in rest.prefix(Self.parallel) { group.addTask { try await answer(item) } }
            rest = rest.dropFirst(Self.parallel)
            while let found = try await group.next() {
                answers.append(found)
                if case .unanswered = found.1 { rest = [] }
                if let item = rest.popFirst() { group.addTask { try await answer(item) } }
            }
            return answers
        }
    }

    private func look(at item: Item) async throws -> Answer {
        do {
            switch item {
            case .table(let path): return .table(try await service.table(path))
            case .routine(let path): return .routine(try await service.get(path.routineAddress) { RoutineResource($0, path) })
            case .dataset(let path): return .region(try await service.get(["projects", path.project, "datasets", path.dataset]) { $0.text("location") })
            }
        } catch DBError.server(let error) {
            switch error.code {
            // A name that cannot be one is not one, and BigQuery answers `invalid`.
            case ServiceFailure.Reason.notFound, "invalid": return .missing
            case "accessDenied": return .refused
            default: throw DBError.server(error)
            }
        } catch DBError.unsupported {
            return .missing
        }
    }
}

extension BigQueryService {
    /// - Parameter withSize: also counts its rows, which takes longer.
    func table(_ path: ObjectPath, withSize: Bool = false) async throws -> TableResource {
        try await get(path.tableAddress, ["view": withSize ? "STORAGE_STATS" : "BASIC"]) { try TableResource($0, path) }
    }
}
