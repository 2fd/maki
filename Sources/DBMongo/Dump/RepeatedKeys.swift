import DBCore
import DBLanguage
import Foundation

extension MongoDocument {
    /// Reads the JSON of an archive, where a document can have the same key twice: BSON allows it, some drivers write it, and `mongodump`
    /// copies it. The usual reader refuses it, because in the text of a person it is a mistake.
    init(archivedJSON text: String) throws {
        do {
            self = try MongoDocument(extendedJSON: text)
        } catch {
            var keys = RepeatedKeys()
            guard let renamed = keys.renamed(in: text) else { throw error }
            self = keys.restored(try MongoDocument(extendedJSON: renamed))
        }
    }
}

/// Gives the keys that an object already has a name of their own while the text is read.
private struct RepeatedKeys {
    /// Deeper than what the reader accepts.
    private static let maximumDepth = 200
    private static let quote = UInt8(ascii: "\""), escape = UInt8(ascii: "\\")

    /// Nobody can know it beforehand, so no file can use it.
    private let mark = UUID().uuidString
    /// Digits after the mark, always as many.
    private static let digits = 8
    private var count: UInt32 = 0

    /// `nil` when there are none, or when this is not JSON.
    mutating func renamed(in text: String) -> String? {
        let input = Array(text.utf8)
        var output: [UInt8] = [], position = 0, isKeyNext = false
        // The keys of each open object, and `nil` for an open array.
        var open: [Set<[UInt8]>?] = []
        output.reserveCapacity(input.count)
        while position < input.count {
            let byte = input[position]
            if byte == Self.quote {
                guard let end = Self.endOfString(input, at: position) else { return nil }
                let content = Array(input[position + 1..<end - 1])
                output.append(byte)
                if isKeyNext, open[open.count - 1]?.insert(Self.unescaped(content)).inserted == false { output += nextPrefix().utf8 }
                output += content
                output.append(byte)
                (position, isKeyNext) = (end, false)
                continue
            }
            switch byte {
            case UInt8(ascii: "{"): open.append([])
            case UInt8(ascii: "["): open.append(nil)
            case UInt8(ascii: "}"), UInt8(ascii: "]"): _ = open.popLast()
            default: break
            }
            guard open.count <= Self.maximumDepth else { return nil }
            if byte == UInt8(ascii: "{") || byte == UInt8(ascii: ",") {
                isKeyNext = open.last.map { $0 != nil } ?? false
            } else if byte > 0x20 {
                isKeyNext = false
            }
            output.append(byte)
            position += 1
        }
        return count > 0 ? String(decoding: output, as: UTF8.self) : nil
    }

    private mutating func nextPrefix() -> String {
        count += 1
        let number = String(count, radix: 16)
        return mark + String(repeating: "0", count: Self.digits - number.count) + number
    }

    /// After its closing quote, or `nil` when it has none.
    private static func endOfString(_ input: [UInt8], at start: Int) -> Int? {
        var position = start + 1
        while position < input.count, input[position] != quote { position += input[position] == escape ? 2 : 1 }
        return position < input.count ? position + 1 : nil
    }

    /// The same key can be written with escapes and without them.
    private static func unescaped(_ content: [UInt8]) -> [UInt8] {
        guard content.contains(escape), let key = try? MongoValue(extendedJSON: "\"\(String(decoding: content, as: UTF8.self))\"") else { return content }
        return key.stringValue.map { Array($0.utf8) } ?? content
    }

    /// Recursion is safe: the reader accepts a hundred levels.
    func restored(_ document: MongoDocument) -> MongoDocument {
        MongoDocument(document.map { field in
            // By bytes: the first letter of the key could be an accent, and join the mark.
            let key = field.key.utf8, isMarked = key.starts(with: mark.utf8)
            return .init(key: isMarked ? String(decoding: key.dropFirst(mark.utf8.count + Self.digits), as: UTF8.self) : field.key, value: restored(field.value))
        })
    }

    private func restored(_ value: MongoValue) -> MongoValue {
        switch value {
        case .document(let document): .document(restored(document))
        case .array(let elements): .array(elements.map(restored))
        case .javascriptWithScope(let code, let scope): .javascriptWithScope(code, scope: restored(scope))
        default: value
        }
    }
}
