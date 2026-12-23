import Foundation

/// The functions that libpq calls to write large objects. “The function call sub-protocol allows the client to request a direct call of any
/// function that exists in the database's pg_proc system catalog.”
enum FakeLargeObjects {
    private static let functions = [("lo_open", 952), ("lo_close", 953), ("lo_creat", 957), ("lo_create", 715), ("lo_unlink", 964), ("loread", 954), ("lowrite", 955), ("lo_lseek", 956), ("lo_tell", 958)]

    /// The answer to the question of libpq about them. `nil` for any other one.
    static func answer(_ text: String) -> Reply? {
        guard text.hasPrefix("select proname, oid from pg_catalog.pg_proc") else { return nil }
        return .rows([FakeColumn("proname", 19), FakeColumn("oid", 26)], functions.map { [$0.0, "\($0.1)"] })
    }

    static func name(_ oid: Int) -> String? { functions.first { $0.1 == oid }?.0 }
}

extension FakeBackend {
    /// Function, formats, arguments with their length, and format of the result. The number of an open object is its own one.
    func callFunction(_ body: Fields) async throws {
        let function = FakeLargeObjects.name(body.int32())
        for _ in 0..<body.int16() { _ = body.int16() }
        let arguments = (0..<body.int16()).map { _ in body.take(body.int32()) }
        let first = arguments.first.map { Fields($0).int32() } ?? 0
        var result = 0
        switch function {
        case "lo_open", "lo_create": result = first
        case "lowrite":
            result = arguments[1].count
            record.update { $0.largeObjects[first, default: Data()] += arguments[1] }
        case "lo_close": break
        default: return try await sendError(code: "42883", message: "function does not exist")
        }
        try await send(Bytes.message("V", Bytes().int32(4).int32(result)))
    }
}
