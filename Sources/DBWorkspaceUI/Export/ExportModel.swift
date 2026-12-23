import DBCore
import struct DBCore.SortOrder
import DBDesign
import Foundation
import Observation
import UniformTypeIdentifiers

/// Exports rows of a table, or the result of a query, to a file (DAT-6).
@MainActor @Observable
final class ExportModel: Identifiable {
    enum Format: Hashable, CaseIterable {
        case csv, json, sql

        var title: String { self == .csv ? "CSV" : self == .json ? "JSON" : "SQL" }
        var type: UTType { self == .csv ? .commaSeparatedText : self == .json ? .json : UTType("org.iso.sql") ?? .plainText }
        var fileExtension: String { self == .csv ? "csv" : self == .json ? "json" : "sql" }
    }

    enum Scope: Hashable { case all, page, selection }

    enum Phase: Equatable {
        case choosing
        case running(rows: Int)
        case finished(URL, rows: Int, Shortfall?)
        case failed(Failure)
    }

    /// Why there are rows that are not in the file.
    enum Shortfall: Equatable {
        /// Without a key, only one request can be trusted, and the server or the app cut it.
        case noKey
        /// The server cut the rows on screen, and those were the ones to export.
        case cutPage
    }

    var format = Format.csv
    var scope: Scope
    var includesHeader = true
    var protectsFormulas = false
    private(set) var phase = Phase.choosing
    /// What the server said about the rows, such as the fields that have no column.
    private(set) var notices: [String] = []

    /// What is exported, for the title and the name of the file.
    let name: String
    /// The table for `INSERT`.
    let table: ObjectRef
    /// The rows on screen.
    let page: ResultSet
    let selection: ResultSet
    let total: TableTabModel.Total
    let isFiltered: Bool
    let hasUnsavedChanges: Bool
    let formats: [Format]
    /// Reading all the rows costs money, also the ones that are on screen already.
    let costNote: String?

    /// How to read the rest of a table. A query result only has the rows on screen.
    @ObservationIgnored private let request: BrowseRequest?
    @ObservationIgnored private let key: [String]
    @ObservationIgnored private let database: String?
    @ObservationIgnored private let context: WorkspaceContext
    @ObservationIgnored private let onClose: @MainActor () -> Void
    @ObservationIgnored private var work: Task<Void, Never>?

    /// Rows for each request to the server.
    static let chunkSize = 5_000
    /// Without a key, pages can repeat or skip rows, so everything is read at once, up to this number.
    static let maximumWithoutKey = 200_000

    init(table: ObjectRef, page: ResultSet, selection: ResultSet, request: BrowseRequest, total: TableTabModel.Total, hasUnsavedChanges: Bool, key: [String], database: String?,
         context: WorkspaceContext, onClose: @escaping @MainActor () -> Void) {
        name = table.name
        self.table = table
        self.page = page
        self.selection = selection
        self.request = request
        self.total = total
        self.hasUnsavedChanges = hasUnsavedChanges
        self.key = key
        self.database = database
        self.context = context
        self.onClose = onClose
        isFiltered = request.filter != .none
        scope = selection.rows.count > 1 ? .selection : .all
        formats = context.connection.engine.isSQL ? Format.allCases : [.csv, .json]
        let kind = context.connection.serviceKind
        // BigQuery lists the rows of a table for free. Anything else is a query.
        let isFree = kind == .bigquery && table.kind == .table && request.filter == .none && request.sort.isEmpty
        costNote = context.chargesForReading && !isFree ? "\(context.chargingService) charges for reading them\(kind == .bigquery ? " again" : "")." : nil
    }

    init(result: ResultSet, name: String, table: ObjectRef, selection: ResultSet, context: WorkspaceContext, onClose: @escaping @MainActor () -> Void) {
        self.name = name
        self.table = table
        page = result
        self.selection = selection
        (request, key, database) = (nil, [], nil)
        (total, isFiltered, hasUnsavedChanges, costNote) = (.unknown, false, false, nil)
        self.context = context
        self.onClose = onClose
        scope = selection.rows.count > 1 ? .selection : .page
        formats = context.connection.engine.isSQL ? Format.allCases : [.csv, .json]
    }

    /// There are rows in the server that are not on screen.
    var canReadAll: Bool { request != nil }
    var isRunning: Bool { if case .running = phase { true } else { false } }

    /// Asks for a file and writes it.
    func start() {
        guard !isRunning else { return }
        work = Task {
            let name = "\(name).\(format.fileExtension)".replacing("/", with: "-")
            guard let url = await context.services.saveLocation.chooseLocation(suggestedName: name, type: format.type), !Task.isCancelled else { return }
            (phase, notices) = (.running(rows: 0), [])
            do {
                let result = try await write(to: url)
                phase = .finished(url, rows: result.rows, result.shortfall)
            } catch {
                phase = Task.isCancelled ? .choosing : .failed(Failure(error))
            }
        }
    }

    /// Stops a file that is being written, or closes the sheet.
    func cancel() {
        work?.cancel()
        if !isRunning { onClose() }
    }

    private func write(to url: URL) async throws -> (rows: Int, shortfall: Shortfall?) {
        let file = RowFile(url: url, format: exportFormat, options: ExportOptions(includesHeader: includesHeader, protectsFormulas: protectsFormulas))
        do {
            var rows = 0, shortfall: Shortfall?
            switch scope {
            case .page, .selection:
                let result = scope == .page ? page : selection
                try await file.append(result)
                rows = result.rows.count
                if scope == .page, canReadAll, page.isTruncated { shortfall = .cutPage }
            case .all:
                guard var next = firstRequest else { break }
                while true {
                    let result = try await context.link.read(in: .database(database)) { [next] in try await $0.browse(next) }
                    try Task.checkCancellation()
                    try await file.append(result)
                    rows += result.rows.count
                    phase = .running(rows: rows)
                    // The others are about how a table is read page by page.
                    if format == .csv, result.documents != nil { notices += result.notices.filter { !notices.contains($0) } }
                    // The server can cut an answer that is too large, and then the rest is still there.
                    let hasMore = result.isTruncated || result.rows.count >= next.limit
                    if isWithoutKey { shortfall = hasMore ? .noKey : nil }
                    if isWithoutKey || !hasMore { break }
                    guard !result.rows.isEmpty else { throw Failure("The server cut its answer before the first row, because it is too large. The export cannot go on.") }
                    next.offset += result.rows.count
                }
            }
            try Task.checkCancellation()
            try await file.finish()
            return (rows, shortfall)
        } catch {
            await file.discard()
            throw error
        }
    }

    private var isWithoutKey: Bool { key.isEmpty }

    private var firstRequest: BrowseRequest? {
        guard var first = request else { return nil }
        first.offset = 0
        first.limit = isWithoutKey ? Self.maximumWithoutKey : Self.chunkSize
        // Pages need a fixed order to not repeat or skip rows.
        let sorted = Set(first.sort.map(\.column))
        first.sort += key.filter { !sorted.contains($0) }.map { SortOrder(column: $0) }
        return first
    }

    private var exportFormat: ExportFormat {
        switch format {
        case .csv: .csv
        case .json: .json
        case .sql: SQLDialect(engine: context.connection.engine).map { .insert($0, table: table) } ?? .json
        }
    }
}
