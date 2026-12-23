import DBCore
import Foundation

/// What a Memcached server says about itself. The numbers about items come from the keys, and the invented ones agree with each other.
struct DemoStatistics: Sendable {
    private typealias Row = (name: String, value: any CustomStringConvertible & Sendable)

    /// Items of about the same size, which share chunks of memory.
    private struct SlabClass {
        let id: Int, chunkSize: Int
        var items = 0, bytes = 0
        var chunksPerPage: Int { Self.pageSize / chunkSize }
        var pages: Int { (items + chunksPerPage - 1) / chunksPerPage }
        static let pageSize = 1_048_576
    }

    /// The header that the server keeps with each item.
    private static let itemOverhead = 56
    private static let hits = 4_821_906, misses = 312_480, evictions = 0

    private let classes: [SlabClass]
    private let itemCount: Int

    init(keyspace: DemoKeyspace) {
        // The chunks of Memcached grow by a quarter from one class to the next.
        var classes: [SlabClass] = [], size = 96
        while size < SlabClass.pageSize / 2 {
            classes.append(SlabClass(id: classes.count + 1, chunkSize: size))
            size = (size * 5 / 4 + 7) / 8 * 8
        }
        for (key, entry) in keyspace.entries {
            let bytes = key.count + entry.value.sizeBytes + Self.itemOverhead
            let index = classes.firstIndex { $0.chunkSize >= bytes } ?? classes.count - 1
            classes[index].items += 1
            classes[index].bytes += bytes
        }
        self.classes = classes.filter { $0.items > 0 }
        itemCount = keyspace.entries.count
    }

    /// `nil` for a topic without an answer of its own.
    func content(of topic: String?) -> ResultSet? {
        let rows: [Row]
        switch topic {
        case nil: rows = general
        case "items": rows = classes.flatMap(Self.items)
        case "slabs": rows = slabs
        case "settings": rows = Self.settings
        default: return nil
        }
        let columns = ["name", "value"].map { ResultColumn(name: $0, typeName: "string", kind: .text) }
        // The server writes every value as text.
        return ResultSet(columns: columns, rows: rows.map { [.text($0.name), .text($0.value.description)] })
    }

    private var usedBytes: Int { classes.reduce(0) { $0 + $1.bytes } }

    private var general: [Row] {
        [
            ("pid", 1), ("uptime", 1_641_600), ("time", Int(DemoClock.now.timeIntervalSince1970)), ("version", ServerInfo.demo(.memcached).version),
            ("pointer_size", 64), ("rusage_user", "412.806117"), ("rusage_system", "688.120934"), ("max_connections", 1_024), ("curr_connections", 12),
            ("total_connections", 90_412), ("rejected_connections", 0), ("connection_structures", 41), ("cmd_get", Self.hits + Self.misses),
            ("cmd_set", 318_204), ("cmd_flush", 0), ("cmd_touch", 20_116), ("get_hits", Self.hits), ("get_misses", Self.misses), ("get_expired", 9_340),
            ("delete_hits", 1_904), ("delete_misses", 377), ("touch_hits", 19_870), ("touch_misses", 246), ("bytes_read", 214_306_118),
            ("bytes_written", 1_690_442_071), ("limit_maxbytes", 67_108_864), ("accepting_conns", 1), ("threads", 4), ("hash_power_level", 16),
            ("hash_bytes", 524_288), ("bytes", usedBytes), ("curr_items", itemCount), ("total_items", 318_204), ("expired_unfetched", 6_218),
            ("evicted_unfetched", 0), ("evictions", Self.evictions), ("reclaimed", 8_015),
        ]
    }

    private static func items(of slab: SlabClass) -> [Row] {
        [("number", slab.items), ("age", 3_100 + slab.id * 37), ("mem_requested", slab.bytes), ("evicted", evictions), ("outofmemory", 0)]
            .map { ("items:\(slab.id):\($0)", $1) }
    }

    private var slabs: [Row] {
        classes.flatMap { slab in
            [("chunk_size", slab.chunkSize), ("chunks_per_page", slab.chunksPerPage), ("total_pages", slab.pages), ("total_chunks", slab.pages * slab.chunksPerPage),
             ("used_chunks", slab.items), ("free_chunks", slab.pages * slab.chunksPerPage - slab.items)].map { ("\(slab.id):\($0)", $1) }
        } + [("active_slabs", classes.count), ("total_malloced", classes.reduce(0) { $0 + $1.pages } * SlabClass.pageSize)]
    }

    private static let settings: [Row] = [
        ("maxbytes", 67_108_864), ("maxconns", 1_024), ("tcpport", Engine.memcached.defaultPort), ("udpport", 0), ("inter", "NULL"), ("verbosity", 0),
        ("evictions", "on"), ("growth_factor", "1.25"), ("chunk_size", 48), ("num_threads", 4), ("cas_enabled", "yes"), ("auth_enabled_sasl", "no"),
        ("item_size_max", 1_048_576), ("flush_enabled", "yes"), ("lru_crawler", "yes"), ("lru_maintainer_thread", "yes"), ("ssl_enabled", "no"),
    ]
}
