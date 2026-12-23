import DBCore
import DBLanguage

/// What the server says about a collection or a view, without looking at its documents.
struct CollectionShape: Sendable {
    enum Kind: Sendable {
        case collection, view
        /// It has no index on `_id`, and the server changes its documents only by their metadata:
        /// https://www.mongodb.com/docs/manual/core/timeseries/timeseries-limitations/
        case timeSeries
    }

    enum Indexes: Sendable {
        case known([MongoDocument])
        /// This user cannot read them.
        case refused
        /// The service has none.
        case unavailable
    }

    let name: String
    let kind: Kind
    /// `nil` when this user cannot read them.
    let options: MongoDocument?
    let indexes: Indexes
    let product: MongoProduct

    static func kind(of entry: MongoDocument) -> Kind {
        switch entry["type"]?.stringValue {
        case "view": .view
        case "timeseries": .timeSeries
        default: .collection
        }
    }

    /// Only these documents can be found again by their `_id`. Data Federation has no index on it, and changes nothing.
    var hasIdentity: Bool { kind == .collection && product != .dataFederation }

    /// What creates it, in mongosh syntax, and what this description lacks.
    var definition: String {
        guard product.chargesForReading else { return creation }
        return creation + "\n// The fields are not listed: \(product.rawValue) charges for each read. Open the collection to see its documents."
    }

    private var creation: String {
        var options = options ?? [:]
        if kind == .view {
            guard self.options != nil else { return "// This user has no permission to read the definition of the view." }
            let source = options["viewOn"]?.stringValue ?? "", pipeline = options["pipeline"] ?? []
            return "db.createView(\(MongoshText.quoted(name)), \(MongoshText.quoted(source)), \(MongoshText.value(pipeline)))"
        }
        // Internal identifier, not an option.
        options["uuid"] = nil
        var lines = self.options == nil ? ["// This user has no permission to read the options of the collection."] : []
        lines.append("db.createCollection(\(MongoshText.quoted(name))\(options.isEmpty ? "" : ", " + MongoshText.value(.document(options))))")
        switch indexes {
        case .known: break
        case .refused: lines.append("// This user has no permission to read the indexes.")
        case .unavailable: lines.append("// \(product.rawValue) has no indexes.")
        }
        lines += knownIndexes.compactMap { index in
            guard index["name"]?.stringValue != "_id_", let key = index["key"] else { return nil }
            let options = MongoDocument(index.filter { !["v", "key", "ns", "background"].contains($0.key) })
            return "\(MongoshText.collection(name)).createIndex(\(MongoshText.value(key)), \(MongoshText.value(.document(options))))"
        }
        return lines.joined(separator: "\n")
    }

    var knownIndexes: [MongoDocument] { if case .known(let indexes) = indexes { indexes } else { [] } }
}

extension IndexInfo {
    /// https://www.mongodb.com/docs/manual/reference/command/listIndexes/#output
    init?(_ index: MongoDocument) {
        guard let name = index["name"]?.stringValue, let key = index["key"]?.documentValue else { return nil }
        // Text indexes keep their fields apart: the key has internal names.
        let texts = (index["weights"]?.documentValue ?? [:]).map(\.key)
        let columns = key.flatMap { field in field.key == "_fts" ? texts : field.key == "_ftsx" ? [] : [field.key] }
        let isPrimary = name == "_id_"
        let partial = index["partialFilterExpression"]?.extendedJSON()
        self.init(name: name, columns: columns, isUnique: isPrimary || index["unique"] == .bool(true), isPrimary: isPrimary,
                  method: key.lazy.compactMap(\.value.stringValue).first ?? "btree",
                  predicate: partial ?? (index["sparse"] == .bool(true) ? "sparse" : nil))
    }
}
