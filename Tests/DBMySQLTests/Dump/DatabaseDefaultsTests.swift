import DBCore
import Foundation
import Testing
@testable import DBMySQL

private func difference(_ source: String, _ target: String) -> String {
    "The database of the copy had \(source), and “shop” has \(target). The triggers, procedures, functions and events of the file "
        + "use the ones of “shop” for the text that does not say its own, so they can compare it in another way or fail."
}

private let modern = "CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci", usual = "CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"

/// What decides the type of the parameters and variables of a routine.
@Suite(.timeLimit(.minutes(1))) struct DatabaseDefaultsTests {
    private static let find = FakeShop.Code(kind: "PROCEDURE", name: "find", definition: "CREATE PROCEDURE `find`(p_email varchar(255)) SELECT 1")

    @Test(arguments: [("utf8mb4_unicode_ci", [difference(usual, modern)]), ("utf8mb4_0900_ai_ci", [])])
    func aCopyOfThisApp(collation: String, warnings: [String]) async throws {
        var code = Self.find
        code.databaseCollation = collation
        let copy = try await dump(FakeShop(tables: [.init(name: "a")], code: [code], collation: collation)), server = try await restoreTarget()
        #expect(copy.report.warnings.isEmpty)
        #expect(try copy.file.text.contains("\n-- Database defaults: CHARACTER SET utf8mb4 COLLATE \(collation)\n"))
        #expect(try await restore(copy.file, into: try await connect(server)).warnings == warnings)
        #expect(!server.connections.isEmpty)
    }

    @Test func onlyCodeDependsOnThem() async throws {
        let copy = try await dump(FakeShop(tables: [.init(name: "a")], collation: "latin1_swedish_ci")), server = try await restoreTarget()
        #expect(try await restore(copy.file, into: try await connect(server)).warnings.isEmpty)
        #expect(!server.statements.contains(FakeShop.defaults))
        #expect(try await !dump(FakeShop(code: [Self.find]), DumpRequest(format: .sql, content: .dataOnly)).file.text.contains("Database defaults"))
    }

    @Test(arguments: [
        ("CREATE DATABASE /*!32312 IF NOT EXISTS*/ `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci */ /*!80016 DEFAULT ENCRYPTION='N' */;\nUSE `shop`;", difference(usual, modern)),
        ("CREATE DATABASE `shop` CHARSET='LATIN1';", difference("CHARACTER SET latin1", modern)),
        ("CREATE DATABASE `shop` /*!40100 DEFAULT CHARACTER SET utf8mb4 */;", nil),
        ("CREATE DATABASE `shop`;", nil),
        // The file sets them itself.
        ("CREATE DATABASE `shop` CHARACTER SET latin1;\nALTER DATABASE `shop` CHARACTER SET latin1;", nil),
        // Nothing of this is a name of the server.
        ("-- Database defaults: CHARACTER SET latin1; DROP TABLE a", difference("CHARACTER SET latin1", modern)),
        ("-- Database defaults: CHARACTER SET 'x\u{1B}[2J' COLLATE `a b`", nil), ("-- Database defaults: ", nil), ("SELECT 1;\n-- Database defaults: CHARACTER SET latin1", nil),
    ]) func otherFiles(start: String, warning: String?) async throws {
        for code in ["PROCEDURE p() SELECT 1", "FUNCTION f() RETURNS int RETURN 1", "TRIGGER t BEFORE INSERT ON a FOR EACH ROW SET @a = 1", "EVENT e ON SCHEDULE EVERY 1 DAY DO SELECT 1"] {
            #expect(try await restore("\(start)\nCREATE DEFINER=root@localhost \(code);\n", on: try await restoreTarget()).warnings == (warning.map { [$0] } ?? []))
        }
    }

    /// Newer servers call `utf8` in another way.
    @Test func theOldNameOfUTF8() async throws {
        let text = "-- Database defaults: CHARACTER SET utf8 COLLATE utf8_general_ci\nCREATE PROCEDURE p() SELECT 1;\n"
        #expect(try await restore(text, on: try await restoreTarget(collation: "utf8mb3_general_ci")).warnings.isEmpty)
        #expect(try await restore(text, on: try await restoreTarget(collation: "utf8mb3_bin")).warnings.count == 1)
    }

    @Test func aServerThatDoesNotSayThem() async throws {
        let copy = try await dump(FakeShop(code: [Self.find], override: { sql, _ in sql == FakeShop.defaults ? .error(1193, "Unknown system variable") : nil }))
        #expect(copy.report.warnings.isEmpty)
        #expect(try !copy.file.text.contains("Database defaults"))
    }
}

