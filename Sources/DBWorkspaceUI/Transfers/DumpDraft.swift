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
    let formats: [DumpFormat]
    let tools: ToolCheck

    var scope: Scope { didSet { problem = nil } }
    var chosen: Set<ObjectRef> { didSet { problem = nil } }
    var search = ""
    var content = DumpContent.structureAndData
    var format: DumpFormat { didSet { problem = nil } }
    /// Why it did not start.
    private(set) var problem: String?

    @ObservationIgnored private let context: WorkspaceContext
    @ObservationIgnored private let transfers: Transfers
    @ObservationIgnored private var choosing: Task<Void, Never>?

    init(objects: [ObjectRef], database: String, services: TransferServices, context: WorkspaceContext, transfers: Transfers) {
        self.database = database
        self.context = context
        self.transfers = transfers
        tools = ToolCheck(dumps: services.dumps)
        formats = DumpFormat.supported(by: context.connection.engine)
        format = formats.first ?? .sql
        chosen = Set(objects)
        scope = objects.isEmpty ? .database : .objects
        context.catalog.loadObjectsElsewhere()
    }

    var connection: ConnectionConfig { context.connection }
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

    func checkTools() { tools.start(for: formats, of: connection.using(database: database)) }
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
            guard !transfers.isWriting(to: url) else { return problem = "Another dump is writing “\(url.lastPathComponent)”. Choose another name." }
            transfers.dump(request, database: database, to: url)
        }
    }

    func stop() {
        choosing?.cancel()
        tools.stop()
    }

    /// `shop-2026-12-22.dump`, or `shop-orders-2026-12-22.dump` for one table.
    func suggestedName(for request: DumpRequest, on date: Date = .now) -> String {
        // A database of Redis only has a number, which says nothing by itself.
        let place = connection.engine == .redis ? "\(connection.name)-\(database)" : database
        let object = request.objects?.count == 1 ? request.objects?.first?.name : nil
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        let name = [place, object].compactMap(\.self).joined(separator: "-").replacing(/[\/:\\\s\p{Cc}\p{Cf}]+/, with: "-")
        // A name that starts with a dot is hidden, and macOS does not take one of more than 255 bytes.
        return "\(String(name.drop { $0 == "." }.prefix(60)))-\(day).\(request.format.fileExtension)"
    }
}
