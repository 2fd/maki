import DBAgent
import DBCore
import DBPolicy
import Foundation
import Testing
@testable import DBApprovalUI

/// What the panel says about a request (APR-2, APR-4).
struct ContentTests {
    private func content(_ statement: String, on connection: ConnectionConfig = makeConnection(access: .readWrite)) -> ApprovalContent {
        ApprovalContent(makeRequest(.query(statement: statement), on: connection))
    }

    @Test(arguments: [
        ([AppIdentity.cliName, "zsh", "claude", "zsh", "Terminal"], "claude", "claude › zsh › Terminal"),
        ([AppIdentity.cliName, "claude"], "claude", nil),
        ([AppIdentity.cliName, "zsh", "Terminal"], "Terminal", nil),
        ([AppIdentity.cliName, "bash deploy.sh", "zsh"], "bash deploy.sh", "bash deploy.sh › zsh"),
        ([AppIdentity.cliName, "zsh"], "zsh", nil),
        ([AppIdentity.cliName], AppIdentity.cliName, nil),
        (["curl", "zsh", "Terminal"], "curl", "curl › zsh › Terminal"),
        ([], "An unknown process", nil),
    ] as [([String], String, String?)])
    func theRequesterIsTheProgramThatMatters(_ names: [String], _ name: String, _ chain: String?) {
        let requester = Requester(makePeer(names))
        #expect(requester.name == name)
        #expect(requester.chain == chain)
        #expect(requester.fullChain == names.joined(separator: " › "))
        #expect(requester.outermost?.name == names.last)
    }

    @Test func readsHaveNoEffectAndNoWarnings() {
        let content = content("SELECT * FROM orders")
        #expect(content.effect == nil)
        #expect(content.warnings.isEmpty)
    }

    @Test func effectsHaveATitle() {
        #expect(content("UPDATE orders SET a = 1 WHERE id = 2").effect?.title == "Writes data")
        #expect(content("DELETE FROM orders").effect == .init(title: "Can destroy data", tone: .danger))
        #expect(content("CREATE TABLE a (id int)").effect?.title == "Changes the schema")
        #expect(content("SELECT 1; SELECT 2").warnings.contains { $0.message.contains("2 statements") })
    }

    /// TX-3: green when it is in a transaction, and red when it is not.
    @Test func theTransactionHasAColor() {
        func content(_ statement: String, _ use: TransactionUse?) -> ApprovalContent {
            let request = makeRequest(.query(statement: statement), on: makeConnection(access: .readWrite))
            return ApprovalContent(ApprovalRequest(receivedAt: request.receivedAt, expiresAt: request.expiresAt, peer: request.peer, connection: request.connection, database: nil, operation: request.operation,
                                                   access: .readWrite, assessment: request.assessment, reason: nil, rowLimit: 1, transaction: use))
        }
        let inside = content("DELETE FROM a WHERE b = 1", .inside), outside = content("DELETE FROM a WHERE b = 1", .declined)
        #expect(inside.transaction?.tone == .success && inside.transaction?.title == "In a transaction" && inside.announcement.contains("In a transaction."))
        #expect(outside.transaction?.tone == .danger && outside.transaction?.title == "No transaction" && outside.announcement.contains("No transaction."))
        #expect(outside.warnings.first?.severity == .danger && outside.warnings.first?.message.hasPrefix("Runs without a transaction") == true)
        #expect(!inside.warnings.contains { $0.message.contains("transaction") } && !content("SELECT 1", .declined).warnings.contains { $0.message.contains("transaction") })
        #expect(content("SELECT 1", .unavailable).transaction?.tone == .danger && content("SELECT 1", nil).transaction == nil)
    }

    @Test func aStatementThatNobodyUnderstandsSaysSo() {
        let content = content("FROBNICATE everything")
        #expect(content.effect == .init(title: "Unknown effect", tone: .danger))
        // The analysis can find a problem and have no words for the user.
        let request = makeRequest(on: makeConnection(access: .readWrite))
        let silent = ApprovalRequest(receivedAt: request.receivedAt, expiresAt: request.expiresAt, peer: request.peer, connection: request.connection, database: nil,
                                     operation: request.operation, access: .readWrite, assessment: StatementAssessment(kind: .unknown, statementCount: 1), reason: nil, rowLimit: 1)
        #expect(ApprovalContent(silent).warnings.map(\.severity) == [.danger])
    }

