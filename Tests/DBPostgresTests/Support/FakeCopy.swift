import Foundation

extension FakeBackend {
    /// “The frontend should then send zero or more CopyData messages… In the event of a backend-detected error during copy-in mode, the
    /// backend will issue an ErrorResponse message”, and what arrives later is dropped.
    func copyRows(failsAfter limit: Int?, code: String, message: String, context: String) async throws -> Bool {
        let index = record.update { record in
            record.copied.append(Data())
            return record.copied.count - 1
        }
        try await send(Bytes.message("G", Bytes().int8(0).int16(1).int16(0)))
        while true {
            let (type, body) = try await readMessage()
            // As the server does: between two messages, and not while it waits for one.
            if cancelFlag.isRaised.load(ordering: .acquiring) { return try await sendCancelled() }
            switch type {
            case "d":
                let rows = body.rest()
                let count = record.update { record in
                    record.copied[index] += rows
                    record.largestPiece = max(record.largestPiece, rows.count)
                    return record.copied[index].count
                }
                guard let limit, count > limit else { continue }
                try await sendError(code: code, message: message, extra: context.isEmpty ? [:] : ["W": context])
                return false
            case "c":
                // What follows the mark of the end is nothing: `pg_dump` puts it in its archives too.
                let lines = record.update { record in
                    let rows = Data("\n".utf8) + record.copied[index]
                    if let end = rows.range(of: Data("\n\\.\n".utf8)) { record.copied[index] = Data(rows[..<end.lowerBound].dropFirst() + Data("\n".utf8)) }
                    return record.copied[index].count { $0 == 0x0A }
                }
                try await send(Bytes.message("C", Bytes().string("COPY \(lines)")))
                return true
            case "f":
                try await sendError(code: "57014", message: "COPY from stdin failed: \(body.string())")
                return false
            case "H", "S": continue
            default:
                try await sendError(code: "08P01", message: "unexpected message type during COPY from stdin")
                return false
            }
        }
    }
}
