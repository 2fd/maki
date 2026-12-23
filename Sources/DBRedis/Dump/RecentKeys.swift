import CryptoKit
import Foundation

/// The latest keys of a scan, to notice the ones that come again.
///
/// Redis repeats keys when it makes its table smaller in the middle of a scan: a bucket of the new table joins some of the old one, which
/// `SCAN` visits one after the other. So the repeated keys are among the latest ones, and remembering those is enough. Memory does not
/// depend on the size of the database: some 50 MB at most.
struct RecentKeys {
    private struct Digest: Hashable {
        let high: UInt64, low: UInt64
        init(_ key: Data) {
            (high, low) = SHA256.hash(data: key).withUnsafeBytes { ($0.load(as: UInt64.self), $0.load(fromByteOffset: 8, as: UInt64.self)) }
        }
    }

    private let capacity: Int
    private var latest: Set<Digest> = []
    private var older: Set<Digest> = []

    /// - Parameter capacity: Remembers at least this many keys, and at most twice as many.
    init(capacity: Int = 500_000) { self.capacity = capacity }

    /// False if the key is one of the latest.
    mutating func insert(_ key: Data) -> Bool {
        let digest = Digest(key)
        guard !latest.contains(digest), !older.contains(digest) else { return false }
        if latest.count >= capacity { (older, latest) = (latest, []) }
        latest.insert(digest)
        return true
    }
}
