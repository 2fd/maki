import DBCore
import Foundation
import Testing

/// Reads the text and gives the service that came out of it.
func service(_ text: String) throws -> ConnectionService? { try ConnectionStringParser.parse(text).config.service }

/// What the user reads when a text is refused. It never has a piece of the text that could be a secret.
func refusal(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> String {
    let error = #expect(throws: DBError.self, sourceLocation: sourceLocation) { try ConnectionStringParser.parse(text) }
    return error?.localizedDescription ?? ""
}

@Suite("Pasted connections: SQLite")
struct ConnectionPasteSQLiteTests {
    @Test(arguments: [
        ("/Users/jane/projects/shop/data/shop.db", "/Users/jane/projects/shop/data/shop.db"),
        ("  '/Users/jane/My Files/shop.sqlite3'\n", "/Users/jane/My Files/shop.sqlite3"),
        ("/Users/jane/My\\ Files/shop\\ (1).db ", "/Users/jane/My Files/shop (1).db"),
        ("/Users/jane/My Files/a#1 100%.db", "/Users/jane/My Files/a#1 100%.db"),
        ("/Users/jane/Library/Application Support/Browser/History", "/Users/jane/Library/Application Support/Browser/History"),
        ("/Users/jane/work/api/.wrangler/state/v3/d1/miniflare-D1DatabaseObject/0123456789abcdef.sqlite",
         "/Users/jane/work/api/.wrangler/state/v3/d1/miniflare-D1DatabaseObject/0123456789abcdef.sqlite"),
        ("/srv/data/shop.db", "/srv/data/shop.db"),
        ("file:///Users/jane/projects/shop/shop.db", "/Users/jane/projects/shop/shop.db"),
        ("file://localhost/Users/jane/shop.db", "/Users/jane/shop.db"),
        ("file:/Users/janedoe/dev.db", "/Users/janedoe/dev.db"),
        ("file:///Users/jane/My%20Files/a%23b.db#top", "/Users/jane/My Files/a#b.db"),
        ("sqlite:////Users/jane/app/app.db", "/Users/jane/app/app.db"),
        ("sqlite:///Users/jane/app/app.db", "/Users/jane/app/app.db"),
        ("sqlite+aiosqlite:////Users/jane/app/app.db", "/Users/jane/app/app.db"),
        ("sqlite:/Users/jane/app.db", "/Users/jane/app.db"),
        ("SQLITE:///Users/jane/app.db", "/Users/jane/app.db"),
        ("jdbc:sqlite:/Users/jane/work/my%20database.db?journal_mode=WAL&busy_timeout=5000", "/Users/jane/work/my%20database.db"),
        ("jdbc:sqlite:file:/Users/jane/my%20database.db", "/Users/jane/my database.db"),
        ("Data Source=/Users/jane/app/Application.db", "/Users/jane/app/Application.db"),
        ("DataSource=\"/Users/jane/app/Application.db\";Cache=Shared", "/Users/jane/app/Application.db"),
        ("DATABASE_URL=sqlite:////Users/jane/app.db # the old one", "/Users/jane/app.db"),
        ("export DATABASE_URL='file:/Users/jane/app.db'", "/Users/jane/app.db"),
        ("DB_CONNECTION=sqlite\nDB_DATABASE=/Users/jane/shop/database.sqlite", "/Users/jane/shop/database.sqlite"),
        ("sqlite3 /Users/jane/app.db \"select 1\"", "/Users/jane/app.db"),
        ("sqlite3 -cmd '.mode box' '/Users/jane/My Files/app'", "/Users/jane/My Files/app"),
    ])
    func wholePaths(_ text: String, _ path: String) throws {
        let parsed = try ConnectionStringParser.parse(text), config = parsed.config
        #expect(config.service == .file(SQLiteFile(path: path)))
        #expect(config.engine == .sqlite && config.environment == .local && config.problem == nil)
        #expect(config.hosts.isEmpty && config.password == nil && config.database == nil && config.options.isEmpty && config.tls.mode == .disable)
        #expect(parsed.missing.isEmpty)
        #expect(ConnectionStringParser.canParse(text))
    }

    @Test func theHomeFolderIsReplaced() throws {
        #expect(try service("~/shop/dev.db") == .file(SQLiteFile(path: NSHomeDirectory() + "/shop/dev.db")))
        #expect(try service("sqlite3 ~/shop.db") == .file(SQLiteFile(path: NSHomeDirectory() + "/shop.db")))
    }

    /// The app has no folder of the project, so the user has to choose the file.
    @Test(arguments: [
        ("file:./dev.db", "./dev.db"), ("DATABASE_URL=\"file:./dev.db\"", "./dev.db"), ("  url      = \"file:./prisma/dev.db\"", "./prisma/dev.db"),
        ("sqlite:///foo.db", "foo.db"), ("sqlite:///instance/app.db", "instance/app.db"), ("sqlite://data.db?mode=rwc", "data.db"),
        ("sqlite:db/development.sqlite3", "db/development.sqlite3"), ("jdbc:sqlite:sample.db", "sample.db"), ("Data Source=Application.db;Cache=Shared", "Application.db"),
        ("SQLALCHEMY_DATABASE_URI = 'sqlite:///app.db'", "app.db"), ("sqlite3 shop.db", "shop.db"),
    ])
    func relativePathsAskForTheFile(_ text: String, _ path: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.service == .file(SQLiteFile(path: path)))
        #expect(parsed.missing == [.file] && parsed.config.problem == .relativePath)
        #expect(note(parsed, contains: "Choose the file"))
    }

    @Test func onlyTheModeAndImmutableAreUsed() throws {
        #expect(try service("file:///Users/jane/shop.db?mode=ro") == .file(SQLiteFile(path: "/Users/jane/shop.db", isReadOnly: true)))
        #expect(try service("Data Source=/Users/jane/shop.db;Mode=ReadOnly") == .file(SQLiteFile(path: "/Users/jane/shop.db", isReadOnly: true)))
        #expect(try service("sqlite3 -readonly /Users/jane/shop.db") == .file(SQLiteFile(path: "/Users/jane/shop.db", isReadOnly: true)))
        let parsed = try ConnectionStringParser.parse("file:/Users/jane/shop.db?immutable=1&vfs=unix-none&nolock=1&cache=shared")
        #expect(parsed.config.service == .file(SQLiteFile(path: "/Users/jane/shop.db", isImmutable: true)))
        #expect(note(parsed, contains: "without locks") && note(parsed, contains: "ignored"))
        #expect(try service("file:/Users/jane/shop.db?immutable=0") == .file(SQLiteFile(path: "/Users/jane/shop.db")))
        #expect(note(try ConnectionStringParser.parse("sqlite:////Users/jane/new.db?mode=rwc"), contains: "never created"))
    }

    @Test func companionsStandForTheirDatabase() throws {
        for ending in ["-wal", "-shm", "-journal"] {
            let parsed = try ConnectionStringParser.parse("/Users/jane/shop.db\(ending)")
            #expect(parsed.config.service == .file(SQLiteFile(path: "/Users/jane/shop.db")))
            #expect(note(parsed, contains: "companion"))
        }
    }

    @Test func threeSlashesAreReported() throws {
        #expect(note(try ConnectionStringParser.parse("sqlite:///Users/jane/app.db"), contains: "Check that the file"))
        #expect(!note(try ConnectionStringParser.parse("sqlite:////Users/jane/app.db"), contains: "Check that the file"))
    }

    @Test(arguments: [
        "sqlite://", "sqlite:///", "sqlite::memory:", "sqlite:///:memory:", "file::memory:?cache=shared", "file:/Users/a.db?mode=memory", "jdbc:sqlite:", "jdbc:sqlite::memory:",
        "jdbc:sqlite::resource:shop.db", "Data Source=:memory:", "DATABASE_URL=sqlite::memory:",
    ])
    func databasesInMemoryAreExplained(_ text: String) { #expect(refusal(text).contains("in memory")) }

    @Test func passwordsOfFilesAreRefusedWithoutRepeatingThem() {
        for text in ["Data Source=/Users/jane/app.db;Password=hunter2", "file:/Users/jane/app.db?key=hunter2", "jdbc:sqlite:/Users/jane/app.db?password=hunter2",
                     "sqlite+pysqlcipher://:hunter2@//Users/jane/app.db"] {
            let message = refusal(text)
            #expect(message.contains("encrypted") && !message.contains("hunter2"))
        }
    }

    @Test(arguments: ["/api/users", "/", "~/", "/Users", "/Users/jane/", "//cdn.acme.io/x", "/dev/null", "/help", "Data Source=sql.acme.io;Initial Catalog=shop;User ID=sa",
                      "see file:///Users/jane/notes.txt"])
    func otherTextIsNotAFile(_ text: String) { #expect(!ConnectionStringParser.canParse(text)) }

    @Test func otherFilesSayWhatToDo() {
        #expect(refusal("/Users/jane/keys/bq.json").contains("Drop the file"))
        #expect(refusal("/Users/jane/dump.sql").contains("script"))
        #expect(refusal("file://nas.acme.io/share/shop.db").contains("another computer"))
        #expect(refusal("file:/Users/jane/shop%00.db").contains("zero byte"))
    }

    /// A file that the user dropped can have any name.
    @Test func droppedFiles() throws {
        for path in ["/data/x", "/Users/jane/back\\slash?mode=ro#1.weird", "/Users/jane/a\nb.db"] {
            #expect(try ConnectionStringParser.parse(sqliteFile: path).config.service == .file(SQLiteFile(path: path)))
        }
        #expect(throws: DBError.self) { try ConnectionStringParser.parse(sqliteFile: "") }
        #expect(throws: DBError.self) { try ConnectionStringParser.parse(sqliteFile: "/Users/jane/a\0.db") }
        #expect(try ConnectionStringParser.parse("/data/x", as: .sqlite).config.service == .file(SQLiteFile(path: "/data/x")))
    }

    @Test func theNameIsTheOneOfTheFile() throws {
        let config = try ConnectionStringParser.parse("/Users/jane/Shop Data.sqlite").config
        #expect(config.name == "Shop Data" && config.alias == "shop-data")
        #expect(note(try ConnectionStringParser.parse("/Users/jane/shop-prod.db"), contains: "suggests production"))
    }

    @Test func theFirstOfSeveralLinesIsUsed() throws {
        let file = try ConnectionStringParser.parse("DATABASE_URL=file:/Users/jane/dev.db\nREDIS_URL=redis://cache.acme.io")
        #expect(file.config.engine == .sqlite && note(file, contains: "more than one connection string"))
        let server = try ConnectionStringParser.parse("REDIS_URL=redis://cache.acme.io\nDATABASE_URL=file:/Users/jane/dev.db")
        #expect(server.config.engine == .redis && note(server, contains: "more than one connection string"))
        let current = try ConnectionStringParser.parse("# DATABASE_URL=file:/Users/jane/old.db\nDATABASE_URL=postgres://db.acme.io/shop")
        #expect(current.config.engine == .postgres && !note(current, contains: "more than one"))
    }

    /// One address is not two, whatever finds it. The last ones are what the app copies.
    @Test(arguments: [
        "sqlite:///Users/jane/app/app.db", "sqlite:////Users/jane/app/app.db", "sqlite://data.db?mode=rwc", "file:///Users/jane/shop.db", "DATABASE_URL=sqlite:///Users/jane/app.db", "export DATABASE_URL=\"file:///Users/jane/app.db\"",
        "sqlite+aiosqlite:////Users/jane/app.db", "file:/Users/jane/shop.db", "jdbc:sqlite:/Users/jane/shop.db", "/Users/jane/shop.db",
        ConnectionStringFormatter.string(from: ConnectionConfig(name: "a", engine: .sqlite, hosts: [], service: .file(SQLiteFile(path: "/Users/jane/shop.db"))), includePassword: false),
        ConnectionStringFormatter.string(from: ConnectionConfig(name: "a", engine: .sqlite, hosts: [], service: .file(SQLiteFile(path: "/Users/jane/My shop.sqlite", isReadOnly: true))), includePassword: false),
    ])
    func oneAddressIsNotSeveral(_ text: String) throws {
        let parsed = try ConnectionStringParser.parse(text)
        #expect(parsed.config.serviceKind == .sqlite && !note(parsed, contains: "more than one"), "\(text)")
    }

    @Test(arguments: [
        "sqlite:///Users/jane/a.db\npostgres://db.acme.io/shop", "sqlite:///Users/jane/a.db\nsqlite:///Users/jane/b.db", "file:/Users/jane/a.db\nB=file:///Users/jane/b.db", "postgres://db.acme.io/shop\nsqlite:///Users/jane/a.db",
    ])
    func severalAreReported(_ text: String) throws { #expect(note(try ConnectionStringParser.parse(text), contains: "more than one")) }

    /// Their services are supported, so the text cannot say the opposite.
    @Test func addressesThatDoNotSayWhatTheyAreAreExplained() {
        for text in ["http://127.0.0.1:8080", "http://localhost:8080", "DATABASE_URL=http://127.0.0.1:8080", "https://db.example.com", "ws://127.0.0.1:8080"] {
            #expect(refusal(text).contains("If it is a libSQL or Turso server, choose Turso") && !refusal(text).contains("not supported"))
        }
        #expect(refusal("open file:///Users/jane/readme.txt first").contains("Paste only the path"))
        #expect(refusal("oracle://db.acme.io/shop").contains("“oracle” is not supported. Use PostgreSQL"))
    }
}
