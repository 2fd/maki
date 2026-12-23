import DBCore
import DBDesign
import Foundation
import Observation
import UniformTypeIdentifiers

/// What the user chooses before a dump (DMP-1, DMP-2).
@MainActor @Observable
final class DumpDraft: Identifiable {
    enum Scope: Hashable { case database, objects }

    nonisolated let id = UUID()
    let database: String
    let tools: ToolCheck

    var scope: Scope { didSet { problem = nil } }
    var chosen: Set<ObjectRef> { didSet { problem = nil } }
    var search = ""
    var content = DumpContent.structureAndData
    private var chosenFormat: DumpFormat { didSet { problem = nil } }
    /// Why it did not start.
    private(set) var problem: String?

    @ObservationIgnored private let supported: [DumpFormat]
    @ObservationIgnored private let context: WorkspaceContext
    @ObservationIgnored private let transfers: Transfers
    @ObservationIgnored private var choosing: Task<Void, Never>?

    init(objects: [ObjectRef], database: String, services: TransferServices, context: WorkspaceContext, transfers: Transfers) {
        self.database = database
        self.context = context
        self.transfers = transfers
        tools = ToolCheck(dumps: services.dumps)
        supported = context.connection.dumpFormats
        chosenFormat = supported.first ?? .sql
        chosen = Set(objects)
        scope = objects.isEmpty ? .database : .objects
        context.catalog.loadObjectsElsewhere()
    }

    var connection: ConnectionConfig { context.connection }

    /// The ones that can have what the user chose: a database file always has the structure of its tables.
    var formats: [DumpFormat] { content == .dataOnly ? supported.filter { $0 != .sqliteDatabase } : supported }
    var format: DumpFormat {
        get { isFormatReplaced ? .sql : chosenFormat }
        set { chosenFormat = newValue }
    }
    private var isFormatReplaced: Bool { content == .dataOnly && chosenFormat == .sqliteDatabase }

    /// What such a copy cannot promise, before it is made (DMP-14). The result says it if it happened.
    var knownLimit: String? {
        switch connection.serviceKind {
        case .d1: "D1 has no snapshots. If the database does not fit in one request, the copy can mix rows from different moments. It charges for every row that it reads."
        case .turso: "If Turso does not keep one transaction open for the whole copy, some rows can be newer than others. It charges for every row that it reads."
        case .sqlite where isFormatReplaced: "A database file always has the structure of its tables, so the data alone goes to SQL."
        case .sqlite where format == .sqliteDatabase: "If the file has full-text search tables, the copy can keep text that was deleted."
        case .postgres, .mysql, .sqlite, .bigquery, .redis, .memcached, .mongodb: nil
        }
    }

    /// Redis has nothing smaller than the database, and its keys have no structure.
    var hasParts: Bool { !connection.engine.isKeyValue }

    // MARK: Objects

    /// The ones of the schema of the window first.
    var objects: [ObjectInfo] { (context.catalog.objects.value ?? []) + context.catalog.objectsElsewhere }
    var listFailure: Failure? { context.catalog.objects.failure }
    var isLoadingObjects: Bool { context.catalog.objects.isLoading || context.catalog.isLoadingElsewhere }

    var found: [ObjectInfo] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? objects : FuzzyMatcher.rank(objects, query: query) { $0.ref.name }.map(\.item)
    }

    /// The name of the schema only when it is not the one of the window.
    func title(of object: ObjectRef) -> String { object.schema == context.catalog.schema ? object.name : object.qualifiedName }

    func choose(_ object: ObjectRef, _ isChosen: Bool) { if isChosen { chosen.insert(object) } else { chosen.remove(object) } }

    // MARK: Start

    func checkTools() { tools.start(for: supported, of: connection.forDump(of: database)) }
    var toolProblem: String? { tools.problem(with: format) }

    var request: DumpRequest {
        // In the order of the list, so that the same choice always gives the same request.
        let known = objects.map(\.ref).filter(chosen.contains)
        let others = chosen.subtracting(known).sorted { $0.id < $1.id }
        return DumpRequest(format: format, objects: scope == .objects && hasParts ? known + others : nil, content: hasParts ? content : .structureAndData)
    }

    /// Asks for the file, and starts.
    func save() {
        guard choosing == nil, toolProblem == nil else { return }
        guard scope == .database || !hasParts || !chosen.isEmpty else {
            problem = "Choose at least one \(connection.engine.objectNoun.singular.lowercased())."
            return
        }
        problem = nil
        let request = request
        choosing = Task {
            defer { choosing = nil }
            let type = UTType(filenameExtension: request.format.fileExtension) ?? .data
            guard let url = await context.services.saveLocation.chooseLocation(suggestedName: suggestedName(for: request), type: type), !Task.isCancelled else { return }
            // The answer about the tools can arrive while the panel is open, and it is already on screen.
            guard toolProblem == nil else { return }
            guard !isDatabase(url) else { return problem = "“\(url.lastPathComponent)” is the database itself. Choose another name." }
            guard !transfers.isWriting(to: url) else { return problem = "Another dump is writing “\(url.lastPathComponent)”. Choose another name." }
            transfers.dump(request, database: database, to: url)
        }
    }

    /// The dump would take the place of the file that this connection and other apps use (LITE-3).
    private func isDatabase(_ url: URL) -> Bool {
        guard case .file(let file) = connection.endpoint else { return false }
        var database = stat(), chosen = stat()
        guard stat(file.path, &database) == 0, stat(url.path(percentEncoded: false), &chosen) == 0 else { return false }
        return (database.st_dev, database.st_ino) == (chosen.st_dev, chosen.st_ino)
    }

    func stop() {
        choosing?.cancel()
        tools.stop()
    }

    /// `shop-2026-12-22.dump`, or `shop-orders-2026-12-22.dump` for one table.
    func suggestedName(for request: DumpRequest, on date: Date = .now) -> String {
        // A database of Redis only has a number, which says nothing by itself.
        let label = connection.databaseLabel(database), isDatabaseFile = ["db", "sqlite", "sqlite3"].contains((label as NSString).pathExtension.lowercased())
        let place = connection.engine == .redis ? "\(connection.name)-\(database)" : connection.isFile && isDatabaseFile ? (label as NSString).deletingPathExtension : label
        let object = request.objects?.count == 1 ? request.objects?.first?.name : nil
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let name = [place, object].compactMap(\.self).joined(separator: "-").replacing(/[\/:\\\s\p{Cc}\p{Cf}]+/, with: "-")
        // A name that starts with a dot is hidden, and macOS does not take one of more than 255 bytes.
        return "\(String(name.drop { $0 == "." }.prefix(60)))-\(day).\(request.format.fileExtension)"
    }
}
