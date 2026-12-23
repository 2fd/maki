import DBCore
import Foundation

/// A JSON object of the service. It is read key by key, because numbers of 64 bits come as strings, and nothing promises that a key is there.
///
/// Foundation refuses more than 512 levels of nesting, and nothing here follows a level that it does not know.
struct Reply {
    private let values: [String: Any]

    init(_ data: Data) throws(DBError) {
        guard let values = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw .protocolViolation("BigQuery sent an answer that is not complete, or that this app cannot read.")
        }
        self.values = values
    }

    private init(_ values: [String: Any]) { self.values = values }

    func text(_ key: String) -> String? { values[key] as? String }
    func flag(_ key: String) -> Bool { values[key] as? Bool ?? false }
    func integer(_ key: String) -> Int64? {
        if let text = values[key] as? String { return Int64(text) }
        return (values[key] as? NSNumber)?.int64Value
    }
    /// A quantity, which is never less than zero.
    func amount(_ key: String) -> Int64? { integer(key).map { max(0, $0) } }

    func has(_ key: String) -> Bool { values[key].map { !($0 is NSNull) } ?? false }
    func object(_ key: String) -> Reply? { (values[key] as? [String: Any]).map(Reply.init) }
    func objects(_ key: String) -> [Reply] { list(key).compactMap { ($0 as? [String: Any]).map(Reply.init) } }
    func list(_ key: String) -> [Any] { values[key] as? [Any] ?? [] }
}