/// `mysqldump` changes the defaults around the code that was created with other ones, also when the file is not for one database.
@Suite(.timeLimit(.minutes(1))) struct BorrowedDefaultsTests {
    private static let text = """
        CREATE TABLE a (id int);
        ALTER DATABASE `app` CHARACTER SET latin1 COLLATE latin1_swedish_ci ;
        CREATE PROCEDURE p() SELECT 1;
        ALTER DATABASE `app` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci ;
        CREATE PROCEDURE q() SELECT 1;

        """
    private static let latin = "ALTER DATABASE CHARACTER SET latin1 COLLATE latin1_swedish_ci", ofTheFile = "ALTER DATABASE CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
    private static let putBack = ["ROLLBACK", "UNLOCK TABLES", "ALTER DATABASE CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci"]
    private static let doubt = "“shop” may still have the default character set of the file. To put its own back, run ALTER DATABASE `shop` \(modern)."

    @Test func theTargetHasThemForAWhile() async throws {
        let server = try await restoreTarget()
        let report = try await restore(Self.text, on: server)
        #expect(server.restored == ["CREATE TABLE a (id int)", Self.latin, "CREATE PROCEDURE p() SELECT 1", Self.ofTheFile, "CREATE PROCEDURE q() SELECT 1"] + Self.putBack)
        #expect(report.warnings.isEmpty && report.objects == 3)
        // The one of the target, by its name or without it, changes as the file says.
        let other = try await restoreTarget()
        _ = try await restore(Self.text.replacing("`app`", with: "`shop`"), on: other)
        #expect(other.restored.last == "CREATE PROCEDURE q() SELECT 1")
    }

    @Test func putsThemBackAfterAnError() async throws {
        let server = try await restoreTarget { sql, _ in sql.hasPrefix("CREATE PROCEDURE p") ? .error(1064, "You have an error") : nil }
        let error = await failure { try await restore(Self.text, on: server) }
        #expect(error?.localizedDescription == "You have an error. It stopped at line 3, CREATE PROCEDURE p. Before it, 2 statements had run, and MySQL cannot undo that. (1064)")
        #expect(server.restored.suffix(3) == Self.putBack[...])
        // Nothing changed when the server refused the first one.
        let strict = try await restoreTarget { sql, _ in sql.hasPrefix("ALTER DATABASE") ? .error(1044, "Access denied") : nil }
        #expect(await failure { try await restore(Self.text, on: strict) }?.localizedDescription.contains("still") == false)
        #expect(strict.restored == ["CREATE TABLE a (id int)", Self.latin])
    }

    @Test func putsThemBackAfterACancellation() async throws {
        let server = try await restoreTarget { sql, _ in
            guard sql.hasPrefix("CREATE PROCEDURE p") else { return nil }
            return .custom { peer in
                try await peer.waitForKill()
                try await peer.answer(.error(1317, "Query execution was interrupted", state: "70100"))
            }
        }
        let session = try await connect(server), file = try ScratchFile(Self.text)
        let work = Task { try await restore(file, into: session) }
        while !server.statements.contains(where: { $0.hasPrefix("CREATE PROCEDURE p") }) { try await Task.sleep(for: .milliseconds(2)) }
        work.cancel()
        #expect(await failure { try await work.value } == .cancelled)
        #expect(server.restored.suffix(3) == Self.putBack[...])
    }

    /// The change of the database commits, and these rows were never committed by the file.
    @Test func theLastTransactionIsStillUndone() async throws {
        let server = try await restoreTarget()
        let report = try await restore(Self.text + "START TRANSACTION;\nINSERT INTO a VALUES (1);\n", on: server)
        #expect(report.warnings == ["The file does not commit its last transaction, so the server undid what came after the last COMMIT."])
        #expect(server.restored.suffix(4) == (["INSERT INTO a VALUES (1)"] + Self.putBack)[...])
    }

    @Test func saysWhenItCannotPutThemBack() async throws {
        let refusing = try await restoreTarget { sql, _ in sql == Self.putBack[2] ? .error(1044, "Access denied") : nil }
        #expect(try await restore(Self.text, on: refusing).warnings == [Self.doubt])
        // The answer to this one never came.
        let lost = try await restoreTarget { sql, _ in sql == Self.latin ? .custom { $0.close() } : nil }
        guard case .outcomeUnknown(let message) = await failure({ try await restore(Self.text, on: lost) }) else { Issue.record("no error"); return }
        #expect(message.hasSuffix(Self.doubt))
        let silent = try await restoreTarget { sql, _ in sql == FakeShop.defaults ? .error(1193, "Unknown system variable") : nil }
        #expect(await failure { try await restore(Self.text, on: silent) }?.localizedDescription == "The file changes the default character set of its database to create some of its code, "
            + "and the server does not say which one “shop” has, so it could not be put back. Nothing was changed.")
        #expect(silent.restored.isEmpty && !silent.statements.contains { $0.hasPrefix("CREATE") })
    }

    @Test(arguments: [
        "ALTER DATABASE `app` CHARACTER SET latin1 ENCRYPTION='N'", "ALTER DATABASE app READ ONLY = 1", "ALTER DATABASE app UPGRADE DATA DIRECTORY NAME", "ALTER SCHEMA app COLLATE 'a b'", "ALTER DATABASE app",
        "ALTER DATABASE app COLLATE latin1_bin /* \(String(repeating: "x", count: 9000)) */ READ ONLY = 1",
    ]) func otherChanges(statement: String) async throws {
        let server = try await restoreTarget()
        #expect(await failure { try await restore("CREATE TABLE a (id int);\n\(statement);\n", on: server) }?.localizedDescription
            == "Line 2: the file changes the database “app”, and this restore is only for “shop”. Nothing was changed.")
        #expect(server.isUntouched)
    }

    /// Then the file is for that database, and the advice of the error is right.
    @Test func aFileForThatDatabase() async throws {
        let server = try await restoreTarget()
        #expect(await failure { try await restore(Self.text + "USE `app`;\n", on: server) }?.localizedDescription.contains("without “--databases”") == true)
        #expect(server.isUntouched)
    }
}
