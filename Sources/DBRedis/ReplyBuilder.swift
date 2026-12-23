import DBCore
import Foundation

/// One reply with what was kept of it.
struct RedisReply: Sendable, Hashable {
    enum Cut: Sendable, Hashable {
        /// There are more rows than asked for.
        case rows
        /// The rest of the outermost level did not fit in the memory limit.
        case memory
        /// Not even one element fits in the memory limit.
        case everything
    }

    var value: RESPValue
    var cut: Cut?

    /// Throws when the reply is an error or could not be kept.
    func get(position: Int? = nil) throws(DBError) -> RESPValue {
        if cut == .everything {
            throw .unsupported("The reply is larger than \(ReplyBuilder.maximumBytes >> 20) MB. Ask for a part of it, for example with GETRANGE.")
        }
        if case .error(let error) = value { throw error.serverError(position: position) }
        return value
    }
}

/// Turns the tokens of one reply into a value, dropping attributes and whatever is over the limits (ENG-5).
struct ReplyBuilder {
    /// Bytes kept for one reply, counting what each element costs in memory.
    static let maximumBytes = 128 << 20
    private static let costPerElement = 48
    /// What a value counts towards a memory limit, without the elements inside it.
    static func cost(of value: RESPValue) -> Int { costPerElement + value.payloadSize }

    /// Rows to keep of the outermost level.
    private let rowLimit: Int?
    /// Items of an array that make one row. An entry of a map always takes two.
    private let itemsPerRow: Int
    private let byteLimit: Int
    private var stack: [Frame] = []
    private var keptBytes = 0
    /// Open levels that are being dropped.
    private var skippedLevels = 0
    /// Set once the rest of the outermost level is being dropped.
    private var cut: RedisReply.Cut?

    private struct Frame {
        let kind: RESPParser.Aggregate
        var items: [RESPValue] = []
    }

    init(rowLimit: Int? = nil, itemsPerRow: Int = 1, byteLimit: Int = maximumBytes) {
        self.rowLimit = rowLimit.map { max(0, $0) }
        self.itemsPerRow = itemsPerRow
        self.byteLimit = byteLimit
    }

    /// Strings read now would be thrown away.
    var isDiscarding: Bool { cut != nil || skippedLevels > 0 || isFull }
    /// The outermost level has all the rows asked for, though it may have no more.
    private var isFull: Bool {
        guard let rowLimit, stack.count == 1 else { return false }
        return stack[0].items.count / (stack[0].kind == .map ? 2 : itemsPerRow) >= rowLimit
    }

    /// The reply, once its last token arrives.
    mutating func add(_ token: RESPParser.Token) -> RedisReply? {
        if skippedLevels > 0 {
            switch token {
            case .open: skippedLevels += 1
            case .close: skippedLevels -= 1
            case .value, .skipped, .part: break
            }
            return nil
        }
        if cut != nil, stack.count == 1, token != .close {
            if case .open = token { skippedLevels = 1 }
            return nil
        }
        switch token {
        case .open(let kind):
            // Attributes describe the next element and are not one. Pushes never get here.
            guard kind == .list || kind == .map else {
                skippedLevels = 1
                return nil
            }
            guard hasRoom(for: 0) else {
                skippedLevels += 1
                return nil
            }
            stack.append(Frame(kind: kind))
            return nil
        case .close:
            guard let frame = stack.popLast() else { return nil }
            return stack.isEmpty ? finished(frame) : place(Self.value(of: frame))
        case .skipped:
            // With all the rows in place strings are skipped whatever their size.
            guard !isFull else {
                cut = .rows
                return nil
            }
            exceed()
            return stack.isEmpty ? RedisReply(value: .null, cut: .everything) : nil
        // Only for who reads token by token.
        case .part: return nil
        case .value(let value):
            return hasRoom(for: value.payloadSize) ? place(value) : nil
        }
    }

    /// What was kept so far, for a reply whose end nobody will read.
    mutating func abandon() -> RedisReply {
        guard let frame = stack.first else { return RedisReply(value: .null, cut: .everything) }
        // What was arriving is either one row too many or an element that is too large.
        cut = cut ?? (isFull ? .rows : .memory)
        stack = []
        return finished(frame)
    }

    private func finished(_ frame: Frame) -> RedisReply {
        let value = Self.value(of: frame)
        return RedisReply(value: value, cut: cut == .memory && frame.items.isEmpty ? .everything : cut)
    }

    private static func value(of frame: Frame) -> RESPValue {
        guard frame.kind == .map else { return .list(frame.items) }
        return .map(frame.items.count.isMultiple(of: 2) ? frame.items : frame.items.dropLast())
    }

    private mutating func place(_ value: RESPValue) -> RedisReply? {
        guard let last = stack.indices.last else { return RedisReply(value: value) }
        stack[last].items.append(value)
        return nil
    }

    /// Makes room for one more element, or cuts the reply when it is over a limit.
    private mutating func hasRoom(for payload: Int) -> Bool {
        guard !stack.isEmpty else { return true }
        guard !isFull else {
            cut = .rows
            return false
        }
        keptBytes += Self.costPerElement + payload
        guard keptBytes <= byteLimit else {
            exceed()
            return false
        }
        return true
    }

    /// Drops the element of the outermost level that is being read, and everything after it.
    private mutating func exceed() {
        guard !stack.isEmpty else { return }
        cut = .memory
        skippedLevels = stack.count - 1
        stack.removeLast(skippedLevels)
    }
}

private extension RESPValue {
    var payloadSize: Int {
        switch self {
        case .string(let data): data.count
        case .status(let text), .double(let text), .bigNumber(let text): text.utf8.count
        case .error(let error): error.message.utf8.count
        case .null, .bool, .integer, .list, .map: 0
        }
    }
}
