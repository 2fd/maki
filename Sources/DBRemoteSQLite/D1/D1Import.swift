import CryptoKit
import DBCore
import DBLanguage
import DBNet
import DBSQLite
import Foundation

/// The import of D1: a file goes to a storage that D1 names, and then D1 runs it whole, or leaves the database as it was. Meanwhile, nobody can
/// use the database.
///
/// https://developers.cloudflare.com/d1/tutorials/import-to-d1-with-rest-api/
struct D1Import {
    let service: D1Service
    /// Only for the storage, which gets no token: the address has its own.
    let storage: any HTTPExchanging
    var pace = Duration.seconds(1)

    /// Where D1 asks to send the file.
    static let storageDomain = "r2.cloudflarestorage.com"

    private struct Order: Encodable {
        var action: String
        var etag: String?
        var filename: String?
        var current_bookmark: String?
    }

    private struct Progress {
        var isSuccess = true
        var status: String?
        var error: String?
        var filename: String?
        var uploadURL: String?
        var bookmark: String?

        init(_ reader: inout JSONReader) throws {
            try reader.object { reader, key in
                switch key {
                case "success": isSuccess = try reader.optionalFlag() ?? true
                case "status": status = try reader.optionalString()
                case "error": error = try reader.optionalString()
                case "filename": filename = try reader.optionalString()
                case "upload_url": uploadURL = try reader.optionalString()
                case "at_bookmark": bookmark = try reader.optionalString()
                default: try reader.skip()
                }
            }
        }
    }

    enum Ending { case complete, unconfirmed }

    /// - Returns: `.unconfirmed` if D1 forgot the import before it said how it ended.
    func run(_ file: Data) async throws -> Ending {
        let etag = Insecure.MD5.hash(data: file).map { String(format: "%02x", $0) }.joined()
        // D1 remembers the files that it got, and then this alone starts the import.
        var state = try await ask(Order(action: "init", etag: etag))
        if let address = state.uploadURL {
            guard let filename = state.filename else { throw DBError.protocolViolation("D1 did not say how to call the file. Nothing was changed.") }
            try await upload(file, to: address, etag: etag)
            state = try await ask(Order(action: "ingest", etag: etag, filename: filename))
        }
        return try await follow(state)
    }

    private func ask(_ order: Order, mayWrite: Bool = true) async throws -> Progress {
        try await service.call(.post, "import", body: order, mayWrite: mayWrite, timeout: nil) { try Progress(&$0) }
    }

    private func upload(_ file: Data, to address: String, etag: String) async throws {
        guard let url = URL(string: address) else { throw DBError.protocolViolation("D1 gave no valid address for the file. Nothing was changed.") }
        do {
            let response = try await storage.send(HTTPRequest(.put, url, body: file, timeout: .seconds(3600), responseLimit: 1 << 20))
            guard (200..<300).contains(response.status) else { throw DBError.connection("The storage of Cloudflare did not take the file (status \(response.status)).") }
            if let received = response.headers["etag"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")), received.lowercased() != etag {
                throw DBError.connection("The file did not arrive whole at the storage of Cloudflare.")
            }
        } catch {
            // Until D1 is told to read it, it is only a file.
            guard case .outcomeUnknown(let message) = error.asDBError else { throw error.asDBError.adding("Nothing was changed.") }
            throw DBError.connection(message).adding("Nothing was changed.")
        }
    }

    private func follow(_ first: Progress) async throws -> Ending {
        var state = first, failures = 0
        while true {
            if state.status == "complete" { return .complete }
            if state.status == "error" || !state.isSuccess {
                let message = state.error?.printable(limit: 2000) ?? "D1 did not say why."
                if message.localizedCaseInsensitiveContains("not currently importing") { return .unconfirmed }
                throw DBError.server(ServerError(message: "D1 could not import the file: \(message)")).adding("D1 undoes an import that fails.")
            }
            do {
                try await Task.sleep(for: pace)
                state = try await ask(Order(action: "poll", current_bookmark: state.bookmark), mayWrite: false)
                failures = 0
            } catch {
                let error = error.asDBError
                if case .server(let failure) = error, failure.message.localizedCaseInsensitiveContains("not currently importing") { return .unconfirmed }
                failures += 1
                // Asking again changes nothing.
                guard error != .cancelled, failures < 5 else {
                    throw DBError.outcomeUnknown("D1 goes on with the import, and this app stopped following it. Look at the database in some minutes.")
                }
            }
        }
    }
}

/// D1 takes no statement of more than 100,000 bytes, and a row can have two million. The long values of an `INSERT` go in parts to a table
/// that only lives during the import, and the statement takes them from there.
enum LongStatement {
    static let limit = 100_000
    static let table = "maki_restore_values"
    static let start = "CREATE TABLE \(table) (id INTEGER PRIMARY KEY, value BLOB)", end = "DROP TABLE \(table)"
    /// Bytes of a value in one statement, which has two digits for each.
    private static let part = 40_000

    /// `nil` if it is short enough as it is.
    /// - Throws: If its length is not in the values.
    static func split(_ text: String) throws -> [String]? {
        guard text.utf8.count > limit - 1_000 else { return nil }
        let tokens = SQLLexer.tokenize(text, dialect: .sqlite)
        guard let values = tokens.firstIndex(where: { $0.keyword == "VALUES" }) else { throw tooLong(text) }
        var size = text.utf8.count, chosen: [Int] = []
        let candidates = tokens.indices[values...].filter { ($0 > values) && (tokens[$0].kind == .string || tokens[$0].kind == .bitString) }
        for index in candidates.sorted(by: { tokens[$0].text.utf8.count > tokens[$1].text.utf8.count }) where size > limit / 2 {
            size -= tokens[index].text.utf8.count - 100
            chosen.append(index)
        }
        guard size <= limit / 2 else { throw tooLong(text) }

        var statements: [String] = [], short = tokens.map(\.text)
        for (id, index) in chosen.sorted().enumerated() {
            let isText = tokens[index].kind == .string
            let digits = isText ? Data(tokens[index].quotedText.utf8).hexadecimal : Array(tokens[index].text.utf8.dropFirst(2).dropLast())
            for start in stride(from: 0, to: max(1, digits.count), by: part * 2) {
                let piece = "X'\(String(decoding: digits[start..<min(start + part * 2, digits.count)], as: UTF8.self))'"
                statements.append(start == 0 ? "INSERT INTO \(table) VALUES (\(id), \(piece))" : "UPDATE \(table) SET value = CAST(value || \(piece) AS BLOB) WHERE id = \(id)")
            }
            short[index] = "(SELECT \(isText ? "CAST(value AS TEXT)" : "value") FROM \(table) WHERE id = \(id))"
        }
        return statements + [short.joined(), "DELETE FROM \(table)"]
    }

    private static func tooLong(_ text: String) -> DBError {
        .unsupported("This statement has \(byteCount(text.utf8.count)), and D1 takes \(byteCount(limit)) at most.")
    }
}

private extension Data {
    var hexadecimal: [UInt8] {
        let digits = Array("0123456789ABCDEF".utf8)
        return flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }
    }
}
