import DBCore
import Foundation
import Synchronization
import System

extension String {
    /// Rows that are found by their number, and an index whose text comes from a view.
    static let searchable = """
        CREATE TABLE notes (title TEXT); INSERT INTO notes VALUES ('one'), ('two'), ('three'); DELETE FROM notes WHERE title = 'one';
        CREATE VIRTUAL TABLE f USING fts5(body); INSERT INTO f (rowid, body) SELECT rowid, title FROM notes;
        CREATE TABLE posts (id TEXT PRIMARY KEY, v); INSERT INTO posts (rowid, id, v) VALUES (4, 'b', 1), (9, 'a', 2);
        CREATE VIRTUAL TABLE g USING fts5(title, content='titles', content_rowid='number'); CREATE VIEW titles AS SELECT rowid AS number, title FROM notes; INSERT INTO g(g) VALUES ('rebuild');
        """
    static let foundByNumber = "SELECT notes.title || '=' || f.body FROM f JOIN notes ON notes.rowid = f.rowid UNION ALL SELECT rowid || id FROM posts UNION ALL SELECT 'g' || rowid FROM g WHERE g MATCH 'three' ORDER BY 1"
}

/// A file of a dump, only in the folder for temporary files, and only while the test uses it.
final class DumpFixture: Sendable {
    let path: String
    private let file: FileDescriptor

    init(_ text: String = "") throws {
        let folder = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        path = "\(folder)/remote-sqlite-\(UUID().uuidString).sql"
        file = try FileDescriptor.open(path, .readWrite, options: [.create, .exclusiveCreate], permissions: .ownerReadWrite)
        _ = try file.writeAll(text.utf8)
    }
    deinit {
        try? file.close()
        try? FileManager.default.removeItem(atPath: path)
    }

    var text: String { get throws { String(decoding: try Data(contentsOf: URL(filePath: path)), as: UTF8.self) } }

    func dump(_ session: any DatabaseSession, objects: [String]? = nil, content: DumpContent = .structureAndData, progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
        guard let session = session as? any DumpingSession else { throw DBError.unsupported("no dumps") }
        let writer = DumpWriter(file)
        let report = try await session.dump(DumpRequest(format: .sql, objects: objects?.map { ObjectRef(name: $0) }, content: content), to: writer, progress: progress)
        try writer.flush()
        return report
    }

    func restore(_ session: any DatabaseSession, replacing: Bool = false, progress: @escaping DumpProgressHandler = { _ in }) async throws -> DumpReport {
        guard let session = session as? any DumpingSession else { throw DBError.unsupported("no restores") }
        return try await session.restore(DumpInspection(format: .sql, engine: .sqlite), from: try DumpReader(file), options: RestoreOptions(replacesExisting: replacing), progress: progress)
    }
}
