import DBCore
import Foundation

/// The loaded keys as a tree by `:` (KV-1). A group with a single element would add a click and no information, so the two become one.
struct KeyTree: Sendable {
    struct Node: Sendable, Identifiable {
        enum ID: Hashable, Sendable {
            /// The names under it start with this text and a `:`.
            case group(String)
            case key(Data)
        }

        let id: ID
        /// The part of the name that the groups above do not say.
        var title: String
        /// `nil` for a group.
        let key: LoadedKey?
        let children: [Node]
        let keyCount: Int
    }

    private(set) var roots: [Node] = []

    /// Names come from the server, and one with thousands of `:` must not make a tree as deep.
    static let maximumDepth = 16

    /// Thousands of keys take a while, so not on the main thread.
    @concurrent
    static func build(from keys: [LoadedKey]) async -> KeyTree { KeyTree(keys) }

    init(_ keys: [LoadedKey] = []) {
        roots = Self.nodes(keys.map { ($0.name.split(separator: ":", maxSplits: Self.maximumDepth, omittingEmptySubsequences: false)[...], $0) }, prefix: "")
    }

    private typealias Entry = (parts: ArraySlice<Substring>, key: LoadedKey)

    private static func nodes(_ entries: [Entry], prefix: String) -> [Node] {
        var groups: [Substring: [Entry]] = [:]
        var nodes: [Node] = []
        for entry in entries {
            if let part = entry.parts.first, entry.parts.count > 1 {
                groups[part, default: []].append((entry.parts.dropFirst(), entry.key))
            } else {
                nodes.append(Node(id: .key(entry.key.id), title: String(entry.parts.first ?? ""), key: entry.key, children: [], keyCount: 1))
            }
        }
        for (part, members) in groups {
            let path = prefix + part
            let children = self.nodes(members, prefix: path + ":")
            if children.count == 1, var only = children.first {
                only.title = "\(part):\(only.title)"
                nodes.append(only)
            } else {
                nodes.append(Node(id: .group(path), title: String(part), key: nil, children: children, keyCount: members.count))
            }
        }
        return nodes.sorted { NaturalOrder.isAscending($0.title, $1.title) }
    }

    /// One line of the list.
    struct Row: Sendable, Identifiable {
        let node: Node
        let level: Int
        var id: Node.ID { node.id }
    }

    /// What is on screen when only these groups are open.
    func rows(expanded: Set<String>) -> [Row] {
        var rows: [Row] = [], pending = roots.reversed().map { Row(node: $0, level: 0) }
        while let row = pending.popLast() {
            rows.append(row)
            if case .group(let path) = row.node.id, expanded.contains(path) { pending += row.node.children.reversed().map { Row(node: $0, level: row.level + 1) } }
        }
        return rows
    }

    /// All the groups, to open them at once.
    var groups: [String] {
        var found: [String] = [], pending = roots
        while let node = pending.popLast() {
            if case .group(let path) = node.id { found.append(path) }
            pending += node.children
        }
        return found
    }
}

/// `user:9` goes before `user:10`. The comparison of Foundation does the same, but too slowly for 100,000 names.
enum NaturalOrder {
    static func isAscending(_ left: String, _ right: String) -> Bool {
        var (first, second) = (left.utf8[...], right.utf8[...])
        while let a = first.first, let b = second.first {
            if isDigit(a), isDigit(b) {
                let (x, y) = (number(&first), number(&second))
                if x.count != y.count { return x.count < y.count }
                if !x.elementsEqual(y) { return x.lexicographicallyPrecedes(y) }
            } else {
                let (x, y) = (folded(a), folded(b))
                if x != y { return x < y }
                first.removeFirst()
                second.removeFirst()
            }
        }
        if first.isEmpty, second.isEmpty { return left.utf8.lexicographicallyPrecedes(right.utf8) }
        return first.isEmpty
    }

    private static func isDigit(_ byte: UInt8) -> Bool { (0x30...0x39).contains(byte) }
    private static func folded(_ byte: UInt8) -> UInt8 { (0x41...0x5A).contains(byte) ? byte | 0x20 : byte }

    /// Takes the digits at the start, and returns them without zeros on the left.
    private static func number(_ text: inout Substring.UTF8View) -> Substring.UTF8View {
        let digits = text.prefix(while: isDigit)
        text = text[digits.endIndex...]
        return digits.drop { $0 == 0x30 }
    }
}
