/// Finds credentials in the values that Memcached commands store, when the key announces them.
enum MemcachedSecretFinder {
    private typealias Argument = ConsoleCommand.Argument

    static func scan(_ bytes: [UInt8], into found: inout FoundSecrets) {
        ConsoleReader.readEach(bytes) { reader in
            while let command = reader.next() {
                guard ["set", "add", "replace", "append", "prepend", "cas", "ms"].contains(command.name), command.arguments.count > 1,
                      SecretNames.isSecretKey(command.arguments[1].lowercased) else { continue }
                for value in values(of: command, reader: &reader) { found.add(value.range, texts: [bytes[value.range], value.value[...]]) }
            }
        }
    }

    /// `set key flags expiration [length] "value"`, or `ms key [length] flags "value"`.
    private static func values(of command: ConsoleCommand, reader: inout ConsoleReader) -> [Argument] {
        let arguments = command.arguments.dropFirst(2)
        let quoted = arguments.filter { "\"'".utf8.contains(reader.bytes[$0.range.lowerBound]) }
        guard quoted.isEmpty else { return quoted }
        let isMeta = command.name == "ms"
        // A value without quotes is a mistake, but it was typed.
        let typed = arguments.filter { !$0.value.allSatisfy((UInt8(ascii: "0")...UInt8(ascii: "9")).contains) }
        guard isMeta || typed.isEmpty else { return typed }
        // In the protocol itself, the value is in the next line and its length in this one.
        let length = arguments.dropFirst(isMeta ? 0 : 2)
        let block = reader.block(of: length.first.flatMap { Int(String(decoding: $0.value, as: UTF8.self)) } ?? 0)
        return block.isEmpty ? Array(length) : [Argument(range: block, value: Array(reader.bytes[block]))]
    }
}
