import DBCore

/// What `pg_dump` will find, asked before it starts: it only says what it copies when it is already doing it.
extension CatalogQueries {
    /// Tables and views, those that have rows of their own, and foreign tables. `pg_dump` leaves out what belongs to an extension.
    var dumpTotals: String {
        """
        SELECT count(*), count(CASE WHEN c.relkind = 'r' THEN 1 END), count(CASE WHEN c.relkind = 'f' THEN 1 END)
        FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE \(Self.isObject) AND \(Self.isUserSchema) AND NOT EXISTS (SELECT 1 FROM pg_catalog.pg_depend d
          WHERE d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.objid = c.oid AND d.deptype = 'e')
        """
    }

    /// Schema, name and kind of the objects, and of their partitions and the tables that inherit from them, at any depth. A partitioned table
    /// has no rows, so a dump without its partitions would be empty. Then the extension that each one belongs to, and whether it is one of
    /// those whose rows are of the user.
    func dumpSelection(_ objects: [ObjectRef]) throws -> String {
        """
        WITH RECURSIVE chosen (id) AS (
          SELECT c.oid FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
          WHERE \(Self.isObject) AND (\(try objects.map { "(\(try condition(.object($0))))" }.joined(separator: " OR ")))
          UNION
          SELECT i.inhrelid FROM chosen JOIN pg_catalog.pg_inherits i ON i.inhparent = chosen.id
        )
        SELECT n.nspname, c.relname, c.relkind, e.extname, \(Self.isConfiguration) FROM chosen JOIN pg_catalog.pg_class c ON c.oid = chosen.id
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace LEFT JOIN (\(Self.membership)) ON d.objid = c.oid ORDER BY n.nspname, c.relname
        """
    }

    private static let membership = """
        pg_catalog.pg_depend d JOIN pg_catalog.pg_extension e ON e.oid = d.refobjid AND d.refclassid = 'pg_catalog.pg_extension'::pg_catalog.regclass \
        AND d.classid = 'pg_catalog.pg_class'::pg_catalog.regclass AND d.deptype = 'e'
        """
    private static let isConfiguration = "coalesce(c.oid = ANY (e.extconfig), false)"

    static let hasLargeObjects = "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_largeobject_metadata)"

    /// Schema and name of the tables that belong to an extension, take space, and are not of those whose rows are of the user.
    static let tablesOfExtensions = """
        SELECT n.nspname, c.relname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace JOIN (\(membership)) ON d.objid = c.oid
        WHERE c.relkind = 'r' AND NOT \(isConfiguration) AND pg_catalog.pg_relation_size(c.oid) > 0 ORDER BY n.nspname, c.relname LIMIT 1000
        """

    /// The positions of the tables that have a row. The statistics do not know it before the first `ANALYZE`.
    static func filled(_ tables: [ObjectRef]) -> String {
        tables.enumerated().map { "SELECT \($0) WHERE EXISTS (SELECT 1 FROM ONLY \(SQLDialect.postgres.quotedName(of: $1)))" }.joined(separator: " UNION ALL ")
    }

    /// The names of the settings of the current database, one in each line, and whether it has a comment and privileges of its own.
    static let databaseExtras = """
        SELECT (SELECT pg_catalog.string_agg(DISTINCT pg_catalog.split_part(s.setting, '=', 1), E'\\n')
          FROM (SELECT pg_catalog.unnest(r.setconfig) AS setting FROM pg_catalog.pg_db_role_setting r WHERE r.setdatabase = d.oid) s),
          pg_catalog.shobj_description(d.oid, 'pg_database') IS NOT NULL, d.datacl IS NOT NULL
        FROM pg_catalog.pg_database d WHERE d.datname = pg_catalog.current_database()
        """

    /// Schema and name of each partition and of every table that it is part of.
    static let tableParents = """
        WITH RECURSIVE up (partition, parent) AS (
          SELECT i.inhrelid, i.inhparent FROM pg_catalog.pg_inherits i JOIN pg_catalog.pg_class p ON p.oid = i.inhparent WHERE p.relkind = 'p'
          UNION SELECT up.partition, i.inhparent FROM up JOIN pg_catalog.pg_inherits i ON i.inhrelid = up.parent
        )
        SELECT n.nspname, c.relname, pn.nspname, p.relname FROM up JOIN pg_catalog.pg_class c ON c.oid = up.partition
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace JOIN pg_catalog.pg_class p ON p.oid = up.parent JOIN pg_catalog.pg_namespace pn ON pn.oid = p.relnamespace
        """

    /// Schema and table, name, and whether the table can be named without its schema: the triggers that run for new rows.
    static let insertTriggers = """
        SELECT n.nspname, c.relname, t.tgname, pg_catalog.pg_table_is_visible(c.oid) FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE NOT t.tgisinternal AND t.tgenabled IN ('O', 'A') AND (t.tgtype::integer & 4) <> 0 ORDER BY n.nspname, c.relname, t.tgname LIMIT 10000
        """
}
