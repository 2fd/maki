import DBAgent
import DBCore
import DBDesign
import DBLanguage
import Foundation

/// Everything the panel says about a request, derived from it once (APR-2, APR-4).
struct ApprovalContent: Sendable {
    enum Subject: Sendable, Hashable {
        case statement(String)
        case objectList
        /// The name, with hidden characters spelled out.
        case object(String)
        case transfer(TransferContent)
    }

    /// It names the action that the user approves, and not the ones that the connection has for other requests.
    enum Access: Sendable, Hashable {
        /// Nothing else can happen, whatever the statement hides.
        case onlyReads
        case action(AgentAction)

        var title: String {
            switch self {
            case .onlyReads: "Read-only"
            case .action(let action): action.displayName
            }
        }
    }

    struct Effect: Sendable, Hashable {
        let title: String
        let tone: Tone
    }

    let requester: Requester
    let subject: Subject
    let connectionName: String
    /// What the requester typed to choose the connection. Two connections can have the same name, but not the same alias.
    let connectionAlias: String
    let kind: ServiceKind
    var engine: Engine { kind.engine }
    let environment: ConnectionEnvironment
    /// What the session of this request can do.
    let access: Access
    /// The connection lets agents change data without asking.
    let isDangerous: Bool
    /// With hidden characters spelled out. For a service that is one database, how the user knows it: the name of a file, for example.
    let database: String?
    /// The requester asked for another database than the one of the connection.
    let isOtherDatabase: Bool
    let rowLimit: Int
    let cost: CostContent?
    let guarantee: ReadOnlyGuarantee?
    /// `nil` when there is nothing to say (TX-3).
    let transaction: TransactionContent?
    /// What it does besides reading.
    let effect: Effect?
    /// The worst first.
    let warnings: [StatementWarning]
    let reason: String?
    /// Of the statement, which is shown without them (RO-9).
    let comments: String?
    /// What the user can choose. With only one there is nothing to choose.
    let durations: [ApprovalDuration]
    /// See `ApprovalRequest.levels`.
    let levels: [AgentAction]
    /// What the connection says about each action, whatever the user approved before.
    let permissions: AgentAccess
    /// Who an approval for a while is for.
    private let anchor: PeerAnchor?

    init(_ request: ApprovalRequest) {
        requester = Requester(request.peer)
        switch request.operation {
        case .query(let statement): subject = .statement(statement)
        case .schema(let object): subject = object.map { .object(HiddenCharacters.reveal($0).text) } ?? .objectList
        case .dump(let dump, let path): subject = .transfer(TransferContent(dump: dump, path: path, engine: request.connection.engine))
        case .restore(let source, let options): subject = .transfer(TransferContent(restore: source, options: options, engine: request.connection.engine))
        }
        connectionName = request.connection.name
        connectionAlias = request.connection.alias
        kind = request.connection.serviceKind
        environment = request.connection.environment
        // A dump has no session of its own to talk about, and only this app reads with it.
        access = request.isReadOnlySession || request.operation.isDump ? .onlyReads : .action(request.assessment.action)
        isDangerous = request.connection.agentAccess.isDangerous
        // Nobody can choose another one there. Memcached has none at all.
        let hasOnlyOne = request.connection.service != nil
        database = hasOnlyOne ? request.connection.placeName.revealedName : request.database.map { HiddenCharacters.reveal($0).text }
        isOtherDatabase = !hasOnlyOne && request.database != request.connection.database
        rowLimit = request.rowLimit
        cost = CostContent(request)
        guarantee = request.guarantee
        transaction = request.transaction.map(TransactionContent.init)
        effect = Self.effect(of: request)
        let transfer: TransferContent? = if case .transfer(let transfer) = subject { transfer } else { nil }
        warnings = Self.warnings(of: request, transfer: transfer)
        reason = request.reason
        comments = request.comments
        durations = request.durations
        levels = request.levels
        permissions = request.connection.agentAccess
        anchor = request.peer.anchor
    }

