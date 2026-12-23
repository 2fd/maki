import DBCore
import DBNet
import Darwin
import Foundation
import System

/// Whether a dump fits in the disk, as far as anybody can know before it is made. A disk that fills later is an error of the writer.
struct DiskSpace: Sendable {
    /// Bytes for new data in the disk of a file. `nil` if nobody knows.
    var available: @Sendable (FileDescriptor) -> Int64? = Self.available
    var patience = Duration.seconds(10)

    func check(_ request: DumpRequest, of session: any DumpingSession, on file: FileDescriptor) async throws {
        guard request.content != .structureOnly, let available = available(file) else { return }
        guard let size = try await size(of: request, in: session), let least = Self.leastBytes(of: request.format, forSize: size), least > available else { return }
        throw DBError.file("""
            \(request.objects == nil ? "The database takes" : "What you chose takes") \(Self.text(size)) in the server, and the disk has only \(Self.text(available)) free. \
            Make some space, or choose another disk.
            """)
    }

    /// The least that a dump could take, because a dump that would fit must never be refused: the size in the server counts indexes, gaps
    /// between rows and rows that were deleted, and the custom format is compressed.
    private static func leastBytes(of format: DumpFormat, forSize size: Int64) -> Int64? {
        switch format {
        case .postgresCustom: size / 30
        case .sql: size / 15
        // The same bytes, without compression. The server can be a bit wrong about them after it crashed.
        case .mongoArchive: size / 10 * 9
        case .redisKeys, .sqliteDatabase: nil
        }
    }

    private static func text(_ bytes: Int64) -> String {
        max(0, bytes).formatted(.byteCount(style: .file, spellsOutZero: false).locale(Locale(identifier: "en_US")))
    }

    // MARK: In the server

    /// `nil` if the server does not say it, or takes too long: it is not worth more than that.
    private func size(of request: DumpRequest, in session: any DumpingSession) async throws -> Int64? {
        do {
            return try await withTimeout(patience, "The server did not say how much the data takes.") {
                switch session.engine {
                case .postgres, .mysql: try await Self.sizeOfTables(request.objects, in: session)
                case .mongodb: request.objects == nil ? try await Self.sizeOfDocuments(in: session) : nil
                case .sqlite, .bigquery, .redis, .memcached: nil
                }
            }
        } catch {
            // If the problem is the connection, the dump says it better.
            if Task.isCancelled { throw DBError.cancelled }
            return nil
        }
    }

    private static func sizeOfTables(_ chosen: [ObjectRef]?, in session: any DumpingSession) async throws -> Int64? {
        let names = chosen.map { Set($0.map(\.name)) }
        let sizes = try await session.listObjects(schema: nil).filter { object in
            guard let names, let chosen else { return true }
            guard names.contains(object.ref.name) else { return false }
            return chosen.contains { $0.name == object.ref.name && ($0.schema == nil || object.ref.schema == nil || $0.schema == object.ref.schema) }
        }.compactMap(\.sizeBytes)
        // The numbers come from the server.
        return sizes.isEmpty ? nil : sizes.reduce(0) { total, size in
            let (sum, overflow) = total.addingReportingOverflow(Int64(max(0, size)))
            return overflow ? .max : sum
        }
    }

    /// https://www.mongodb.com/docs/manual/reference/command/dbStats/
    private static func sizeOfDocuments(in session: any DumpingSession) async throws -> Int64? {
        guard let result = try await session.execute(#"{"dbStats": 1}"#, options: ExecuteOptions(rowLimit: 1)).first,
              let column = result.columns.firstIndex(where: { $0.name == "dataSize" }), let row = result.rows.first, column < row.count else { return nil }
        return switch row[column] {
        case .int(let size): size
        case .double(let size): Int64(exactly: size.rounded())
        default: nil
        }
    }

    // MARK: In this Mac

    @Sendable private static func available(on file: FileDescriptor) -> Int64? {
        var disk = statfs()
        guard fstatfs(file.rawValue, &disk) == 0 else { return nil }
        let free = Int64(clamping: disk.f_bavail.multipliedReportingOverflow(by: UInt64(disk.f_bsize)).partialValue)
        // macOS deletes copies and caches when somebody needs their space, and only this counts them.
        let place = withUnsafeBytes(of: disk.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let values = try? URL(filePath: place, directoryHint: .isDirectory).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return max(free, values?.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}
