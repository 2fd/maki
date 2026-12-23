import DBCore
import Foundation

/// The demo shop: users, products, orders, order_items and views over them.
struct DemoShop {
    private let dialect: SQLDialect
    private var random = SeededGenerator(seed: 2_026)

    static func database(_ dialect: SQLDialect) -> DemoDatabase {
        var shop = DemoShop(dialect: dialect)
        let users = shop.users(), products = shop.products()
        let (orders, items) = shop.orders(users: users, products: products)
        var tables = [users, products, orders, items, shop.orderSummaries()]
        if dialect.demo.hasMaterializedViews { tables.append(shop.dailyRevenue()) }
        for index in tables.indices {
            tables[index].rows = tables[index].rows.map { $0.map(dialect.stored) }
            if dialect == .bigquery { tables[index].indexes = layout(of: tables[index]) }
        }
        return DemoDatabase(dialect: dialect, tables: tables)
    }

    private init(dialect: SQLDialect) { self.dialect = dialect }

    /// BigQuery has no indexes: it says how the rows are kept, and takes note of a key that nobody checks.
    private static func layout(of table: DemoTable) -> [IndexInfo] {
        let isPartitioned = table.ref.name == "orders"
        let parts = [IndexInfo(name: "partitions", columns: ["placed_at"], method: "partition by day"),
                     IndexInfo(name: "clustering", columns: ["status", "user_id"], method: "cluster")]
        return (isPartitioned ? parts : [])
            + table.indexes.filter(\.isPrimary).map { IndexInfo(name: "primary key", columns: $0.columns, method: "primary key, not enforced") }
    }

    // MARK: Tables

    private mutating func users() -> DemoTable {
        var table = DemoTable(ref: ref("users"), comment: "People with an account in the shop", columns: [
            column("id", .bigInteger, isPrimaryKey: true, default: .identity),
            column("public_id", .uuid, default: .uuid, comment: "Identifier used in URLs"),
            column("email", .varchar(255)),
            column("full_name", .varchar(120)),
            column("role", .enumeration(name: "user_role", values: ["customer", "support", "admin"]), default: .value(.text("customer"))),
            column("is_active", .boolean, default: .value(.bool(true))),
            column("preferences", .json, isNullable: true),
            column("last_login_at", .timestamp, isNullable: true),
            column("created_at", .timestamp, default: .now),
        ])
        table.indexes = [primaryKey("users", ["id"]), index("users", ["email"], isUnique: true), index("users", ["public_id"], isUnique: true)]
        let count = 140
        table.rows = (1...count).map { id in
            let first = ShopVocabulary.firstNames[(id - 1) % ShopVocabulary.firstNames.count]
            let last = ShopVocabulary.lastNames[(id * 7) % ShopVocabulary.lastNames.count]
            let created = DemoClock.ago(days: (count - id) * 5 + 130, seconds: random.int(0...80_000))
            let isActive = !random.chance(9)
            let language = random.pick(["en", "es", "pt", "de", "fr", "ja"])
            return [
                .int(Int64(id)), .text(random.uuid()), .text("\(slug(first)).\(slug(last))\(id)@example.com"), .text("\(first) \(last)"),
                .text(id <= 2 ? "admin" : id <= 8 ? "support" : "customer"), .bool(isActive),
                random.chance(20) ? .null : .json(#"{"theme": "\#(random.pick(["light", "dark", "system"]))", "language": "\#(language)", "newsletter": \#(random.chance(60))}"#),
                isActive && !random.chance(12) ? moment(DemoClock.ago(days: random.int(0...40), seconds: random.int(0...80_000))) : .null,
                moment(created),
            ]
        }
        table.lastIdentity = Int64(count)
        return table
    }

    private mutating func products() -> DemoTable {
        var table = DemoTable(ref: ref("products"), comment: nil, columns: [
            column("id", .bigInteger, isPrimaryKey: true, default: .identity),
            column("sku", .varchar(24)),
            column("name", .varchar(160)),
            column("description", .text, isNullable: true),
            column("category", .enumeration(name: "product_category", values: ShopVocabulary.categories.map(\.name))),
            column("price", .decimal(10, 2)),
            column("weight_kg", .decimal(8, 3), isNullable: true),
            column("stock", .integer, default: .value(.int(0))),
            column("attributes", .json, isNullable: true),
            column("thumbnail", .binary, isNullable: true, comment: "First bytes of the image"),
            column("discontinued_at", .timestamp, isNullable: true),
            column("updated_at", .timestamp, default: .now),
        ])
        table.indexes = [primaryKey("products", ["id"]), index("products", ["sku"], isUnique: true), index("products", ["category", "price"])]
        for category in ShopVocabulary.categories {
            for item in category.items {
                for color in ShopVocabulary.colors.prefix(random.int(2...4)) {
                    let id = table.rows.count + 1
                    table.rows.append([
                        .int(Int64(id)), .text("\(category.code)-\(String(1_000 + id).suffix(3))-\(color.prefix(3).uppercased())"), .text("\(item) \(color)"),
                        random.chance(15) ? .null : .text(random.pick(ShopVocabulary.descriptions).replacing("%", with: item)),
                        .text(category.name), cents(random.int(4...180) * 100 + random.pick([0, 50, 90, 99])),
                        random.chance(10) ? .null : .decimal("\(random.int(0...6)).\(String(1_000 + random.int(50...999)).suffix(3))"),
                        .int(Int64(random.chance(12) ? 0 : random.int(3...480))),
                        .json(#"{"color": "\#(color.lowercased())", "materials": ["\#(random.pick(ShopVocabulary.materials))"], "warranty_months": \#(random.pick([6, 12, 24]))}"#),
                        // PNG signature and header.
                        random.chance(25) ? .null : .bytes(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0x0D, 0x49, 0x48, 0x44, 0x52] + random.bytes(16))),
                        random.chance(8) ? moment(DemoClock.ago(days: random.int(10...200))) : .null,
                        moment(DemoClock.ago(days: random.int(0...60), seconds: random.int(0...80_000))),
                    ])
                }
            }
        }
        table.lastIdentity = Int64(table.rows.count)
        return table
    }

