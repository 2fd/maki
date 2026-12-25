import DBCore
import Testing
@testable import DBMySQL

private func names(_ names: String...) -> [FakeColumn] { names.map { FakeColumn(name: $0) } }

/// What `SHOW GRANTS` says that the user can do (WIN-10).
@Suite(.timeLimit(.minutes(1))) struct AccessTests {
    private static let cases: [(grants: [String], access: UserAccess?)] = [
        (["GRANT SELECT, SHOW VIEW ON `shop`.* TO `ana`@`%`"], .readOnly),
        (["GRANT USAGE ON *.* TO `ana`@`%`", "GRANT SELECT (`id`, `name`), REFERENCES ON `shop`.`users` TO `ana`@`%`"], .readOnly),
        (["GRANT SELECT, PROCESS, REPLICATION CLIENT, LOCK TABLES ON *.* TO `ana`@`%`"], .readOnly),
        // One column is enough.
        (["GRANT SELECT ON `shop`.* TO `ana`@`%`", "GRANT SELECT (`id`), UPDATE (`note`) ON `shop`.`users` TO `ana`@`%`"], .readWrite),
        (["GRANT SELECT, INSERT ON `shop`.* TO `ana`@`%`"], .readWrite),
        (["GRANT ALL PRIVILEGES ON `shop`.* TO `ana`@`%`"], .readWrite),
        // Procedures can write, and nobody knows what an unknown privilege does.
        (["GRANT SELECT ON *.* TO `ana`@`%`", "GRANT EXECUTE ON PROCEDURE `shop`.`wipe` TO `ana`@`%`"], .readWrite),
        (["GRANT SELECT ON *.* TO `ana`@`%`", "GRANT SOMETHING_NEW ON *.* TO `ana`@`%`"], .readWrite),
        (["GRANT ALL PRIVILEGES ON *.* TO `root`@`%` WITH GRANT OPTION"], .administrator),
        (["GRANT SELECT, INSERT, SUPER, CREATE USER ON *.* TO `root`@`%`"], .administrator),
        // A role that is not in use is one SET ROLE away.
        (["GRANT SELECT ON *.* TO `ana`@`%`", "GRANT `writer`@`%` TO `ana`@`%`"], nil),
        (["GRANT INSERT ON *.* TO `ana`@`%`", "GRANT `writer`@`%` TO `ana`@`%`"], .readWrite),
        ([], nil),
    ]
    @Test(arguments: cases.indices) func grantsOfTheUser(_ index: Int) {
        let (grants, access) = Self.cases[index]
        #expect(Grants(grants)?.access == access, "\(grants)")
    }

    @Test func rolesInUseCount() {
        let grants = ["GRANT SELECT ON *.* TO `ana`@`%`", "GRANT `a`@`%`,`b`@`%` TO `ana`@`%`"]
        #expect(Grants(grants, activeRoles: 2)?.access == .readOnly)
        #expect(Grants(grants, activeRoles: 1)?.access == nil)
    }

    private func server(_ grants: [String], columns privileges: [(String, String)] = [], version: String = "8.4.0") async throws -> FakeServer {
        try await FakeServer(.init(version: version)) { sql, _ in
            if sql.hasPrefix("SHOW GRANTS") { return .rows(names("Grants"), grants.map { [.text($0)] }) }
            if sql.contains("PRIVILEGES FROM information_schema.COLUMNS") { return .rows(names("COLUMN_NAME", "PRIVILEGES"), privileges.map { [.text($0.0), .text($0.1)] }) }
            if sql.contains("information_schema.COLUMNS") {
                return .rows(names("COLUMN_NAME", "DATA_TYPE", "COLUMN_TYPE", "IS_NULLABLE", "COLUMN_DEFAULT", "COLUMN_KEY", "EXTRA", "COLUMN_COMMENT"), [["id", "int", "int", "NO", nil, "PRI", "", ""]])
            }
            return nil
        }
    }

    private func privileges(_ grants: [String], columns: [(String, String)] = []) async throws -> TablePrivileges? {
        let server = try await server(grants, columns: columns)
        defer { withExtendedLifetime(server) {} }
        return try await connect(server).describe(ObjectRef(schema: "shop", name: "users")).privileges
    }

    @Test func rowsOfATable() async throws {
        #expect(try await privileges(["GRANT SELECT ON `shop`.* TO `ana`@`%`"], columns: [("id", "select")]) == TablePrivileges(canInsert: false, canUpdate: false, canDelete: false))
        #expect(try await privileges(["GRANT ALL PRIVILEGES ON `shop`.* TO `ana`@`%`"]) == TablePrivileges(canInsert: true, canUpdate: true, canDelete: true))
        #expect(try await privileges(["GRANT SELECT, DELETE ON `shop`.`users` TO `ana`@`%`"], columns: [("id", "select"), ("note", "select,update")])
            == TablePrivileges(canInsert: false, canUpdate: true, canDelete: true, fixedColumns: ["id"]))
        #expect(try await privileges(["GRANT SELECT, DELETE ON `shop`.`other` TO `ana`@`%`"], columns: [("id", "select,insert")]) == TablePrivileges(canInsert: true, canUpdate: false, canDelete: false))
    }

    /// Its grants are the ones of the servers behind it.
    @Test func vitessSaysNothing() async throws {
        let server = try await server(["GRANT ALL PRIVILEGES ON *.* TO `vt_app`@`%`"], version: "8.0.30-Vitess"), session = try await connect(server)
        #expect(try await session.userAccess() == nil)
        #expect(try await session.describe(ObjectRef(schema: "shop", name: "users")).privileges == nil)
    }

    @Test func agentsDoNotAsk() async throws {
        let server = try await server(["GRANT SELECT ON *.* TO `ana`@`%`"])
        #expect(try await connect(server, .agent(readOnly: false)).describe(ObjectRef(schema: "shop", name: "users")).privileges == nil)
        #expect(!server.statements.contains { $0.contains("GRANTS") })
    }
}
