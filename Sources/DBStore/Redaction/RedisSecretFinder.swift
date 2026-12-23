/// Finds credentials in Redis commands: the ones that log in or change the configuration, and values whose key or field
/// announces a secret.
enum RedisSecretFinder {
    private typealias Argument = ConsoleCommand.Argument

    static func scan(_ bytes: [UInt8], into found: inout FoundSecrets) {
        ConsoleReader.readEach(bytes) { reader in
            while let command = reader.next() {
                for secret in secrets(in: command, bytes: bytes) { found.add(secret.range, texts: [bytes[secret.range], secret.value[...]]) }
            }
        }
    }

    private static func secrets(in command: ConsoleCommand, bytes: [UInt8]) -> [Argument] {
        let arguments = command.arguments.dropFirst()
        switch command.name {
        case "auth":
            // `AUTH password` or `AUTH user password`; with any other count nothing says which one is the password.
            return Array(arguments.count == 2 ? arguments.suffix(1) : arguments)
        case "hello":
            return values(after: ["auth"], skipping: 1, in: arguments)
        case "migrate":
            return values(after: ["auth"], skipping: 0, in: arguments) + values(after: ["auth2"], skipping: 1, in: arguments)
        case "config", "sentinel":
            return arguments.indices.dropLast().filter { index in
                let parameter = arguments[index].lowercased
                return parameter.contains("pass") || parameter.contains("masterauth") || SecretNames.isSecret(parameter)
            }.map { arguments[$0 + 1] }
        case "acl":
            guard arguments.first?.lowercased == "setuser" else { return [] }
            // `>password`, `<password`, `#hash` and `!hash`. The mark stays so that the rule can still be read.
            return arguments.dropFirst(2).filter { $0.value.first.map("><#!".utf8.contains) == true }
                .map { argument in
                    guard bytes[argument.range.lowerBound] == argument.value.first else { return argument }
                    return Argument(range: argument.range.lowerBound + 1..<argument.range.upperBound, value: Array(argument.value.dropFirst()))
                }
        default: return storedSecrets(command.name, arguments)
        }
    }

    /// Values that a key or a field announces: `SET smtp_password hunter2`, `HSET user:7 password hunter2`.
    private static func storedSecrets(_ command: String, _ arguments: ArraySlice<Argument>) -> [Argument] {
        guard let key = arguments.first else { return [] }
        let values = arguments.dropFirst()
        switch command {
        case "mset", "msetnx": return pairs(in: arguments, SecretNames.isSecretKey)
        case "hset", "hmset", "hsetnx": return pairs(in: values) { SecretNames.isSecretKey(key.lowercased) || SecretNames.isSecret($0) }
        // Options go before the fields.
        case "hsetex", "xadd": return neighbors(in: values) { SecretNames.isSecretKey(key.lowercased) || SecretNames.isSecret($0) }
        case "json.set", "json.merge":
            guard let path = values.first else { return [] }
            return SecretNames.isSecretKey(key.lowercased) || SecretNames.isSecret(path.lowercased) ? Array(values.dropFirst()) : []
        case "set", "setnx", "getset", "append": return SecretNames.isSecretKey(key.lowercased) ? Array(values.prefix(1)) : []
        case "setex", "psetex", "setrange", "lset":
            // The last one if the number is missing.
            return SecretNames.isSecretKey(key.lowercased) ? Array(values.prefix(2).suffix(1)) : []
        case "lpush", "rpush", "lpushx", "rpushx", "linsert", "sadd", "zadd": return SecretNames.isSecretKey(key.lowercased) ? Array(values) : []
        default: return []
        }
    }

    /// The values of `name value name value…`.
    private static func pairs(in arguments: ArraySlice<Argument>, _ isSecret: (String) -> Bool) -> [Argument] {
        // One too many means that nobody knows which ones are the names.
        guard arguments.count.isMultiple(of: 2) else { return neighbors(in: arguments, isSecret) }
        return stride(from: arguments.startIndex, to: arguments.endIndex, by: 2).filter { isSecret(arguments[$0].lowercased) }.map { arguments[$0 + 1] }
    }

    private static func neighbors(in arguments: ArraySlice<Argument>, _ isSecret: (String) -> Bool) -> [Argument] {
        arguments.indices.dropLast().filter { isSecret(arguments[$0].lowercased) }.map { arguments[$0 + 1] }
    }

    private static func values(after options: Set<String>, skipping count: Int, in arguments: ArraySlice<Argument>) -> [Argument] {
        arguments.indices.filter { options.contains(arguments[$0].lowercased) }.compactMap { index in
            // With fewer arguments than expected, the last one is the closest to a password.
            let last = arguments.endIndex - 1
            return index == last ? nil : arguments[min(index + 1 + count, last)]
        }
    }
}
