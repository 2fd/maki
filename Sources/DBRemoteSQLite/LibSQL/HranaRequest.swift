import DBCore

/// What a stream of Hrana 3 can be asked. https://github.com/tursodatabase/turso/blob/main/serverless/PROTOCOL.md
///
/// Values always go in the text of the statement, as literals of SQLite.
enum HranaRequest: Encodable, Sendable {
    case execute(String)
    case batch([HranaStep])
    case describe(String)
    case isAutocommit
    /// Has to be the last one.
    case close

    private enum CodingKeys: String, CodingKey { case type, stmt, batch, sql }
    private struct Batch: Encodable { let steps: [HranaStep] }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .execute(let sql):
            try container.encode("execute", forKey: .type)
            try container.encode(HranaStatement(sql: sql), forKey: .stmt)
        case .batch(let steps):
            try container.encode("batch", forKey: .type)
            try container.encode(Batch(steps: steps), forKey: .batch)
        case .describe(let sql):
            try container.encode("describe", forKey: .type)
            try container.encode(sql, forKey: .sql)
        case .isAutocommit: try container.encode("get_autocommit", forKey: .type)
        case .close: try container.encode("close", forKey: .type)
        }
    }
}

struct HranaStatement: Encodable, Sendable {
    let sql: String
    var want_rows = true
}

/// One statement of a group. The server goes on after a failure, so each one says when it can run.
struct HranaStep: Encodable, Sendable {
    var condition: HranaCondition?
    let stmt: HranaStatement
    init(_ sql: String, if condition: HranaCondition? = nil) { (self.condition, stmt) = (condition, HranaStatement(sql: sql)) }
}

indirect enum HranaCondition: Encodable, Sendable {
    /// Steps by number, from zero.
    case ok(Int)
    case not(HranaCondition)
    /// There is no transaction. Only in version 3.
    case isAutocommit

    static let isInTransaction = HranaCondition.not(.isAutocommit)

    private enum CodingKeys: String, CodingKey { case type, step, cond }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ok(let step):
            try container.encode("ok", forKey: .type)
            try container.encode(step, forKey: .step)
        case .not(let condition):
            try container.encode("not", forKey: .type)
            try container.encode(condition, forKey: .cond)
        case .isAutocommit: try container.encode("is_autocommit", forKey: .type)
        }
    }
}
