@testable import DBPostgres
import DBCore
import Foundation
import Testing

/// Checks the fake server and the SQL of this module against programs of PostgreSQL itself, so that a misreading of the protocol
/// cannot hide in both sides of the other tests.
@Suite struct LibpqInteropTests {
    private static func answer(_ text: String) -> Reply {
        if text.contains("STDIN") { return .copyIn }
        if text.contains("STDOUT") { return .copyOut(rows: 3, tag: "COPY 3") }
        if text.contains("boom") { return .error(code: "42P01", message: "relation \"boom\" does not exist", extra: ["P": "15"]) }
        if text.contains("slow") { return .working }
        return .rows([FakeColumn("a", OID.int4), FakeColumn("b", OID.text)], [["1", "x"], [nil, "y"]])
    }

    private func psql(_ server: FakePostgres, sslMode: String = "disable", _ arguments: [String], input: String = "", settings: [String: String] = [:]) throws -> ClientPrograms.Running {
        // None of the files of the user takes part.
        let environment = ["PGPASSWORD": "s3cret-Pass", "PGSSLMODE": sslMode, "PGGSSENCMODE": "disable", "PGPASSFILE": "/dev/null",
                           "PGSERVICEFILE": "/dev/null", "HOME": "/var/empty"]
        return try ClientPrograms.start("psql", ["-X", "-h", "127.0.0.1", "-p", "\(server.port)", "-U", "ana", "-d", "app"] + arguments,
                                       environment: environment.merging(settings) { $1 }, input: input)
    }

    @Test(.enabled(if: ClientPrograms.path("psql") != nil, "psql is not installed"), arguments: 0..<4)
    func libpqLogsInToTheFakeServer(index: Int) async throws {
        let server = try await FakePostgres(.init(login: LoginTests.logins[index]), answer: Self.answer)
        let outcome = try await psql(server, ["-At", "-c", "SELECT a, b FROM t"]).finish()
        #expect(outcome.status == 0)
        #expect(outcome.output == "1|x\n|y\n")
    }

    @Test(.enabled(if: ClientPrograms.path("psql") != nil, "psql is not installed"))
    func libpqUnderstandsTheFakeServer() async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let script = """
            SELECT 1;
            SELECT * FROM boom;
            BEGIN;
            SELECT 1;
            COMMIT;
            COPY t TO STDOUT;
            COPY t FROM STDIN;
            1
            \\.
            \\echo done
            """
        let output = try await psql(server, ["-At"], input: script).finish().output
        #expect(output == """
            1|x
            |y
            ERROR:  relation "boom" does not exist
            LINE 1: SELECT * FROM boom;
                                  ^
            BEGIN
            1|x
            |y
            COMMIT
            0
            1
            2
            COPY 0
            done

