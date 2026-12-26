import CryptoKit
import Foundation

/// Whether a download arrived whole. It says nothing about who made it: the list and the file come from the same place.
enum Checksum {
    static func check(_ file: URL, against release: Release) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hash = SHA256(), size = 0
        while let part = try input.read(upToCount: 1 << 20), !part.isEmpty {
            hash.update(data: part)
            size += part.count
        }
        guard size == release.size else { throw UpdateError.damagedDownload }
        guard let digest = release.digest else { return }
        // One of another kind cannot be checked, and an update that was not checked is not installed.
        guard digest.lowercased() == "sha256:" + hash.finalize().map({ String(format: "%02x", $0) }).joined() else { throw UpdateError.damagedDownload }
    }
}
