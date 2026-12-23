import DBCore
import Testing

/// What each service can do with a dump, and what a restore leaves in it (DMP-9, DMP-14, DMP-15).
@Suite("Dumps of each service")
struct ServiceTraitTests {
    private func config(_ service: ConnectionService?, _ engine: Engine) -> ConnectionConfig {
        ConnectionConfig(name: "x", engine: engine, hosts: service?.hasHost == false ? [] : [HostPort(host: "db.acme.io", port: 443)], service: service)
    }

    @Test func onlyAFileTakesADatabaseFile() {
        #expect(config(.file(SQLiteFile(path: "/a.db")), .sqlite).dumpFormats == [.sqliteDatabase, .sql])
        #expect(config(.d1(D1Database(accountID: "a", databaseID: "b")), .sqlite).dumpFormats == [.sql])
        #expect(config(.libSQL, .sqlite).dumpFormats == [.sql])
        #expect(config(.bigQuery(BigQueryProject(project: "acme")), .bigquery).dumpFormats.isEmpty)
        #expect(config(nil, .postgres).dumpFormats == [.postgresCustom, .sql])
        #expect(Engine.allCases.filter { $0.missingDumpsReason != nil } == [.bigquery, .memcached])
    }

    @Test func whatCanBeReplaced() {
        for engine in Engine.allCases {
            for format in DumpFormat.supported(by: engine) {
                #expect(engine.replacesExisting(with: format) == !(engine == .postgres && format == .sql), "\(engine) \(format)")
            }
        }
        #expect(Engine.allCases.filter(\.emptiesFilledTables) == [.mysql, .sqlite])
    }

    @Test func whatARestoreLeavesDependsOnWhoRunsIt() {
        #expect(ServiceKind.sqlite.restoreUndo == .whole && ServiceKind.postgres.restoreUndo == .unlessWarned)
        #expect(ServiceKind.d1.restoreUndo == .onlyFailures && ServiceKind.turso.restoreUndo == .inParts)
        #expect(ServiceKind.allCases.filter { $0.restoreUndo == .nothing } == [.mysql, .bigquery, .redis, .memcached, .mongodb])
    }

    @Test func sizesAreInTheUnitsOfBigQuery() {
        #expect([-1, 0, 1023, 1024, 1 << 30, 3 << 29, .max].map(ByteText.size) == ["0 bytes", "0 bytes", "1023 bytes", "1 KiB", "1 GiB", "1.5 GiB", "8192 PiB"])
    }
}