    /// Cut, because a process can call itself a whole sentence.
    private var anchorName: String { anchor.map { Requester.short($0.name) } ?? requester.shortName }


    /// What more than once means, in the help of the menu.
    func explanation(of duration: ApprovalDuration, upTo level: AgentAction) -> String? {
        guard duration != .once, let anchor else { return nil }
        let who = anchor.isTerminal ? "every command in this terminal" : "\(anchorName), and what it runs,", end = anchor.isTerminal ? "it closes" : "it quits"
        let what = "Lets \(who) \(level.verbs) data in \(database.map { "“\(engine.databaseTitle($0))” of " } ?? "")“\(connectionName)” without asking you"
        let time = duration.limit.map { "for \($0.formatted(.units(allowed: [.hours, .minutes], width: .wide).locale(Locale(identifier: "en_US")))), or until \(end)" } ?? "until \(end)"
        return "\(what) \(time)."
    }

    /// Completes “claude wants to …”. For a dump or a restore, the name of the connection follows it.
    var action: String {
        switch subject {
        case .statement: "run a query"
        case .objectList, .object: "read the schema"
        case .transfer(let transfer): transfer.direction == .dump ? "dump" : "restore into"
        }
    }

    private func action(on connection: String) -> String {
        switch subject {
        case .statement: "\(action) on \(connection)"
        case .objectList, .object: "\(action) of \(connection)"
        case .transfer: "\(action) \(connection)"
        }
    }

    /// Completes “Touch ID to …”.
    var approvalAction: String {
        switch subject {
        case .statement: "run"
        case .objectList, .object: "allow"
        case .transfer(let transfer): transfer.direction == .dump ? "dump" : "restore"
        }
    }

    /// Completes “Maki is trying to …” in the dialogs of macOS. The words of the requester go last, where they cannot hide the rest.
    var authenticationReason: String { "\(action(on: "“\(connectionName)” (\(connectionAlias))")) for \(requester.shortName)" }

    /// The service and the database.
    var place: String {
        [kind.displayName, database.map(engine.databaseTitle)].compactMap(\.self).joined(separator: " · ")
    }

    /// `CostContent` is for the services that say how much before it runs. A dump reads every row.
    private var isChargedByRows: Bool {
        guard kind.chargesForReading, cost == nil else { return false }
        return switch subject {
        case .statement: true
        case .objectList, .object: false
        case .transfer(let transfer): transfer.direction == .dump
        }
    }

    /// Who stops changes (D14), before the sentence that says how, or why nobody knows more. The first one is only for what a session checked.
    var guaranteeTitle: String? {
        switch guarantee {
        case .server: "Read-only is enforced by \(kind.displayName)"
        case .app: "Read-only is enforced only by this app"
        case .nothingRuns: "This session would run nothing"
        case nil: nil
        }
    }

