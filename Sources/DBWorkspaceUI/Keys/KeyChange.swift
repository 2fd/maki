import DBCore
import DBStore
import Foundation
import Observation

/// One change to a key, from the question to its result (KV-2, KV-3). Changes to keys do not wait to be saved together, so each one
/// asks first and names the key.
@MainActor @Observable
final class KeyChange: Identifiable {
    enum Kind: Equatable {
        case value(new: String, old: DBValue)
        case field(name: DBValue, old: DBValue)
        case newField
        case deleteField(name: DBValue)
        case expiration
        case rename
        case delete
    }

    enum Phase: Equatable {
        case asking, saving
        case failed(Failure)
    }

    enum Unit: Int, CaseIterable {
        case seconds = 1, minutes = 60, hours = 3_600, days = 86_400
    }

    let kind: Kind
    let key: LoadedKey
    let connection: ConnectionConfig
    let database: String?
    private(set) var phase = Phase.asking

    /// The new name of the key or of the field.
    var name = ""
    var fieldValue = ""
    var expires = true
    var amount = ""
    var unit = Unit.minutes

    @ObservationIgnored private let context: WorkspaceContext
    @ObservationIgnored private let flags: String
    @ObservationIgnored private let onSaved: @MainActor () -> Void
    @ObservationIgnored private var work: Task<Void, Never>?

    /// - Parameters:
    ///   - flags: of a Memcached item, for the history.
    ///   - onSaved: runs before the window learns about the change.
    init(_ kind: Kind, key: LoadedKey, flags: String = "0", context: WorkspaceContext, onSaved: @escaping @MainActor () -> Void = {}) {
        self.kind = kind
        self.key = key
        self.flags = flags
        self.context = context
        self.onSaved = onSaved
        connection = context.connection
        database = context.link.database
        switch kind {
        // A name with bytes that are not text cannot be edited as one.
        case .rename: name = String(validating: key.id, as: UTF8.self) ?? ""
        case .field(_, let old): fieldValue = old.displayText ?? ""
        case .expiration: fillExpiration()
        case .value, .newField, .deleteField, .delete: break
        }
    }

    /// The largest unit that says the same.
    private func fillExpiration() {
        guard let left = key.expiry.remaining(at: .now) else {
            expires = key.expiry != .never || connection.engine == .memcached
            (amount, unit) = ("1", .hours)
            return
        }
        let seconds = max(Int((left / .seconds(1)).rounded(.up)), 1)
        unit = Unit.allCases.last { seconds % $0.rawValue == 0 } ?? .seconds
        amount = String(seconds / unit.rawValue)
    }

    // MARK: What it does

    /// What the safe mode asks for (QRY-5). It may have changed since the sheet opened.
    var gate: SafeModeGate { .decision(for: StatementAssessment(kind: .write, statementCount: 1), mode: context.connection.safeMode) }

    /// Data is lost, so one Return too many must not do it.
    var isDestructive: Bool {
        switch kind {
        case .delete, .deleteField: true
        case .value, .field, .newField, .expiration, .rename: false
        }
    }

    /// The change to send. Throws what is wrong with the fields of the sheet.
    func mutation() throws(Failure) -> KeyMutation {
        switch kind {
        case .value(let new, _): return .setString(key: key.id, value: Data(new.utf8))
        case .field(let field, _): return .setHashField(key: key.id, field: try bytes(of: field), value: Data(fieldValue.utf8))
        case .newField:
            guard !name.isEmpty else { throw Failure("Type the name of the field.") }
            return .setHashField(key: key.id, field: Data(name.utf8), value: Data(fieldValue.utf8))
        case .deleteField(let field): return .deleteHashField(key: key.id, field: try bytes(of: field))
        case .expiration: return .setTTL(key: key.id, ttl: expires ? .seconds(try seconds()) : nil)
        case .rename:
            guard !name.isEmpty else { throw Failure("Type the new name.") }
            guard Data(name.utf8) != key.id else { throw Failure("This is already its name.") }
            return .rename(key: key.id, to: Data(name.utf8))
        case .delete: return .delete(keys: [key.id])
        }
    }

    private func bytes(of field: DBValue) throws(Failure) -> Data {
        guard let data = field.keyBytes else { throw Failure("This field cannot be changed here.") }
        return data
    }

