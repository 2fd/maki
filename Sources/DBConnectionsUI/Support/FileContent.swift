import DBCore
import Foundation

/// A file that the user dropped or chose, told by its content. Nobody else decides which file the app opens.
enum FileContent: Sendable {
    /// SQLite. Only its path, because the driver opens it.
    case database(path: String)
    /// Whatever the parser of connection strings may read: `.env`, a key of Google, `wrangler.toml`.
    case text(String)
    /// PEM, DER or PKCS#12.
    case certificate(Data)

    static let maximumSize = 1 << 20
    private static let maximumTextSize = 1 << 16
    private static let databaseEndings: Set = ["db", "sqlite", "sqlite3", "db3", "s3db", "sl3", "sdb", "sqlitedb"]
    private static let certificateEndings: Set = ["pem", "crt", "cer", "der", "key", "p12", "pfx"]

    static func read(_ url: URL) async throws(DBError) -> FileContent {
        let data = try await data(of: url)
        let path = url.path(percentEncoded: false), ending = url.pathExtension.lowercased()
        if data.starts(with: Data("SQLite format 3\0".utf8)) || databaseEndings.contains(ending) || ["-wal", "-shm", "-journal"].contains(where: path.hasSuffix) {
            return .database(path: path)
        }
        if certificateEndings.contains(ending) || data.starts(with: Data("-----BEGIN ".utf8)) { return .certificate(data) }
        guard data.count <= maximumTextSize, !data.contains(0), let text = String(data: data, encoding: .utf8) else {
            throw .unsupported("This is not a SQLite database, nor a text with a connection. Drop a database file, the JSON key of a service account, or a file such as .env.")
        }
        return .text(text)
    }

    /// The start of the file, a little longer than what is allowed.
    static func data(of url: URL) async throws(DBError) -> Data {
        guard url.isFileURL else { throw .unsupported("This is not a file of this Mac.") }
        let path = url.path(percentEncoded: false)
        return try await away { Result { () throws(DBError) in try readStart(of: path) } }.get()
    }

    /// The connection with the file itself, also when the user chose a link to it.
    static func withoutLinks(_ config: ConnectionConfig) async -> ConnectionConfig {
        guard case .file(let file) = config.service else { return config }
        var config = config
        config.service = .file(await away { file.withoutLinks() })
        return config
    }

    /// Away from the main thread: the disk can be on the network.
    private static func away<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    private static func readStart(of path: String) throws(DBError) -> Data {
        // Without waiting for the other end of a pipe.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw .unsupported("The file could not be opened: \(String(cString: strerror(errno))).") }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG else {
            throw .unsupported(status.st_mode & S_IFMT == S_IFDIR ? "This is a folder. Choose a file." : "This is not a normal file.")
        }
        guard let data = try? file.read(upToCount: maximumSize + 1) ?? Data() else { throw .unsupported("The file could not be read.") }
        return data
    }
}