    var placeDetail: String? {
        var parts: [String] = []
        if isOtherDatabase { parts.append("Not its default database") }
        // It says nothing about how many rows a statement changes.
        if case .statement = subject { parts.append("Returns up to \(rowLimit.formatted()) rows") }
        if isChargedByRows { parts.append("Charged by rows read") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What VoiceOver says when the panel opens.
    var announcement: String {
        var parts = ["\(requester.shortName) wants to \(action(on: connectionName)), alias \(connectionAlias).", "\(environment.displayName), \(access.title)."]
        if case .transfer(let transfer) = subject { parts.append("The file is \(transfer.shortPath).") }
        if let cost { parts.append(cost.spoken) }
        if let transaction { parts.append("\(transaction.title).") }
        if let effect { parts.append("\(effect.title).") }
        parts += warnings.prefix(3).map(\.message)
        return parts.joined(separator: " ")
    }

    private static func effect(of request: ApprovalRequest) -> Effect? {
        let assessment = request.assessment
        // It only reads, but the data does not stay here.
        if case .dump = request.operation, assessment.kind == .read, !assessment.isDestructive { return Effect(title: "The requester will be able to read everything in this file", tone: .warning) }
        if assessment.isDestructive { return Effect(title: "Can destroy data", tone: .danger) }
        return switch assessment.kind {
        case .read: nil
        case .write: Effect(title: "Writes data", tone: .warning)
        case .schemaChange: Effect(title: "Changes the schema", tone: .warning)
        // They have little in common: maintenance, settings, permissions, other sessions. So a single one says what it is.
        case .administration: Effect(title: onlyWarning(of: assessment) ?? "Changes the server or the session", tone: .warning)
        case .unknown: Effect(title: "Unknown effect", tone: .danger)
        }
    }

    private static func onlyWarning(of assessment: StatementAssessment) -> String? {
        let warnings = assessment.warnings.filter { $0.severity != .info }
        return warnings.count == 1 ? titled(warnings[0].message) : nil
    }

    /// A title has no period at the end.
    private static func titled(_ message: String) -> String { (message.hasSuffix(".") ? String(message.dropLast()) : message).revealedName }

    /// A warning that says the same as the title over it. Deleting is not only writing, and a warning for a kind of which there is a worse one is news.
    private static func isRestated(_ message: String, by assessment: StatementAssessment) -> Bool {
        guard !assessment.isDestructive else { return false }
        return switch assessment.kind {
        case .write: ["Updates rows.", "Inserts rows.", "Inserts or updates rows.", "Updates documents.", "Inserts documents.", "Writes documents.", "Writes a value."].contains(message) || message.hasSuffix(" can write data.")
        case .schemaChange: ["Creates database objects.", "Changes database objects.", "Renames database objects."].contains(message)
        case .administration: titled(message) == onlyWarning(of: assessment)
        case .read, .unknown: false
        }
    }

    /// What `DBAgent` says about every dump or restore, and the panel says with other words. Any other text of it is shown.
    static let restatedWarnings = Set(["the structure, without the data", "all the data of the database", "all the data of these objects"].map {
        "The file will have \($0). Whoever asked for it can read it."
    } + ["Runs everything in the file, not only what \(AppIdentity.appName) can list."])

    /// Some of them quote the file of a restore, or what a service says.
    private static func readable(_ warnings: [StatementWarning]) -> [StatementWarning] {
        warnings.map { StatementWarning(severity: $0.severity, message: $0.message.revealedName) }
    }

    /// Only what no badge says: production and the lack of a transaction are in red over the statement, and a warning that is always there is not read.
    private static func warnings(of request: ApprovalRequest, transfer: TransferContent?) -> [StatementWarning] {
        let assessment = request.assessment
        var warnings = readable(assessment.warnings)
        switch request.operation {
        case .query, .schema: warnings.removeAll { isRestated($0.message, by: assessment) }
        case .dump: warnings.removeAll { restatedWarnings.contains($0.message) }
        case .restore:
            // What it deletes or replaces is only a part of this, so on a small screen this is what has to be in view.
            let limit = transfer?.objects.isEmpty == false ? ", not only what is listed here" : ""
            warnings = [.init(severity: assessment.isDestructive ? .danger : .caution, message: "Runs everything in this file\(limit).")] + warnings.filter { !restatedWarnings.contains($0.message) }
        }
        if transfer?.hasHiddenCharacters == true { warnings.insert(.init(severity: .caution, message: "Hidden characters in names are shown as codes, such as ⟨U+202E⟩."), at: 0) }
        if assessment.kind == .unknown, assessment.warnings.allSatisfy({ $0.severity == .info }) {
            warnings.append(.init(severity: .danger, message: "\(AppIdentity.appName) can’t tell what this statement does."))
        }
        let order: [StatementWarning.Severity] = [.danger, .caution, .info]
        return order.flatMap { severity in warnings.filter { $0.severity == severity } }
    }
}
