import DBCore
import Foundation

/// Writes the parts of the file, in the form that `mysqldump` made usual, so that `mysql` and the tools that know that form can read it.
struct DumpScript {
    let output: DumpWriter
    /// What the statements before this point left in the session that restores the file.
    private var sqlMode = Self.sqlMode
    private var collation: String?
    private var timeZone = Self.timeZone

    /// A zero in an `AUTO_INCREMENT` column is a zero. Without strict modes, old values that are not valid any more can be written.
    private static let sqlMode = "NO_AUTO_VALUE_ON_ZERO"
    /// `TIMESTAMP` values are read and written in this one, so no change of hour can alter them.
    static let timeZone = "+00:00"

    init(output: DumpWriter) { self.output = output }

    // MARK: Start and end

    /// The address of the server is not in the file: whoever asked for the copy may not know it.
    mutating func begin(database: String, serverVersion: String, notes: [String]) throws {
        try output.write("""
            -- MySQL dump made by \(AppIdentity.appName) \(AppIdentity.version)
            --
            -- Database: \(database.printable)
            -- ------------------------------------------------------
            -- Server version\t\(serverVersion.printable)
            \(notes.map { "--\n-- \($0.printable)\n" }.joined())
            /*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
            /*!40101 SET @OLD_CHARACTER_SET_RESULTS=@@CHARACTER_SET_RESULTS */;
            /*!40101 SET @OLD_COLLATION_CONNECTION=@@COLLATION_CONNECTION */;
            /*!50503 SET NAMES utf8mb4 */;
            /*!40103 SET @OLD_TIME_ZONE=@@TIME_ZONE */;
            /*!40103 SET TIME_ZONE='\(Self.timeZone)' */;
            /*!40014 SET @OLD_UNIQUE_CHECKS=@@UNIQUE_CHECKS, UNIQUE_CHECKS=0 */;
            /*!40014 SET @OLD_FOREIGN_KEY_CHECKS=@@FOREIGN_KEY_CHECKS, FOREIGN_KEY_CHECKS=0 */;
            /*!40101 SET @OLD_SQL_MODE=@@SQL_MODE, SQL_MODE='\(Self.sqlMode)' */;
            /*!40111 SET @OLD_SQL_NOTES=@@SQL_NOTES, SQL_NOTES=0 */;

            """)
    }

    /// The last line tells whoever reads the file that nothing is missing.
    mutating func end() throws {
        try output.write("""

            /*!40103 SET TIME_ZONE=@OLD_TIME_ZONE */;
            /*!40101 SET SQL_MODE=@OLD_SQL_MODE */;
            /*!40014 SET FOREIGN_KEY_CHECKS=@OLD_FOREIGN_KEY_CHECKS */;
            /*!40014 SET UNIQUE_CHECKS=@OLD_UNIQUE_CHECKS */;
            /*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;
            /*!40101 SET CHARACTER_SET_RESULTS=@OLD_CHARACTER_SET_RESULTS */;
            /*!40101 SET COLLATION_CONNECTION=@OLD_COLLATION_CONNECTION */;
            /*!40111 SET SQL_NOTES=@OLD_SQL_NOTES */;

            -- Dump completed

            """)
        try output.flush()
    }

    // MARK: Statements

    /// A line end in a name would turn the rest of it into code.
    func title(_ text: String) throws { try output.write("\n--\n-- \(text.printable)\n--\n\n") }

    func statement(_ text: String) throws { try output.write(text + ";\n") }

    mutating func definition(_ definition: ObjectDefinition) throws {
        try title("Definition of \(definition.kind.rawValue.lowercased()) \(SQLDialect.mysql.quotedIdentifier(definition.name))")
        // The server writes tables and views itself, in the way that the usual mode reads.
        try use(sqlMode: definition.sqlMode, collation: definition.collation, timeZone: definition.timeZone)
        guard definition.kind.isCode else { return try statement(definition.text) }
        let delimiter = Self.delimiter(for: definition.text)
        // In a line of its own, because the text can end in a comment.
        try output.write("DELIMITER \(delimiter)\n\(definition.text)\n\(delimiter)\nDELIMITER ;\n")
    }

    /// Text goes in UTF-8, whatever the character set of the session that created the object. Its literals still get the one of
    /// `collation`, which is the one that they had.
    private mutating func use(sqlMode: String?, collation: String?, timeZone: String?) throws {
        let mode = sqlMode.map(Self.portable) ?? Self.sqlMode
        if mode != self.sqlMode {
            try statement("SET SQL_MODE=\(try SQLDialect.mysql.textLiteral(mode))")
            self.sqlMode = mode
        }
        if let collation, collation != self.collation {
            try statement("SET COLLATION_CONNECTION=\(collation)")
            self.collation = collation
        }
        if let timeZone, timeZone != self.timeZone {
            try statement("SET TIME_ZONE=\(try SQLDialect.mysql.textLiteral(timeZone))")
            self.timeZone = timeZone
        }
    }

    /// MySQL 8 refuses this mode of older versions, which only changed what `GRANT` did.
    private static func portable(_ mode: String) -> String { mode.split(separator: ",").filter { $0 != "NO_AUTO_CREATE_USER" }.joined(separator: ",") }

    /// One that the text does not have anywhere.
    private static func delimiter(for text: String) -> String {
        for candidate in [";;", "$$", "//"] where !text.utf8.contains(candidate.utf8) { return candidate }
        var number = 1
        while text.utf8.contains("//\(number)//".utf8) { number += 1 }
        return "//\(number)//"
    }
}
