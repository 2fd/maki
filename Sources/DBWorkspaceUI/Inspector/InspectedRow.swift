import DBCore
import DBDesign
import Observation

/// One row as a list of fields, for the inspector (WIN-6). A row of a table or of a query result.
struct InspectedRow: Equatable {
    /// As the grid numbers it.
    var number: Int
    var status: GridRowStatus?
    var fields: [InspectedField]
}

extension InspectedRow {
    /// A row that is only read.
    init(number: Int, values: ResultRow, columns: [ResultColumn]) {
        self.init(number: number, fields: columns.enumerated().map { index, column in
            InspectedField(index: index, column: ColumnInfo(name: column.name, typeName: column.typeName, kind: column.kind), value: index < values.count ? values[index] : .null)
        })
    }
}

struct InspectedField: Equatable, Identifiable {
    /// Position in the row: two columns of a query can have the same name.
    var index: Int
    var column: ColumnInfo
    var value: DBValue
    var isEditable = false
    var isEdited = false
    /// A new row without a value here: the server chooses it.
    var isServerDefault = false
    /// The document does not have this field, which is not the same as having it with a null.
    var isAbsent = false
    var id: Int { index }

    /// Values that do not fit in a field: they are only read, in a larger view.
    var isLong: Bool {
        switch value {
        case .text(let text), .json(let text), .decimal(let text), .temporal(let text): text.utf8.count > Self.maximumEditable
        case .bytes(let data): data.count > Self.maximumEditable / 2
        case .null, .bool, .int, .uint, .double: false
        }
    }
    /// A longer text would stop the window while it is laid out in a text field.
    static let maximumEditable = 20_000
}

/// What is typed in the inspector and not taken in yet, by field.
@MainActor @Observable
final class FieldDrafts {
    private(set) var texts: [Int: String] = [:]
    private(set) var errors: [Int: String] = [:]

    var isEmpty: Bool { texts.isEmpty }

    func write(_ text: String, in field: Int) {
        texts[field] = text
        errors[field] = nil
    }

    func discard(_ field: Int) {
        texts[field] = nil
        errors[field] = nil
    }

    func reset() { (texts, errors) = ([:], [:]) }

    /// Hands over the text of one field. If `save` throws, the text stays with the message.
    @discardableResult
    func commit(_ field: Int, _ save: (Int, String) throws -> Void) -> Bool {
        guard let text = texts[field] else { return true }
        do {
            try save(field, text)
            discard(field)
            return true
        } catch {
            errors[field] = error.localizedDescription
            return false
        }
    }

    func commitAll(_ save: (Int, String) throws -> Void) -> Bool {
        texts.keys.sorted().map { commit($0, save) }.allSatisfy(\.self)
    }
}