    private func seconds() throws(Failure) -> Int {
        let text = amount.trimmingCharacters(in: .whitespaces)
        guard let number = Int(text), number > 0 else { throw Failure("Type a whole number greater than 0.") }
        let (seconds, isOverflow) = number.multipliedReportingOverflow(by: unit.rawValue)
        guard !isOverflow, seconds <= 100 * 366 * 86_400 else { throw Failure("Choose less than 100 years.") }
        return seconds
    }

    /// Why it cannot be saved as it is written. The first time that a field is empty is not a mistake yet.
    var problem: String? {
        do {
            _ = try mutation()
            return nil
        } catch {
            return (kind == .expiration ? amount : name).isEmpty || error.message == "This is already its name." ? nil : error.message
        }
    }

    var canSubmit: Bool {
        if case .refused = gate { return false }
        guard (try? mutation()) != nil else { return false }
        return switch phase {
        case .asking: true
        case .saving: false
        // Nobody knows whether it happened, so repeating it is not safe.
        case .failed(let failure): !failure.isOutcomeUnknown
        }
    }

    // MARK: Running

    func submit() {
        guard canSubmit, let mutation = try? mutation() else { return }
        phase = .saving
        let place = SessionLink.Scope.database(database)
        work = Task {
            do {
                try await context.link.readKeys(in: place) { [kind] in try await Self.check(kind, before: mutation, in: $0) }
                guard !Task.isCancelled else { return phase = .asking }
            } catch {
                // Nothing was sent, so it is not part of the history.
                return phase = Task.isCancelled ? .asking : .failed(Failure(error))
            }
            await run(mutation, in: place)
        }
    }

    private func run(_ mutation: KeyMutation, in place: SessionLink.Scope) async {
        let start = ContinuousClock.now
        do {
            try await context.link.writeKeys(in: place, mutation)
            record(mutation, .succeeded, since: start)
            context.keyChange = nil
            onSaved()
            context.host?.keyChanged(mutation)
        } catch DBError.cancelled {
            var failure = Failure("The change was stopped, and it may have been saved or not. Refresh the key to know.")
            failure.isOutcomeUnknown = true
            phase = .failed(failure)
            record(mutation, .cancelled, since: start)
        } catch {
            let failure = Failure(error)
            phase = .failed(failure)
            record(mutation, failure.isOutcomeUnknown ? .outcomeUnknown : .failed, since: start, error: error)
        }
    }

    /// The server replaces whatever it has, so this makes sure that it is still what the user saw.
    @concurrent
    private static func check(_ kind: Kind, before mutation: KeyMutation, in session: any KeyValueSession) async throws {
        switch kind {
        case .value, .field, .newField: break
        case .deleteField, .expiration, .rename, .delete: return
        }
        guard let current = try await session.readKey(mutation.key, limit: 1) else {
            throw DBError.conflict("The key no longer exists: it expired or was deleted. Nothing was saved.")
        }
        switch (kind, mutation) {
        case (.value(_, let old), _):
            guard current.content.rows.first?.first == old else { throw DBError.conflict("The value changed on the server since it was read. Nothing was saved.") }
        case (.field(_, let old), .setHashField(let key, let field, _)):
            guard try await value(of: field, in: key, session) == old.keyBytes else { throw DBError.conflict("The field changed on the server since it was read. Nothing was saved.") }
        case (.newField, .setHashField(let key, let field, _)):
            guard try await value(of: field, in: key, session) == nil else { throw DBError.conflict("The hash already has a field with that name. Nothing was saved.") }
        default: break
        }
    }

    /// Only this field: a hash can have millions of them. `nil` if it is not there.
    private nonisolated static func value(of field: Data, in key: Data, _ session: any KeyValueSession) async throws -> Data? {
        let reply = try await session.execute(ConsoleText.line(Data("HGET".utf8), key, field), options: ExecuteOptions(rowLimit: 1)).first
        guard let cell = reply?.rows.first?.first, !cell.isNull else { return nil }
        guard let value = cell.keyBytes else { throw DBError.unsupported("The current value of the field could not be read, so nothing was saved.") }
        return value
    }

    private func record(_ mutation: KeyMutation, _ status: HistoryStatus, since start: ContinuousClock.Instant, error: (any Error)? = nil) {
        context.record(mutation.command(engine: connection.engine, flags: flags), status: status, database: database, duration: .now - start, error: error)
    }

    /// Stops the change on its way, or closes the sheet.
    func cancel() { if phase == .saving { work?.cancel() } else { context.keyChange = nil } }
}
