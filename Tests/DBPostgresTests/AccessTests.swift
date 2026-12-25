import DBCore
import DBPostgres
import Testing

/// What the server says that the user can do (WIN-10). `RealServerTests` asks a real one.
@Suite struct AccessTests {
    private static func answer(_ values: String...) -> Reply { .rows(values.indices.map { FakeColumn("c\($0)", OID.bool) }, [values]) }

    @Test(arguments: [(["t", "t", "f"], UserAccess.administrator), (["f", "t", "f"], .readWrite), (["f", "f", "f"], .readOnly), (["f", "f", "t"], nil)] as [([String], UserAccess?)])
    func whatTheUserCanDo(_ row: [String], _ access: UserAccess?) async throws {
        let server = try await FakePostgres { _ in Self.answer(row[0], row[1], row[2]) }
        #expect(try await server.connect().userAccess() == access)
    }

    /// Compatible servers do not have every function.
    @Test func aServerThatDoesNotKnowIsNotAnError() async throws {
        let server = try await FakePostgres { _ in .error(code: "42883", message: "unknown function: pg_has_role()") }
        let session = try await server.connect()
        #expect(try await session.userAccess() == nil)
        #expect(await session.isAlive)
    }
}
