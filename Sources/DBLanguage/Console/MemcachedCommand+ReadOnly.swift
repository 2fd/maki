extension MemcachedCommand {
    /// Whether a read-only connection can run it (RO-5). Memcached has no read-only mode, so this list is the whole protection. The
    /// policy and the driver both use it: with two lists, the user approves commands that the driver then refuses.
    public var isReadOnly: Bool {
        switch self {
        case .get, .version, .metadump: true
        case .stats(let arguments): Self.isReadingStats(arguments)
        case .meta(let meta): meta.isReadOnly
        case .getAndTouch, .store, .delete, .increment, .decrement, .touch, .flushAll, .verbosity: false
        }
    }

    /// `stats reset`, `stats detail on|off` and `stats sizes_enable|sizes_disable` change the server.
    private static func isReadingStats(_ arguments: [String]) -> Bool {
        switch arguments.first {
        case nil: true
        case "settings", "items", "slabs", "sizes", "conns", "extstore": arguments.count == 1
        case "cachedump": true
        case "detail": arguments == ["detail", "dump"]
        default: false
        }
    }
}

extension MemcachedMeta {
    var isReadOnly: Bool {
        switch verb {
        case .noop: true
        case .debug: flags.allSatisfy { $0 == "b" }
        case .get: flags.allSatisfy(Self.isReadingFlag)
        case .set, .delete, .arithmetic: false
        }
    }

    /// `E`, `N`, `R` and `T` change the item, and letters added by newer servers are unknown. The server ignores `P` and `L`.
    private static func isReadingFlag(_ flag: String) -> Bool {
        guard let letter = flag.first else { return false }
        return "OCPL".contains(letter) || (flag.count == 1 && "bcfhklstuv".contains(letter))
    }
}
