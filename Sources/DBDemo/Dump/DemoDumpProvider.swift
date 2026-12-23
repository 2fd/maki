import CryptoKit
import DBCore
import Foundation
import Synchronization
import System

/// Dumps and restores that only pretend: there are no connections and no processes.
///
/// A dump writes the data of the demo shop, the same on every run. A restore reads the file and changes nothing.
public final class DemoDumpProvider: DumpProviding {
    private typealias Description = (inspection: DumpInspection, items: Int?)

    private let currentBehavior: Mutex<DemoDumpBehavior>
    /// The files written here, by hash, because a restore gets a copy (DMP-6).
    private let written = Mutex<[SHA256Digest: Description]>([:])
    /// Larger files are not from here.
    private static let maximumWrittenSize = 1 << 22

    public init(behavior: DemoDumpBehavior = DemoDumpBehavior()) { currentBehavior = Mutex(behavior) }

    /// Changes apply from the next call.
    public var behavior: DemoDumpBehavior {
        get { currentBehavior.withLock { $0 } }
        set { currentBehavior.withLock { $0 = newValue } }
    }

    // MARK: DumpProviding

    public func availability(of format: DumpFormat, for config: ConnectionConfig) async -> DumpAvailability {
        if let reason = config.engine.missingDumpsReason { return .unavailable(reason) }
        guard config.dumpFormats.contains(format) else { return .unavailable("\(config.serviceKind.displayName) does not use this format.") }
        return behavior.unavailable[config.engine].map(DumpAvailability.unavailable) ?? .available
    }

    public func dump(_ request: DumpRequest, of config: ConnectionConfig, to file: FileDescriptor,
                     progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let behavior = behavior
        try await checkAvailability(of: request.format, for: config)
        let contents = try DemoDumpContents(request, engine: config.engine, database: config.hasDatabases ? config.database : nil)
        let writer = DumpWriter(file)
        var hash = SHA256()
        try await run(.dump, contents.inspection, behavior: behavior, progress: progress) { step in
            hash.update(data: contents.chunks[step])
            try writer.write(contents.chunks[step])
            // What a failure leaves in the file is what the progress said.
            try writer.flush()
            return writer.bytes
        }
        let digest = hash.finalize()
        written.withLock { $0[digest] = (contents.inspection, contents.items) }
        return DumpReport(objects: contents.inspection.objects.count, items: contents.items, bytes: writer.bytes, warnings: behavior.warnings)
    }

    public func inspect(_ file: FileDescriptor) async throws -> DumpInspection {
        let behavior = behavior
        let reader = try DumpReader(file)
        try await Self.pause(behavior.stepDelay)
        if let failure = behavior.failures[.inspect] { throw failure }
        return try describe(reader, behavior: behavior).inspection
    }

    public func restore(_ file: FileDescriptor, into config: ConnectionConfig, options: RestoreOptions,
                        progress: @escaping DumpProgressHandler) async throws -> DumpReport {
        let behavior = behavior
        let reader = try DumpReader(file)
        let (inspection, items) = try describe(reader, behavior: behavior)
        if let engine = inspection.engine, engine != config.engine {
            throw DBError.unsupported("The file is a dump of \(engine.displayName) and the connection is to \(config.engine.displayName).")
        }
        try await checkAvailability(of: inspection.format, for: config)
        let part = reader.size / Int64(Self.steps(of: inspection).count)
        try await run(.restore, inspection, totalBytes: reader.size, behavior: behavior, progress: progress) { step in part * Int64(step + 1) }
        return DumpReport(objects: inspection.objects.count, items: items, bytes: reader.size, warnings: behavior.warnings)
    }

    private func checkAvailability(of format: DumpFormat, for config: ConnectionConfig) async throws {
        if case .unavailable(let reason) = await availability(of: format, for: config) { throw DBError.unsupported(reason) }
    }

    // MARK: Steps

    /// What is in progress in each step. Never empty.
    private static func steps(of inspection: DumpInspection) -> [String] {
        if inspection.format == .redisKeys { return Array(repeating: "Keys", count: DemoDumpContents.redisSteps) }
        return inspection.objects.isEmpty ? ["Statements"] : inspection.objects
    }

    /// `work` does one step and returns the bytes written or read until then.
    private func run(_ operation: DemoDumpOperation, _ inspection: DumpInspection, totalBytes: Int64? = nil, behavior: DemoDumpBehavior,
                     progress: DumpProgressHandler, work: (Int) throws -> Int64) async throws {
        let steps = Self.steps(of: inspection)
        // Keys are the only thing to count in Redis.
        let total = inspection.format == .redisKeys ? inspection.items : inspection.objects.isEmpty ? nil : inspection.objects.count
        var bytes: Int64 = 0
        for (step, name) in steps.enumerated() {
            progress(DumpProgress(current: name, completedObjects: (total ?? 0) / steps.count * step, totalObjects: total, bytes: bytes, totalBytes: totalBytes))
            try await Self.pause(behavior.stepDelay)
            if step == steps.count / 2 {
                while behavior.stopsHalfway { try await Self.pause(.seconds(3_600)) }
                if let failure = behavior.failures[operation] { throw failure }
            }
            bytes = try work(step)
        }
        progress(DumpProgress(completedObjects: total ?? 0, totalObjects: total, bytes: totalBytes ?? bytes, totalBytes: totalBytes))
    }

    private static func pause(_ delay: Duration) async throws {
        do {
            if delay > .zero { try await Task.sleep(for: delay) }
            try Task.checkCancellation()
        } catch {
            throw DBError.cancelled
        }
    }

    // MARK: Files

    private func describe(_ reader: DumpReader, behavior: DemoDumpBehavior) throws -> Description {
        if let inspection = behavior.inspection { return (inspection, inspection.items) }
        guard reader.size > 0 else { throw DBError.file("The file is empty.") }
        reader.seek(to: 0)
        let start = try reader.read(upTo: Self.maximumWrittenSize)
        if start.count == reader.size, let known = written.withLock({ $0[SHA256.hash(data: start)] }) { return known }
        return try Self.describe(start.prefix(1 << 16))
    }

    /// A file from somewhere else gets the description of the demo data in its format.
    private static func describe(_ start: Data) throws -> Description {
        func has(_ text: String) -> Bool { start.range(of: Data(text.utf8)) != nil }
        func demo(_ format: DumpFormat, engine: Engine = .postgres) -> Description {
            let contents = DemoData.contents(of: format, engine: engine)
            return (contents.inspection, contents.items)
        }
        if start.starts(with: DemoDumpContents.postgresMagic) { return demo(.postgresCustom) }
        if start.starts(with: DemoDumpContents.mongoMagic) { return demo(.mongoArchive) }
        if start.starts(with: DemoDumpContents.sqliteMagic) { return demo(.sqliteDatabase) }
        if start.starts(with: Data("{".utf8)) { return demo(.redisKeys) }
        guard !start.contains(0) else { throw DBError.file("The file is not a dump that the app can read.") }
        if has("PostgreSQL database dump") { return demo(.sql) }
        if has("MySQL dump") || has("MariaDB dump") { return demo(.sql, engine: .mysql) }
        // Every tool for SQLite starts this way.
        if start.starts(with: Data("PRAGMA ".utf8)) { return demo(.sql, engine: .sqlite) }
        var unknown = demo(.sql)
        (unknown.inspection.engine, unknown.inspection.source, unknown.inspection.database, unknown.items) = (nil, nil, nil, nil)
        return unknown
    }
}
