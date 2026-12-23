import DBCore
import Foundation

// How the window names what is behind a connection. Not all of them are a server with databases (D12).

extension ConnectionConfig {
    /// A file is opened, and there is nobody at the other end.
    var isFile: Bool { if case .file = endpoint { true } else { false } }

    /// How the user knows a database. A connection to a service is one, and SQLite calls every one of them `main`, which says nothing.
    func databaseLabel(_ name: String) -> String {
        guard service != nil else { return engine.databaseTitle(name) }
        return switch endpoint {
        case .file(let file): file.name
        case .bigQuery: placeName
        case .servers, .d1, .libSQL: self.name
        }
    }

    /// `Shop › orders`, or only the name when the rest would repeat it.
    func path(to database: String?) -> String {
        let place = service == nil ? database.map(engine.databaseTitle) : databaseLabel("")
        return [name, place == name ? nil : place].compactMap(\.self).joined(separator: " › ")
    }

    /// Under the name of the window. The menu next to it has the dataset, which the user can change, and the ID of a database in D1 says nothing to people.
    var windowSubtitle: String {
        switch endpoint {
        case .bigQuery(let place): place.project
        case .d1: serviceKind.displayName
        case .servers, .file, .libSQL: placeName
        }
    }

    /// Another program did not let go of it.
    var busyTitle: String { isFile ? "The file is busy" : "The database is busy" }

    /// What `SchemaCatalog.schemas` are called.
    var schemaNoun: (singular: String, plural: String) { engine == .bigquery ? ("Dataset", "Datasets") : ("Schema", "Schemas") }
}

extension DBValue {
    /// D1 rounds the integers that JavaScript cannot hold, and its driver marks them (D1-3). As a key or in a filter, one would find another row or
    /// none.
    var isApproximate: Bool { if case .decimal(let text) = self { text.hasPrefix("≈") } else { false } }

    static let approximateExplanation = "The service rounds whole numbers over 9,007,199,254,740,991, so these digits are not exact."
}

extension ResultSet {
    /// SQLite takes “≈9007199254740992” into a column of numbers as it is, so an `INSERT` would store it without a complaint.
    func checkIsExact() throws {
        guard rows.contains(where: { $0.contains(where: \.isApproximate) }) else { return }
        throw Failure("An INSERT would store other numbers", detail: "\(DBValue.approximateExplanation) Ask for the number as text, as in CAST(id AS TEXT), or use another format.")
    }
}
