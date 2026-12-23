import Foundation

/// Received bytes that nobody read yet, kept as a queue of chunks so that large results are copied once, not shifted.
struct ReceiveBuffer {
    private var chunks: [Data] = []
    /// Index of the first live chunk; earlier ones are already empty.
    private var head = 0
    /// Bytes already taken from the first live chunk.
    private var offset = 0
    private(set) var count = 0
    /// Bytes from the front that were already searched for a line end, and the last of them.
    private var scanned = 0
    private var lastScanned: UInt8 = 0

    private static let smallChunk = 4096
    private static let coalescingLimit = 65536

    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        count += data.count
        // A peer that trickles tiny segments must not cost one allocation for each of them.
        if data.count < Self.smallChunk, chunks.count > head, chunks[chunks.count - 1].count < Self.coalescingLimit {
            chunks[chunks.count - 1].append(data)
        } else {
            chunks.append(data)
        }
    }

    /// Takes exactly `length` bytes, which must be available.
    mutating func take(_ length: Int) -> Data {
        precondition(length >= 0 && length <= count)
        guard length > 0 else { return Data() }
        scanned = 0
        lastScanned = 0
        count -= length
        if length <= chunks[head].count - offset { return takeFromHead(length) }
        var result = Data(capacity: length)
        while result.count < length {
            result.append(takeFromHead(min(length - result.count, chunks[head].count - offset)))
        }
        return result
    }

    /// Takes between 1 and `limit` bytes without joining chunks. The buffer must not be empty.
    mutating func takeSome(upTo limit: Int) -> Data {
        take(min(limit, chunks[head].count - offset))
    }

    /// Length of the first line without its CRLF, or `nil` if it is not complete. Resumes where the last search stopped.
    mutating func lineLength() -> Int? {
        var index = head
        var position = scanned + offset
        while index < chunks.count, position >= chunks[index].count {
            position -= chunks[index].count
            index += 1
        }
        while index < chunks.count {
            let chunk = chunks[index]
            let (found, last) = Self.findLineEnd(in: chunk, from: position, previous: lastScanned)
            if let found { return scanned + (found - position) - 1 }
            scanned += chunk.count - position
            lastScanned = last
            position = 0
            index += 1
        }
        return nil
    }

    /// Offset of the LF of the first CRLF at or after `start`, and the last byte of the chunk.
    private static func findLineEnd(in chunk: Data, from start: Int, previous: UInt8) -> (lineFeed: Int?, last: UInt8) {
        chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var position = start
            while position < bytes.count, let base = bytes.baseAddress,
                  let match = memchr(base + position, 0x0A, bytes.count - position) {
                let lineFeed = UnsafeRawPointer(match) - base
                if (lineFeed > start ? bytes[lineFeed - 1] : previous) == 0x0D { return (lineFeed, 0x0A) }
                position = lineFeed + 1
            }
            return (nil, bytes.last ?? previous)
        }
    }

    private mutating func takeFromHead(_ length: Int) -> Data {
        let chunk = chunks[head]
        let start = chunk.startIndex + offset
        let isWholeChunk = offset == 0 && length == chunk.count && chunk.startIndex == 0
        let result = isWholeChunk ? chunk : chunk.subdata(in: start..<(start + length))
        offset += length
        if offset == chunk.count { dropHead() }
        return result
    }

    private mutating func dropHead() {
        chunks[head] = Data()
        head += 1
        offset = 0
        if head == chunks.count {
            chunks.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64, head * 2 >= chunks.count {
            chunks.removeFirst(head)
            head = 0
        }
    }
}
