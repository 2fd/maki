import DBCore
import DBLanguage
import DBNet
import Foundation
import Synchronization

/// An SQL file during a restore. The session reads its statements, and the one that sends the rows of a `COPY` reads them; never both at once.
final class ScriptSource: Sendable {
    private let reader: Mutex<SQLScriptReader>

    init(_ input: DumpReader) throws { reader = Mutex(try SQLScriptReader(input, dialect: .postgres)) }

    /// Blocks while it reads the disk.
    func next() throws -> SQLScriptItem? { try reader.withLock { try $0.next() } }

    /// Bytes read so far.
    var offset: Int64 { reader.withLock { $0.offset } }
}

/// The rows of a `COPY … FROM STDIN`, from the file to the server. Only one piece is in memory: the next one waits until the network takes it.
final class CopyRows: Sendable {
    private struct State {
        var hasStarted = false
        var failure: DBError?
    }

    private let source: ScriptSource
    private let onProgress: @Sendable (Int64) -> Void
    private let state = Mutex(State())

    /// - Parameter onProgress: Gets the position in the file.
    init(_ source: ScriptSource, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.source = source
        self.onProgress = onProgress
    }

    /// Whether the server asked for them. If it did not, they are still in the file.
    var hasStarted: Bool { state.withLock { $0.hasStarted } }
    /// Why the file could not be read to the end of the rows.
    var failure: DBError? { state.withLock { $0.failure } }

    /// Never throws: the server is the one that says how it went. If the connection fails, its reader knows too.
    func send(to stream: ByteStream) async {
        state.withLock { $0.hasStarted = true }
        while true {
            let piece: Data?
            do {
                piece = try nextPiece()
            } catch {
                // Nobody waits for the rest when the task is cancelled.
                guard !Task.isCancelled else { return }
                state.withLock { $0.failure = error as? DBError ?? .file("The file could not be read.") }
                // Without this, the server would keep the rows that it already has.
                if let message = try? FrontendMessage.copyFail("the file could not be read") { try? await stream.write(message) }
                return
            }
            do {
                guard let piece else { return try await stream.write(FrontendMessage.copyDone) }
                try await stream.write(try FrontendMessage.copyData(piece))
            } catch {
                return
            }
            onProgress(source.offset)
        }
    }

    private func nextPiece() throws -> Data? {
        switch try source.next() {
        case .copyData(let piece): piece
        case .copyEnd: nil
        default: throw DBError.file("The file is cut: the rows of a COPY never end.")
        }
    }
}
