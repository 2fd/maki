import DBCore
import DBLanguage
import Foundation

/// A statement that BigQuery tried without running it, and that may run.
struct CheckedStatement: Sendable {
    let text: String
    let trial: Trial
    /// Where it will run.
    let location: String
    /// Only of the statements whose names were looked up.
    let findings: CodeInspector.Findings?
}

/// Decides whether a statement may run, before it runs (BQ-2, BQ-4).
///
/// The app is one of two barriers for read-only sessions, and the token is the other. But a query can send data to other services without writing
/// anything, and no token stops that. So agents never run those, not even when they may write.
struct StatementGate: Sendable {
    let runner: JobRunner
    let purpose: SessionPurpose
    /// Of the connection, or of its default dataset.
    let location: String?

    private var isAgent: Bool { if case .agent = purpose { true } else { false } }
    /// What BigQuery uses for a statement that reads no data.
    private static let usualLocation = "US"

    /// - Parameter looksAtNames: also for the user, who is only told about what the statement reaches.
    func check(_ text: String, looksAtNames: Bool = false) async throws -> CheckedStatement {
        let code = CodeReading(text), isStrict = purpose.isReadOnly || isAgent
        guard !code.isLegacySQL else { throw DBError.unsupported("Legacy SQL is not available. Remove the line “#legacySQL” and write the statement in GoogleSQL.") }
        if isStrict {
            guard !code.isScript else { throw DBError.unsupported("Send one statement at a time: a script cannot be checked before it runs.") }
            guard !code.isAmbiguous else { throw DBError.unsupported("The statement has characters that BigQuery and this app could read in different ways. Write it again without them.") }
            if let effect = code.effects.first { throw DBError.unsupported("The statement was not run: it \(effect).") }
        }
        var place = location
        do {
            if purpose.isReadOnly {
                let first = try await findingRegion(&place) { try await runner.tryReading(text, location: $0) }
                if first.statementType != nil { try requireQuery(first) }
            }
            let trial = try await findingRegion(&place) { try await runner.tryRunning(text, location: $0) }
            if purpose.isReadOnly { try requireQuery(trial) } else if isAgent, trial.kind != .read, !trial.isChangeOfRows {
                throw DBError.unsupported("In BigQuery, agents can run queries and changes of rows. BigQuery calls this \(Self.name(trial)), so it was not run.")
            }
            let region = place ?? Self.usualLocation
            let findings = isStrict || looksAtNames ? try await CodeInspector(runner.service).inspect(code, trial, in: region, isThorough: !isStrict) : nil
            if isStrict, let concern = findings?.concerns.first { throw DBError.unsupported("The statement was not run. \(concern)") }
            return CheckedStatement(text: text, trial: trial, location: region, findings: findings)
        } catch let error as DBError {
            throw error.explained(for: text, runner.service.place, location: place, byteLimit: runner.byteLimit)
        }
    }

    /// Tries a statement in `place`, and leaves there the region where it has to run.
    ///
    /// The one of the default dataset comes first, because without a region BigQuery does not find what needs one, such as `INFORMATION_SCHEMA`.
    /// But a statement can name data of another region, and only BigQuery knows which. A region that the user wrote is an order.
    private func findingRegion(_ place: inout String?, _ attempt: (String?) async throws -> Trial) async throws -> Trial {
        do {
            let trial = try await attempt(place)
            place = place ?? trial.location
            return trial
        } catch let first as DBError where first.reason == ServiceFailure.Reason.notFound && place != nil && place == location && runner.service.place.location == nil {
            let trial: Trial
            // One that could not be done says nothing about the statement, and the first answer was only about the region.
            do { trial = try await attempt(nil) } catch let other as DBError where !other.isAboutTheStatement { throw other } catch { throw first }
            guard let found = trial.location else { throw first }
            place = found
            return trial
        }
    }

    private func requireQuery(_ trial: Trial) throws(DBError) {
        guard trial.kind == .read else { throw .unsupported("This session only reads, and BigQuery calls this \(Self.name(trial)), so it was not run.") }
    }

    private static func name(_ trial: Trial) -> String { trial.statementType.map { String($0.prefix(60)).replacing("_", with: " ") } ?? "nothing that this app knows" }
}

// MARK: For people

extension CheckedStatement {
    /// - Parameter byteLimit: of the connection.
    func estimate(payer: String, byteLimit: Int64) -> QueryEstimate {
        var estimate = QueryEstimate(scan: findings?.otherRegions.isEmpty == false ? .unknown : trial.scan, billingProject: payer, region: location, kind: trial.kind, statementType: trial.statementType)
        // A view that calls a model costs when somebody reads it, and not when it is made.
        let doubt: StatementWarning.Severity = trial.changesOnlyTheSchema ? .info : .caution
        var warnings = (findings?.concerns ?? []).map { StatementWarning(severity: doubt, message: $0) }
        func warn(_ severity: StatementWarning.Severity, _ message: String) { warnings.append(StatementWarning(severity: severity, message: message)) }

        if findings?.readsOutside == true { warn(doubt, "It reads data that is not in BigQuery, so nobody knows how much it costs.") }
        if !trial.isPriced { warn(doubt, "BigQuery cannot tell in advance everything that this reads and does.") } else if trial.hidesItsScan, findings?.readsOutside != true {
            warn(.caution, "BigQuery does not say how much this reads.")
        }
        switch trial.scan {
        case .atMost(let bytes) where trial.isPriced && findings?.readsOutside != true && findings?.concerns.isEmpty != false:
            let cost = OnDemandPrice.cost(of: bytes, tables: trial.tables.count)
            if OnDemandPrice.covers(location) { estimate.cost = cost } else {
                warn(.info, "This app does not know the price of \(location). In the United States it would be \(OnDemandPrice.text(cost)).")
            }
        case .atMost, .atLeast, .unknown: break
        }
        switch trial.scan {
        case .atMost(let bytes) where bytes > byteLimit, .atLeast(let bytes) where bytes > byteLimit:
            warn(.caution, "It can read more than the limit of this connection, which is \(ByteText.size(byteLimit)). BigQuery refuses it then.")
        case .atMost, .atLeast, .unknown: break
        }
        estimate.warnings = warnings
        return estimate
    }
}

extension QueryEstimate {
    /// `It reads 12 MB at most, about $0.02 at the on-demand price, billed to “acme”, in EU.`
    var summary: String {
        let amount = switch scan {
        case .atMost(let bytes): "It reads \(ByteText.size(bytes)) at most"
        case .atLeast(let bytes): "It reads \(ByteText.size(bytes)) or more"
        case .unknown: "BigQuery does not say how much it reads"
        }
        let price = cost.map { "\(OnDemandPrice.text($0)) at the on-demand price" } ?? "cost unknown"
        return "\(amount), \(price)" + (billingProject.map { ", billed to “\($0)”" } ?? "") + (region.map { ", in \($0)" } ?? "") + "."
    }
}
