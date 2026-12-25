import DBCore

extension CatalogQueries {
    /// Superuser, can change or create something, and can become a role that this does not count. One row.
    static let userAccess = """
        SELECT r.rolsuper,
          r.rolcreaterole OR r.rolcreatedb OR pg_catalog.has_database_privilege(current_database(), 'CREATE')
          OR EXISTS (SELECT 1 FROM pg_catalog.pg_namespace n WHERE \(isUserSchema) AND pg_catalog.has_schema_privilege(n.oid, 'CREATE'))
          OR EXISTS (SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE \(isUserSchema) AND \(isObject)
            AND (pg_catalog.has_table_privilege(c.oid, 'INSERT, UPDATE, DELETE, TRUNCATE') OR pg_catalog.has_any_column_privilege(c.oid, 'INSERT, UPDATE'))),
          EXISTS (SELECT 1 FROM pg_catalog.pg_roles m WHERE pg_catalog.pg_has_role(m.oid, 'MEMBER') AND NOT pg_catalog.pg_has_role(m.oid, 'USAGE'))
        FROM pg_catalog.pg_roles r WHERE r.rolname = current_user
        """

    /// Column, can be updated, can be inserted, and whether the rows can be deleted. A privilege on the table counts for all its columns.
    static func privileges(on relation: UInt32) -> String {
        """
        SELECT a.attname, pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'UPDATE'), pg_catalog.has_column_privilege(a.attrelid, a.attnum, 'INSERT'),
          pg_catalog.has_table_privilege(a.attrelid, 'DELETE')
        FROM pg_catalog.pg_attribute a WHERE a.attrelid = \(literal(relation)) AND a.attnum > 0 AND NOT a.attisdropped
        """
    }
}

extension PostgresSession {
    /// Everything waits behind this, and in a database with very many tables the answer is not worth it.
    private static let accessLimit = Duration.seconds(5)

    /// Redshift does not have all these functions.
    private var saysPrivileges: Bool { server.family != .redshift }

    public func userAccess() async throws -> UserAccess? {
        guard saysPrivileges else { return nil }
        return try await perform(timeout: Self.accessLimit) { session in
            guard let row = try await session.answer(to: CatalogQueries.userAccess)?.first else { return nil }
            if row.flag(0) { return .administrator }
            if row.flag(1) { return .readWrite }
            // With SET ROLE it could do more than what was counted.
            return row.flag(2) ? nil : .readOnly
        }
    }

    /// Agents get the structure without this.
    func privileges(on relation: UInt32) async throws -> TablePrivileges? {
        guard saysPrivileges, case .interactive = purpose, let rows = try await answer(to: CatalogQueries.privileges(on: relation)), !rows.isEmpty else { return nil }
        let canUpdate = rows.contains { $0.flag(1) }
        return TablePrivileges(canInsert: rows.contains { $0.flag(2) }, canUpdate: canUpdate, canDelete: rows[0].flag(3),
                               fixedColumns: canUpdate ? Set(rows.filter { !$0.flag(1) }.compactMap { $0.text(0) }) : [])
    }

    /// `nil` if the server does not know how to answer: nothing depends on it.
    private func answer(to query: String) async throws -> [CatalogRow]? {
        do { return try await catalog(query) } catch DBError.server { return nil }
    }
}