    @Test func productionIsAlwaysAWarningAndWorseForWrites() {
        let read = content("SELECT 1", on: makeConnection(environment: .production))
        #expect(read.warnings == [.init(severity: .caution, message: "Runs on a production database.")])
        let write = content("UPDATE a SET b = 1 WHERE c = 2", on: makeConnection(environment: .production, access: .readWrite))
        #expect(write.warnings.contains(.init(severity: .danger, message: "Runs on a production database.")))
        // On a small screen the last ones have to be scrolled into view.
        let script = content("UPDATE t SET a = 1; DELETE FROM u; DROP TABLE v; TRUNCATE w;", on: makeConnection(environment: .production, access: .readWrite))
        #expect(script.warnings.first == .init(severity: .danger, message: "Runs on a production database."))
        #expect(script.warnings.count == 6)
        for environment in [ConnectionEnvironment.local, .development, .staging] {
            #expect(content("SELECT 1", on: makeConnection(environment: environment)).warnings.isEmpty)
        }
    }

    @Test func namesOfTheRequesterAreEscaped() {
        let request = makeRequest(.schema(object: "orders\u{202E}sresu"), database: "shop\u{200B}")
        let content = ApprovalContent(request)
        #expect(content.subject == .object("orders⟨U+202E⟩sresu"))
        #expect(content.database == "shop⟨U+200B⟩")
        #expect(content.isOtherDatabase)
        #expect(!ApprovalContent(makeRequest()).isOtherDatabase)
        #expect(ApprovalContent(makeRequest(.schema(object: nil))).authenticationReason == "read the schema of “Shop” (shop) for claude")
    }

    /// The app suggests the name of the database, so two servers easily end with the same name.
    @Test func theAliasTellsApartConnectionsWithTheSameName() {
        let contents = ["shop", "shop-2"].map { ApprovalContent(makeRequest(on: makeConnection(alias: $0))) }
        #expect(contents.map(\.connectionAlias) == ["shop", "shop-2"])
        #expect(contents[1].announcement.contains("on Shop, alias shop-2."))
        #expect(contents[1].authenticationReason == "run a query on “Shop” (shop-2) for claude")
    }

    /// The dialogs of macOS and VoiceOver have no place of their own for the name of the requester.
    @Test func aLongRequesterDoesNotHideTheConnection() {
        let name = "claude wants to run a query on Shop staging " + String(repeating: "⸻", count: 56)
        let content = ApprovalContent(makeRequest(peer: makePeer([AppIdentity.cliName, name])))
        #expect(content.requester.name == name && content.requester.shortName.count == 40)
        #expect(content.authenticationReason == "run a query on “Shop” (shop) for claude wants to run a query on Shop sta…")
        #expect(content.announcement.contains("wants to run a query on Shop, alias shop."))
        #expect(Requester(makePeer()).shortName == "claude")
    }

    @Test func thePlaceSaysWhatItsPartsAre() {
        let read = content("SELECT 1")
        #expect(read.place == "PostgreSQL · shop")
        // The limit is for the rows that come back, also for a write.
        let limit = "Returns up to \(1_000.formatted()) rows"
        #expect(read.placeDetail == limit && content("DELETE FROM sessions").placeDetail == limit)
        let redis = ApprovalContent(makeRequest(.query(statement: "GET a"), on: makeConnection(engine: .redis, database: "0"), database: "3"))
        #expect(redis.place == "Redis · Database 3")
        #expect(redis.placeDetail == "Not its default database · \(limit)")
        #expect(ApprovalContent(makeRequest(on: makeConnection(database: nil))).place == "PostgreSQL")
        #expect(ApprovalContent(makeRequest(.schema(object: nil))).placeDetail == nil)
    }

    @Test func noTextRevealsCredentials() {
        let connection = makeConnection("Shop", environment: .production)
        let content = content("SELECT 1", on: connection)
        for text in [content.announcement, content.authenticationReason, String(describing: content), String(reflecting: content)] {
            #expect(!text.contains("hunter2") && !text.contains("db.example.com"))
        }
        #expect(content.announcement == "claude wants to run a query on Shop, alias shop. Production, Read-only. Runs on a production database.")
    }
}
