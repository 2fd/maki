/// BSON documents one after the other, as messages and archives store them. What is inside them is never read, so a copy has
/// the same bytes as the original.
struct RawDocuments: Sendable, Hashable {
    /// Of an empty document: its length and the final zero.
    static let minimumSize = 5

    private(set) var bytes: [UInt8] = []
    private(set) var count = 0

    /// - Parameter document: With its length and its end mark already checked.
    mutating func append(_ document: ArraySlice<UInt8>) {
        bytes.append(contentsOf: document)
        count += 1
    }

    mutating func reserveCapacity(_ size: Int) { bytes.reserveCapacity(size) }

    /// Only the documents in these positions.
    func selecting(_ positions: Set<Int>) -> RawDocuments {
        var selection = RawDocuments(), start = 0
        for position in 0..<count {
            let end = start + Self.length(bytes[start...])
            if positions.contains(position) { selection.append(bytes[start..<end]) }
            start = end
        }
        return selection
    }

    /// The first four bytes. The caller checks that they are there.
    static func length(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.withUnsafeBytes { Int(Int32(littleEndian: $0.loadUnaligned(as: Int32.self))) }
    }
}