            """)
    }

    @Test(.enabled(if: ClientPrograms.path("psql") != nil, "psql is not installed"))
    func libpqStartsTLSOnTheFakeServer() async throws {
        let settings = FakePostgres.Settings(login: .scram(password: "s3cret-Pass"), certificate: try TestCertificate.shared.get())
        let server = try await FakePostgres(settings, answer: Self.answer)
        let outcome = try await psql(server, sslMode: "require", ["-At", "-c", "SELECT a, b FROM t"]).finish()
        #expect(outcome.output == "1|x\n|y\n")
    }

    /// The parameters of PG-2, as libpq 17 understands them.
    @Test(.enabled(if: ClientPrograms.path("psql") != nil, "psql is not installed"), arguments: [false, true])
    func libpqUsesTheSameProtections(startsWithTLS: Bool) async throws {
        let certificate = try TestCertificate.shared.get()
        var settings = FakePostgres.Settings(login: .scram(password: "s3cret-Pass", mechanisms: ["SCRAM-SHA-256-PLUS", "SCRAM-SHA-256"]), certificate: certificate,
                                             startsWithTLS: startsWithTLS, asksForCertificate: true)
        let choices = ["PGCHANNELBINDING": "require", "PGSSLNEGOTIATION": startsWithTLS ? "direct" : "postgres", "PGSSLCERT": certificate.files.certificate,
                       "PGSSLKEY": certificate.files.key, "PGSSLROOTCERT": certificate.authority, "PGCLIENTENCODING": "UTF8"]
        let server = try await FakePostgres(settings, answer: Self.answer)
        let outcome = try await psql(server, sslMode: "verify-ca", ["-At", "-c", "SELECT a, b FROM t"], settings: choices).finish()
        #expect(outcome.output == "1|x\n|y\n")
        #expect(server.record.current.mechanisms == ["SCRAM-SHA-256-PLUS"])
        #expect(server.record.current.clientCertificates == [certificate.certificate])
        // The ones of this app: see `poolersTakeTheParametersOfEveryConnection`.
        #expect(server.record.current.startups.first?.keys.sorted() == ["application_name", "client_encoding", "database", "user"])

        settings.endPoint = Data(repeating: 7, count: 32)
        let impostor = try await FakePostgres(settings)
        let output = try await psql(impostor, sslMode: "require", ["-c", "SELECT 1"], settings: choices).finish().output
        #expect(output.contains("SCRAM channel binding check failed"), "\(output)")
    }

    /// Without TLS, because the cancel requests of psql 17 never use it.
    @Test(.enabled(if: ClientPrograms.path("psql") != nil, "psql is not installed"))
    func libpqCancelsOnTheFakeServer() async throws {
        let server = try await FakePostgres(answer: Self.answer)
        let running = try psql(server, ["-c", "SELECT slow"])
        try await server.eventually("the statement runs") { $0.statements == ["SELECT slow"] }
        running.interrupt()
        let output = try await running.finish().output
        #expect(output.contains("canceling statement due to user request"), "\(output)")
        #expect(server.record.current.cancelRequests.first?.secret == Data([0xDE, 0xAD, 0xBE, 0xEF]))
    }

    /// `ecpg` contains the grammar of the server. It only parses: whether the names exist is up to `RealServerTests`.
    @Test(.enabled(if: ClientPrograms.path("ecpg") != nil, "ecpg is not installed"), arguments: [
        ("PostgreSQL 17.2 on x", "17.2"), ("PostgreSQL 11.2 on x", "11.2"), ("PostgreSQL 9.6.1 on x", "9.6.1"),
        ("CockroachDB CCL v23.1.11 (x)", "13.0.0"), ("PostgreSQL 8.0.2 on i686, Redshift 1.0.38698", "8.0.2"),
    ]) func theCatalogQueriesAreValidSQL(banner: String, version: String) async throws {
        let queries = CatalogQueries(server: ServerIdentity(banner: banner, reported: version))
        let odd = ObjectRef(schema: "it's", name: "back\\slash\"")
        let texts = [
            CatalogQueries.databases, CatalogQueries.schemas, try queries.objects(.everything, withSizes: true), try queries.objects(.schema("it's"), withSizes: false),
            try queries.objects(.object(ObjectRef(name: "t")), withSizes: false), try queries.relation(odd), queries.columns(of: 7), queries.enumLabels([7, 8]),
            queries.constraints(of: 7), queries.columnNames(of: [7]), queries.viewDefinition(of: 7), queries.foreignTable(7),
            queries.indexExpressions([(7, 1), (8, 2)]), TypeCatalog.lookupQuery([7, 8]),
            queries.dumpTotals, try queries.dumpSelection([odd, ObjectRef(name: "t")]), CatalogQueries.hasLargeObjects,
            CatalogQueries.tablesOfExtensions, CatalogQueries.filled([odd, ObjectRef(schema: "a", name: "b")]), CatalogQueries.databaseExtras, CatalogQueries.insertTriggers, CatalogQueries.tableParents,
        ] + [queries.indexes(of: 7)].compactMap { $0 }
        let folder = URL(filePath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).appending(path: "ecpg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "queries.pgc").path(percentEncoded: false)
        try Data(texts.map { "EXEC SQL \($0);\n" }.joined().utf8).write(to: URL(filePath: source))
        let outcome = try await ClientPrograms.start("ecpg", ["-o", source + ".c", source]).finish()
        #expect(outcome.output == "")
        #expect(outcome.status == 0)
    }
}
