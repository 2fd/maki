import Foundation

/// The part of a URI after `://`, split even when the password has unescaped `@`, `/`, `?`, `#` or `:` (CON-3).
struct URIBody {
    var userinfo: Scalars?
    var hosts: [HostToken]
    var path: Scalars
    var query: Scalars
    var hasFragment: Bool
    /// More than one `@` leaves a valid host.
    var isAmbiguous: Bool

    private struct Candidate {
        /// First scalar of the host part.
        var start: Int
        /// Index of the `/`, `?` or `#` that ends the host part.
        var end: Int
        var hosts: [HostToken]
        /// The `@` that follows, if any.
        var nextSeparator: Int?
        var hasHost: Bool { hosts.contains { !$0.host.isEmpty || $0.isPlaceholder } }
    }

    init(_ text: Scalars) throws(HostList.Problem) {
        let separators = text.indices.filter { text[$0] == "@" }
        let starts = [text.startIndex] + separators.map { $0 + 1 }
        var candidates: [Candidate] = []
        var problem = HostList.Problem.host
        for (position, start) in starts.enumerated() {
            let next = position < separators.count ? separators[position] : nil
            let limit = next ?? text.endIndex
            let delimiter = text[start..<limit].firstIndex { $0 == "/" || $0 == "?" || $0 == "#" }
            // The host part runs into the next `@`, so this one is not the separator.
            if delimiter == nil, next != nil { continue }
            let end = delimiter ?? limit
            do {
                let hosts = try HostList.parse(text[start..<end])
                candidates.append(Candidate(start: start, end: end, hosts: hosts, nextSeparator: next))
            } catch {
                problem = error
            }
        }
        guard let last = candidates.last(where: \.hasHost) ?? candidates.last else { throw problem }

        // An `@` inside a query value (`?email=a@b.com`) is legal and does not separate anything. Otherwise the last one wins.
        let standard = candidates.first { candidate in
            candidate.nextSeparator.map { Self.isInsideQueryValue($0, of: text, after: candidate.end) } ?? false
        }
        let chosen = standard ?? last
        if standard != nil {
            isAmbiguous = last.start > chosen.start && (last.end < text.endIndex || last.hosts.contains { $0.port != nil })
        } else {
            isAmbiguous = candidates.count(where: \.hasHost) > 1
        }

        userinfo = chosen.start > text.startIndex ? text[..<(chosen.start - 1)] : nil
        hosts = chosen.hosts
        let tail = text[chosen.end...]
        let fragment = tail.firstIndex(of: "#")
        hasFragment = fragment != nil
        let meaningful = tail[..<(fragment ?? tail.endIndex)]
        let question = meaningful.firstIndex(of: "?") ?? meaningful.endIndex
        path = meaningful[..<question].dropFirst()
        query = meaningful[question...].dropFirst()
    }

    /// True when the text from `end` up to the `@` at `position` reads as `/path?key=value&key=value`.
    private static func isInsideQueryValue(_ position: Int, of text: Scalars, after end: Int) -> Bool {
        guard end < position, let question = text[end..<position].firstIndex(of: "?"), !text[end..<question].contains("#") else { return false }
        let query = text[(question + 1)..<position]
        guard !query.contains("#"), !query.contains("?") else { return false }
        return query.split(separator: "&", omittingEmptySubsequences: false).allSatisfy { pair in
            guard let equals = pair.firstIndex(of: "="), equals > pair.startIndex else { return false }
            return pair[..<equals].allSatisfy { $0.isASCIIAlphanumeric || "_-.".unicodeScalars.contains($0) }
        }
    }
}
