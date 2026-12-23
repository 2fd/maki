import DBAgent
import DBApprovalUI
import DBCore
import DBDemo
import DBStore
import DBWorkspaceUI
import Foundation
import SwiftUI
import System

/// The names of the modules say that this is on purpose: they do not know each other, and only the app joins them.
extension DBAgent.PrivateCopies: DBWorkspaceUI.RestoreCopying {}
extension DBAgent.PrivateCopy: DBWorkspaceUI.RestoreCopy {}

/// Always chooses the same file.
private struct ChosenFile: RestoreFileChooser {
    let url: URL
    func chooseFile(for window: NSWindow?) async -> URL? { url }
}

/// The sheets before a dump and before a restore.
@MainActor
func drawTransfers(in studio: Studio) async throws {
    if studio.wants("dump") {
        try await drawSheet("dump", .dump, on: DemoData.connections[0], in: studio)
        try await drawSheet("dump-missing-tool", .dump, on: DemoData.connections[0], in: studio, behavior: .withoutPostgresTools)
    }
    if studio.wants("restore") {
        try await drawSheet("restore", .restore, on: DemoData.connections[7], in: studio, file: "customers-2026-12-22.archive", .mongoArchive)
        var production = DemoData.connections[2]
        production.safeMode = .confirmWrites
        try await drawSheet("restore-production", .restore, on: production, in: studio, file: "before-the-migration.sql", .sql, behavior: .destructiveFile)
    }
}

/// - Parameter format: of the file to restore, with the demo data.
@MainActor
private func drawSheet(_ name: String, _ command: WorkspaceCommand, on connection: ConnectionConfig, in studio: Studio, file: String = "shop.dump", _ format: DumpFormat = .postgresCustom,
                       behavior: DemoDumpBehavior = DemoDumpBehavior()) async throws {
    let folder = studio.scratch.appending(path: UUID().uuidString, directoryHint: .isDirectory), url = folder.appending(path: file)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    if command == .restore { try await writeDump(format, of: connection, to: url) }
    let transfers = TransferServices(dumps: DemoDumpProvider(behavior: behavior), copies: PrivateCopies(folder: folder.appending(path: "copies")), files: ChosenFile(url: url), reveal: { _ in })
    let workspace = try await makeWorkspace(connection, in: studio, transfers: transfers)
    defer { workspace.close() }
    workspace.perform(command)
    // It reads the file and looks for the tools.
    try await Task.sleep(for: .milliseconds(300))
    try await studio.draw(name) { TransferSheetPreview(workspace) }
}

private func writeDump(_ format: DumpFormat, of connection: ConnectionConfig, to url: URL) async throws {
    let file = try FileDescriptor.open(url.path(percentEncoded: false), .writeOnly, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
    defer { try? file.close() }
    _ = try await DemoDumpProvider().dump(DumpRequest(format: format), of: connection, to: file, progress: { _ in })
}

/// What agents ask for. The warnings are the ones of the broker.
@MainActor
func transferApprovals() -> [(name: String, operation: AgentOperation, connection: ConnectionConfig, assessment: StatementAssessment, reason: String)] {
    let folder = "/Users/ada/dev/shop-api"
    var staging = DemoData.connections[1]
    staging.agentAccess = .readWrite
    let tables = ["orders", "order_items", "products"].map { ObjectRef(schema: "public", name: $0) }
    let inspection = DemoData.destructiveInspection
    let file = RestoreSource(path: "\(folder)/backups/before-the-migration.sql", size: 48_213_977,
                             contents: .init(sha256: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08", inspection: inspection))
    let warnings = [StatementWarning(severity: .danger, message: "The file deletes or changes data that is already there.")] + inspection.warnings.map { StatementWarning(severity: .caution, message: $0) }
    return [
        ("dump", .dump(DumpRequest(format: .postgresCustom, objects: tables), path: "\(folder)/orders.dump.partial"), DemoData.connections[2],
         StatementAssessment(kind: .read, statementCount: 1), "Copy the orders, to reproduce the bug of the discounts."),
        ("restore", .restore(file, options: RestoreOptions()), staging,
         StatementAssessment(kind: .write, statementCount: 1, isDestructive: true, warnings: warnings), "Go back to the data from before the migration."),
    ]
}
