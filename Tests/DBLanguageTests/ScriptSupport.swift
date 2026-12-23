import DBCore
import DBLanguage
import Foundation
import System
import Testing

/// A file with these bytes and no name.
func temporaryFile(_ bytes: Data) throws -> FileDescriptor {
    // `temporaryDirectory` ignores TMPDIR, the only folder that a sandbox may let us write.
    var template = Array("\(ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory())/script-XXXXXX".utf8CString)
    let number = mkstemp(&template)
    guard number >= 0 else { throw Errno(rawValue: errno) }
    unlink(template)
    let file = FileDescriptor(rawValue: number)
    try file.writeAll(bytes)
    return file
}

func withFile<Result>(_ bytes: Data, _ body: (DumpReader) throws -> Result) throws -> Result {
    let file = try temporaryFile(bytes)
    defer { try? file.close() }
    return try body(DumpReader(file))
}

/// An item without its position, for tables of expected results.
enum Piece: Hashable, CustomStringConvertible {
    case statement(String), copy(String), data(String), end, command(String), refused(String)

    var description: String {
        switch self {
        case .statement(let text): "statement(\(text.debugDescription))"
        case .copy(let text): "copy(\(text.debugDescription))"
        case .data(let text): "data(\(text.debugDescription))"
        case .end: "end"
        case .command(let name): "command(\(name.debugDescription))"
        case .refused(let name): "refused(\(name.debugDescription))"
        }
    }

    init(_ item: SQLScriptItem) {
        self = switch item {
        case .statement(let statement): .statement(String(decoding: statement.bytes, as: UTF8.self))
        case .copy(let statement): .copy(String(decoding: statement.bytes, as: UTF8.self))
        case .copyData(let data): .data(String(decoding: data, as: UTF8.self))
        case .copyEnd: .end
        case .clientCommand(let command): command.isAccepted ? .command(command.name) : .refused(command.name)
        }
    }
}

/// Everything in a script, with the pieces of each `COPY` joined, and the error at its end if there is one.
struct ScriptContent: Hashable {
    var items: [SQLScriptItem] = []
    var error: DBError?

    init(_ bytes: Data, _ dialect: SQLDialect, statementLimit: Int = SQLScriptReader.defaultStatementLimit, chunkSize: Int = 1 << 18) throws {
        self = try withFile(bytes) { input in
            var content = ScriptContent()
            do {
                var script = try SQLScriptReader(input, dialect: dialect, statementLimit: statementLimit, chunkSize: chunkSize)
                while let item = try script.next() { content.add(item) }
                #expect(script.offset == input.size)
            } catch let error as DBError {
                content.error = error
            }
            return content
        }
    }

    private init() {}

    private mutating func add(_ item: SQLScriptItem) {
        if case .copyData(let more) = item, case .copyData(let data)? = items.last {
            items[items.count - 1] = .copyData(data + more)
        } else {
            items.append(item)
        }
    }
}

func read(_ text: String, _ dialect: SQLDialect, chunkSize: Int = 1 << 18, sourceLocation: SourceLocation = #_sourceLocation) throws -> [Piece] {
    let content = try ScriptContent(Data(text.utf8), dialect, chunkSize: chunkSize)
    #expect(content.error == nil, sourceLocation: sourceLocation)
    return content.items.map(Piece.init)
}

func readError(_ text: String, _ dialect: SQLDialect) throws -> String? {
    guard case .file(let message)? = try ScriptContent(Data(text.utf8), dialect).error else { return nil }
    return message
}