    private mutating func orders(users: DemoTable, products: DemoTable) -> (orders: DemoTable, items: DemoTable) {
        var orders = DemoTable(ref: ref("orders"), comment: "One row per checkout", columns: [
            column("id", .bigInteger, isPrimaryKey: true, default: .identity),
            column("order_number", .varchar(20)),
            column("user_id", .bigInteger),
            column("status", .enumeration(name: "order_status", values: Self.statuses), default: .value(.text("pending"))),
            column("total", .decimal(12, 2)),
            column("currency", .char(3), default: .value(.text("EUR"))),
            column("shipping_address", .json),
            column("notes", .text, isNullable: true),
            column("placed_at", .timestamp, default: .now),
            column("shipped_at", .timestamp, isNullable: true),
        ])
        orders.indexes = [primaryKey("orders", ["id"]), index("orders", ["order_number"], isUnique: true), index("orders", ["user_id"]),
                          index("orders", ["status", "placed_at"])]
        orders.foreignKeys = [foreignKey("orders", "user_id", to: "users", onDelete: "RESTRICT")]

        var items = DemoTable(ref: ref("order_items"), comment: nil, columns: [
            column("order_id", .bigInteger, isPrimaryKey: true),
            column("line", .integer, isPrimaryKey: true),
            column("product_id", .bigInteger),
            column("quantity", .integer, default: .value(.int(1))),
            column("unit_price", .decimal(10, 2)),
            column("discount", .decimal(10, 2), isNullable: true),
        ])
        items.indexes = [primaryKey("order_items", ["order_id", "line"]), index("order_items", ["product_id"])]
        items.foreignKeys = [foreignKey("order_items", "order_id", to: "orders", onDelete: "CASCADE"),
                             foreignKey("order_items", "product_id", to: "products", onDelete: "RESTRICT")]

        let count = 420
        for id in 1...count {
            let hours = (count - id) * 7
            let placed = DemoClock.ago(hours: hours, seconds: random.int(60...20_000))
            var total = 0
            for line in 1...random.pick([1, 1, 2, 2, 3, 4, 5]) {
                let product = products.rows[random.int(0...(products.rows.count - 1))]
                let price = Self.cents(in: product[5]), quantity = random.pick([1, 1, 1, 2, 3])
                let discount = random.chance(18) ? price * quantity / 10 : 0
                total += price * quantity - discount
                items.rows.append([.int(Int64(id)), .int(Int64(line)), product[0], .int(Int64(quantity)), product[5], discount > 0 ? cents(discount) : .null])
            }
            let status = random.chance(8) ? "cancelled" : hours < 24 ? "pending" : hours < 72 ? "paid" : hours < 170 ? "shipped" : random.chance(5) ? "refunded" : "delivered"
            let hasShipped = ["shipped", "delivered", "refunded"].contains(status)
            let place = random.pick(ShopVocabulary.places)
            orders.rows.append([
                .int(Int64(id)), .text("SO-2026-\(String(10_000 + id).suffix(4))"), .int(Int64(random.int(1...users.rows.count))), .text(status), cents(total),
                .text(place.currency), .json(#"{"street": "\#(random.int(1...240)) \#(place.street)", "city": "\#(place.city)", "country": "\#(place.country)"}"#),
                // Both NULL and empty text, which the grid must tell apart (DAT-1).
                random.chance(70) ? .null : .text(random.pick(ShopVocabulary.notes)), moment(placed),
                hasShipped ? moment(placed.addingTimeInterval(Double(random.int(20_000...160_000)))) : .null,
            ])
        }
        orders.lastIdentity = Int64(count)
        return (orders, items)
    }

    static let statuses = ["pending", "paid", "shipped", "delivered", "cancelled", "refunded"]

    // MARK: Views

    private func orderSummaries() -> DemoTable {
        var table = DemoTable(ref: ref("order_summaries", kind: .view), comment: "Orders with their customer", columns: [
            column("order_id", .bigInteger, isNullable: true),
            column("order_number", .varchar(20), isNullable: true),
            column("customer", .varchar(120), isNullable: true),
            column("email", .varchar(255), isNullable: true),
            column("items", .bigInteger, isNullable: true),
            column("total", .decimal(12, 2), isNullable: true),
            column("status", .enumeration(name: "order_status", values: Self.statuses), isNullable: true),
            column("placed_at", .timestamp, isNullable: true),
        ])
        table.view = DemoTable.View(definition: """
        SELECT o.id AS order_id, o.order_number, u.full_name AS customer, u.email,
               count(i.line) AS items, o.total, o.status, o.placed_at
          FROM \(source("orders")) o
          JOIN \(source("users")) u ON u.id = o.user_id
          LEFT JOIN \(source("order_items")) i ON i.order_id = o.id
         GROUP BY \(dialect == .bigquery ? "ALL" : "o.id, u.id")
        """) { database in
            let users = Dictionary(database.rows(named: "users").map { ($0[0], $0) }) { first, _ in first }
            let itemCounts = Dictionary(database.rows(named: "order_items").map { ($0[0], 1) }, uniquingKeysWith: +)
            return database.rows(named: "orders").map { order in
                let user = users[order[2]]
                return [order[0], order[1], user?[3] ?? .null, user?[2] ?? .null, .int(Int64(itemCounts[order[0]] ?? 0)), order[4], order[3], order[8]]
            }
        }
        return table
    }

    private func dailyRevenue() -> DemoTable {
        var table = DemoTable(ref: ObjectRef(schema: "analytics", name: "daily_revenue", kind: .materializedView), comment: nil, columns: [
            column("day", .date, isNullable: true),
            column("orders", .bigInteger, isNullable: true),
            column("revenue", .decimal(12, 2), isNullable: true),
        ])
        table.indexes = [IndexInfo(name: "daily_revenue_day_idx", columns: ["day"], isUnique: true, method: "btree")]
        table.view = DemoTable.View(definition: """
        SELECT \(dialect == .bigquery ? "DATE(placed_at)" : "placed_at::date") AS day, count(*) AS orders, sum(total) AS revenue
          FROM \(dialect.demo.mainSchema ?? "").orders
         WHERE status NOT IN ('cancelled', 'refunded')
         GROUP BY 1
        """) { database in
            let counted = database.rows(named: "orders").filter { $0[3] != .text("cancelled") && $0[3] != .text("refunded") }
            return Dictionary(grouping: counted) { $0[8].displayText?.prefix(10).description ?? "" }
                .sorted { $0.key < $1.key }
                .map { day, orders in [.temporal(day), .int(Int64(orders.count)), Self.money(Self.sum(orders.map { $0[4] }))] }
        }
        return table
    }

    // MARK: Pieces

    /// A table in the text of a view. BigQuery has no schema to look in by itself.
    private func source(_ table: String) -> String { dialect == .bigquery ? "shop.\(table)" : table }

    private func ref(_ name: String, kind: ObjectKind = .table) -> ObjectRef {
        ObjectRef(schema: dialect.demo.mainSchema, name: name, kind: kind)
    }

    private func column(_ name: String, _ type: DemoType, isNullable: Bool = false, isPrimaryKey: Bool = false, default fallback: DemoDefault? = nil,
                        comment: String? = nil) -> DemoColumn {
        DemoColumn(name, type, dialect, isNullable: isNullable, isPrimaryKey: isPrimaryKey, default: fallback, comment: comment)
    }

    private func primaryKeyName(of table: String) -> String {
        switch dialect {
        case .postgres, .bigquery: "\(table)_pkey"
        case .mysql: "PRIMARY"
        case .sqlite: "sqlite_autoindex_\(table)_1"
        }
    }

    private func primaryKey(_ table: String, _ columns: [String]) -> IndexInfo {
        IndexInfo(name: primaryKeyName(of: table), columns: columns, isUnique: true, isPrimary: true, method: "btree")
    }

    private func index(_ table: String, _ columns: [String], isUnique: Bool = false) -> IndexInfo {
        IndexInfo(name: ([table] + columns + [isUnique ? "key" : "idx"]).joined(separator: "_"), columns: columns, isUnique: isUnique, method: "btree")
    }

    private func foreignKey(_ table: String, _ column: String, to target: String, onDelete: String) -> ForeignKeyInfo {
        ForeignKeyInfo(name: "\(table)_\(column)_fkey", columns: [column], target: ref(target), targetColumns: ["id"], onUpdate: "NO ACTION", onDelete: onDelete)
    }

    private func moment(_ date: Date) -> DBValue { .temporal(dialect.timestamp(date)) }
    private func cents(_ amount: Int) -> DBValue { Self.money(Decimal(amount) / 100) }

    private static func cents(in value: DBValue) -> Int { NSDecimalNumber(decimal: sum([value]) * 100).intValue }

    static func sum(_ values: [DBValue]) -> Decimal {
        values.reduce(0) { $0 + (Decimal(string: $1.displayText ?? "", locale: Locale(identifier: "en_US_POSIX")) ?? 0) }
    }

    /// Always two decimals, as a `numeric(12,2)` prints them.
    static func money(_ amount: Decimal) -> DBValue {
        .decimal(amount.formatted(.number.precision(.fractionLength(2)).grouping(.never).locale(Locale(identifier: "en_US_POSIX"))))
    }

    /// `Zoë` → `zoe`
    private func slug(_ name: String) -> String { ConnectionAlias.slugify(name) }
}
