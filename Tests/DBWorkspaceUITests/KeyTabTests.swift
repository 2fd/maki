import DBCore
import DBDesign
import DBLanguage
import DBStore
import Foundation
import Testing
@testable import DBWorkspaceUI

/// The value of a key, and the changes to it (KV-1…KV-3).
@MainActor
struct KeyTabTests {
    // MARK: Reading

    @Test func eachTypeIsReadInItsOwnWay() async throws {
        let fixture = try await Fixture.keys()
        let string = try await fixture.openKey("config:maintenance")
        #expect(string.value == .text("off"))
        #expect(string.content.rows.isEmpty)
        #expect(!string.isJSON)
        let hash = try await fixture.openKey("user:3:profile")
        #expect(hash.value == nil)
        #expect(hash.content.columns.map(\.name) == ["field", "value"])
        #expect(hash.content.columns.map(\.isEditable) == [false, true])
        #expect(hash.elementsText == "5 fields")
        let set = try await fixture.openKey("online:users")
        #expect(set.content.columns.map(\.isEditable) == [false])
        #expect(set.symbol == "key")
        #expect(set.detail == "online:users, set")
        #expect(fixture.workspace.tabs.count == 3)
        fixture.workspace.openKey("config:maintenance")
        #expect(fixture.workspace.tabs.count == 3)
    }

    @Test func aLongListIsReadInParts() async throws {
        let fixture = try await Fixture.keys(rowsPerPage: 50)
        let list = try await fixture.openKey("queue:emails")
        #expect(list.content.rows.count == 50)
        #expect(list.elementsText == "First 50 of 640 elements")
        #expect(list.nextLimit == 500)
        list.loadMore()
        try await until { !list.isLoading }
        #expect(list.content.rows.count == 500)
        list.loadMore()
        try await until { !list.isLoading }
        #expect(list.elementsText == "640 elements")
        #expect(list.nextLimit == nil)
    }

    @Test func aKeyThatIsGoneSaysSoAndLeavesTheList() async throws {
        let fixture = try await Fixture.keys()
        let count = fixture.keys.count
        let key = try await fixture.openKey("motd")
        fixture.server.setKey("motd", nil)
        fixture.workspace.perform(.refresh)
        try await until { key.isMissing }
        #expect(key.loaded == nil)
        #expect(!fixture.workspace.canPerform(.deleteKey))
        try await until { fixture.keys.count == count - 1 }
    }

    @Test func aFailureIsShownAndCanBeTriedAgain() async throws {
        let fixture = try await Fixture.keys()
        fixture.server.fail(.readKey, .server(ServerError(message: "no permission", code: "NOPERM")))
        let key = try await fixture.openKey("motd")
        #expect(key.failure?.message == "no permission (NOPERM)")
        key.retry()
        try await until { key.loaded != nil }
        #expect(key.failure == nil)
    }

    @Test func theSelectedElementStaysAfterARefresh() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("feature:flags")
        key.selection = GridSelection(rows: [2], cell: GridCell(row: 2, column: 1))
        #expect(key.inspectedRow?.fields.map(\.value) == [.text("gift-cards"), .text("0")])
        fixture.server.setKey("feature:flags", .hash([("gift-cards", "0"), ("new", "1")]))
        fixture.workspace.perform(.refresh)
        try await until { !key.isLoading }
        #expect(key.selection.rows == [0])
        fixture.server.setKey("feature:flags", .hash([("new", "1")]))
        fixture.workspace.perform(.refresh)
        try await until { !key.isLoading }
        #expect(key.selection.rows.isEmpty)
    }

    // MARK: Strings

    @Test func aStringIsSavedOnlyAfterTheQuestion() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("config:maintenance")
        fixture.workspace.perform(.edit)
        #expect(key.draft == "off")
        #expect(!fixture.workspace.canPerform(.saveChanges))
        key.draft = "on"
        #expect(fixture.workspace.unsavedChangeCount == 1)
        fixture.workspace.perform(.saveChanges)
        let change = try fixture.question()
        #expect(change.title.contains("config:maintenance"))
        #expect(fixture.server.mutations.isEmpty)
        #expect(!fixture.workspace.canPerform(.deleteKey))
        try await fixture.submit(change)
        #expect(fixture.server.mutations == [.setString(key: Data("config:maintenance".utf8), value: Data("on".utf8))])
        #expect(fixture.workspace.context.keyChange == nil)
        #expect(key.draft == nil)
        try await until { key.value == .text("on") }
        #expect(try await stored(fixture) == ["SET config:maintenance on KEEPTTL"])
    }

    private func stored(_ fixture: Fixture) async throws -> [String] {
        for _ in 0..<500 {
            let found = try await fixture.history.page().entries
            if !found.isEmpty { return found.map(\.statement) }
            try await Task.sleep(for: .milliseconds(5))
        }
        return []
    }

    @Test func aValueThatChangedOnTheServerIsNotOverwritten() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("config:maintenance")
        fixture.workspace.perform(.edit)
        key.draft = "on"
        fixture.server.setKey("config:maintenance", .text("scheduled"))
        fixture.workspace.perform(.saveChanges)
        let change = try fixture.question()
        try await fixture.submit(change)
        #expect(change.phase == .failed(Failure("The value changed on the server since it was read. Nothing was saved.")))
        #expect(fixture.server.key("config:maintenance")?.rows == [[.text("scheduled")]])
        change.cancel()
        #expect(key.draft == "on")
        fixture.server.setKey("config:maintenance", nil)
        fixture.workspace.perform(.saveChanges)
        try await fixture.submit(try fixture.question())
        #expect(fixture.server.mutations.isEmpty)
    }

    @Test func closingWithAnEditAsksAndCanSave() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("config:maintenance")
        fixture.workspace.perform(.edit)
        key.draft = "on"
        fixture.workspace.perform(.closeTab)
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(prompt.title == "Save 1 change to “config:maintenance”?")
        fixture.workspace.context.prompt = nil
        let save = try #require(prompt.save)
        save()
        try await fixture.submit(try fixture.question())
        #expect(fixture.server.key("config:maintenance")?.rows == [[.text("on")]])
        #expect(fixture.workspace.tabs.isEmpty)
    }

    @Test func discardingLeavesTheValue() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("config:maintenance")
        fixture.workspace.perform(.edit)
        // Without a change there is nothing to lose.
        fixture.workspace.perform(.discardChanges)
        #expect(key.draft == nil && fixture.workspace.context.prompt == nil)
        fixture.workspace.perform(.edit)
        key.draft = "on"
        // It is also what Esc does, and nothing brings the text back.
        fixture.workspace.perform(.discardChanges)
        let prompt = try #require(fixture.workspace.context.prompt)
        #expect(key.draft == "on" && prompt.message == "What you wrote cannot be brought back.")
        fixture.workspace.context.prompt = nil
        prompt.discard()
        #expect(key.draft == nil)
        #expect(fixture.workspace.unsavedChangeCount == 0)
        #expect(!fixture.workspace.tabs[0].isPreview)
    }

    @Test func twoTextsThatLookTheSameAreDifferentValues() async throws {
        let fixture = try await Fixture.keys(.keys(["name": .text("e\u{301}")]))
        let key = try await fixture.openKey("name")
        fixture.workspace.perform(.edit)
        key.draft = "\u{E9}"
        #expect(fixture.workspace.canPerform(.saveChanges))
    }

    @Test(arguments: [
        (FakeKey(rows: [[.bytes(Data([0xFF, 0]))]]), "This value is not text. Use the console to change it."),
        (FakeKey(rows: [[.text(String(repeating: "a", count: KeyTabModel.maximumEditable + 1))]]), "This value is too long to edit here. Use the console to change it."),
    ])
    func someValuesAreOnlyRead(_ value: FakeKey, _ reason: String) async throws {
        let fixture = try await Fixture.keys(.keys(["key": value]))
        let key = try await fixture.openKey("key")
        #expect(key.valueBlocker == reason)
        #expect(!fixture.workspace.canPerform(.edit))
        #expect(fixture.workspace.canPerform(.deleteKey))
    }

    @Test func aBrokenJSONIsSaidBeforeSaving() async throws {
        let fixture = try await Fixture.keys(.keys(["key": .text(#"{"a": 1}"#)]))
        let key = try await fixture.openKey("key")
        #expect(key.isJSON)
        fixture.workspace.perform(.edit)
        key.draft = #"{"a": 1"#
        fixture.workspace.perform(.saveChanges)
        #expect(try fixture.question().warnings == ["The value was valid JSON, and the new one is not."])
    }

    // MARK: Fields

    @Test func aFieldIsEditedFromTheGrid() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("user:3:profile")
        try key.propose(.text("free"), at: GridCell(row: 2, column: 1))
        let change = try fixture.question()
        #expect(change.title == "Save the field “plan” of “user:3:profile”?")
        #expect(change.fieldValue == "free")
        #expect(key.content.rows[2][1] == .text("plus"))
        try await fixture.submit(change)
        #expect(fixture.server.mutations == [.setHashField(key: key.key.id, field: Data("plan".utf8), value: Data("free".utf8))])
        try await until { key.content.rows[2][1] == .text("free") }
    }

    @Test func aFieldThatChangedMeanwhileIsNotOverwritten() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("feature:flags")
        key.selection = GridSelection(rows: [0], cell: GridCell(row: 0, column: 1))
        fixture.workspace.perform(.edit)
        let change = try fixture.question()
        change.fieldValue = "0"
        fixture.server.setKey("feature:flags", .hash([("new-checkout", "50%")]))
        try await fixture.submit(change)
        #expect(change.phase == .failed(Failure("The field changed on the server since it was read. Nothing was saved.")))
    }

    @Test func onlyTheFieldIsReadBeforeItIsSaved() async throws {
        let fields = (0..<12_000).map { ("field:\($0)", "\($0)") }
        let fixture = try await Fixture.keys(.keys(["big": .hash(fields)]))
        let key = try await fixture.openKey("big")
        func attempt(_ kind: KeyChange.Kind, _ configure: (KeyChange) -> Void) async throws -> KeyChange {
            key.ask(kind)
            let change = try fixture.question()
            configure(change)
            try await fixture.submit(change)
            return change
        }
        // The last one is far from the ones on screen.
        let changed = try await attempt(.field(name: .text("field:11999"), old: .text("older"))) { $0.fieldValue = "mine" }
        #expect(changed.phase == .failed(Failure("The field changed on the server since it was read. Nothing was saved.")))
        #expect(fixture.server.executed.last?.text == "HGET big field:11999")
        let taken = try await attempt(.newField) { $0.name = "field:11998" }
        #expect(taken.phase == .failed(Failure("The hash already has a field with that name. Nothing was saved.")))
        let gone = try await attempt(.field(name: .text("field:-1"), old: .text("1"))) { $0.fieldValue = "2" }
        #expect(gone.phase == .failed(Failure("The field changed on the server since it was read. Nothing was saved.")))
        #expect(fixture.server.mutations.isEmpty)
        _ = try await attempt(.field(name: .text("field:11999"), old: .text("11999"))) { $0.fieldValue = "mine" }
        #expect(fixture.server.mutations == [.setHashField(key: Data("big".utf8), field: Data("field:11999".utf8), value: Data("mine".utf8))])
    }

    @Test func fieldsAreAddedAndDeleted() async throws {
        let fixture = try await Fixture.keys()
        let key = try await fixture.openKey("feature:flags")
        #expect(fixture.workspace.title(of: .addRow) == "Add field…")
        fixture.workspace.perform(.addRow)
        let new = try fixture.question()
        #expect(!new.canSubmit)
        #expect(new.problem == nil)
        new.name = "dark-mode"
        new.fieldValue = "0"
        try await fixture.submit(new)
        #expect(new.phase == .failed(Failure("The hash already has a field with that name. Nothing was saved.")))
        new.name = "beta"
        try await fixture.submit(new)
        try await until { key.content.rows.count == 4 }
        #expect(!fixture.workspace.canPerform(.deleteRows))
        key.selection = GridSelection(rows: [1], cell: GridCell(row: 1, column: 0))
        fixture.workspace.perform(.deleteRows)
        let deletion = try fixture.question()
        #expect(deletion.title == "Delete the field “dark-mode” of “feature:flags”?")
        #expect(deletion.needsCommandKey)
        try await fixture.submit(deletion)
        try await until { key.content.rows.map { $0[0] } == [.text("new-checkout"), .text("gift-cards"), .text("beta")] }
    }

    // MARK: The key

    @Test func theExpirationIsSetAndRemoved() async throws {
        let fixture = try await Fixture.keys(.keys(["token": .text("x", ttl: .seconds(7_200)), "forever": .text("y")]))
        let key = try await fixture.openKey("token")
        fixture.workspace.perform(.setExpiration)
        let change = try fixture.question()
        #expect(change.expires)
        #expect(change.amount == "2" && change.unit == .hours)
        for (text, problem) in [("", nil), ("0", "Type a whole number greater than 0."), ("1.5", "Type a whole number greater than 0."), ("9999999999999", "Choose less than 100 years.")] as [(String, String?)] {
            change.amount = text
            #expect(change.problem == problem)
            #expect(!change.canSubmit)
        }
        (change.amount, change.unit) = ("15", .minutes)
        try await fixture.submit(change)
        #expect(fixture.server.mutations == [.setTTL(key: Data("token".utf8), ttl: .seconds(900))])
        try await until { key.key.info.ttl == .seconds(900) }
        fixture.workspace.perform(.setExpiration)
        let removal = try fixture.question()
        removal.expires = false
        try await fixture.submit(removal)
        try await until { key.key.expiry == .never }
        let forever = try await fixture.openKey("forever")
        fixture.workspace.perform(.setExpiration)
        #expect(try fixture.question().expires == false)
        #expect(forever.key.expiry == .never)
    }

    @Test func aRenamedKeyKeepsItsTabAndItsPlaceInTheList() async throws {
        let fixture = try await Fixture.keys()
        let count = fixture.keys.count
        let key = try await fixture.openKey("config:maintenance")
        fixture.workspace.perform(.renameKey)
        let change = try fixture.question()
        #expect(change.name == "config:maintenance")
        #expect(!change.canSubmit)
        change.name = "motd"
        try await fixture.submit(change)
        #expect(change.phase == .failed(Failure("Another key already has that name.")))
        change.name = "config:banner"
        try await fixture.submit(change)
        #expect(key.title == "config:banner")
        try await until { key.value == .text("off") && fixture.keys.key(Data("config:banner".utf8)) != nil }
        #expect(fixture.keys.key(Data("config:maintenance".utf8)) == nil)
        #expect(fixture.keys.count == count)
    }

    @Test func aDeletedKeyLeavesItsTabAndTheList() async throws {
        let fixture = try await Fixture.keys()
        let count = fixture.keys.count
        try await fixture.openKey("motd")
        try await fixture.openKey("config:maintenance")
        fixture.workspace.perform(.deleteKey)
        let change = try fixture.question()
        #expect(change.title == "Delete “config:maintenance”?")
        try await fixture.submit(change)
        #expect(fixture.server.key("config:maintenance") == nil)
        #expect(fixture.workspace.tabs.map(\.model.title) == ["motd"])
        try await until { fixture.keys.count == count - 1 }
    }

    @Test func aKeyOfTheListCanBeChangedWithoutOpeningIt() async throws {
        let fixture = try await Fixture.keys()
        let key = try #require(fixture.keys.key(Data("motd".utf8)))
        fixture.workspace.ask(.expiration, about: key)
        let change = try fixture.question()
        (change.expires, change.amount, change.unit) = (true, "1", .days)
        try await fixture.submit(change)
        #expect(fixture.workspace.tabs.isEmpty)
        try await until { fixture.keys.key(key.id)?.info.ttl == .seconds(86_400) }
    }

    // MARK: Rules

    @Test func aReadOnlyConnectionOffersNoChange() async throws {
        let fixture = try await Fixture.keys(safeMode: .readOnly)
        let key = try await fixture.openKey("user:3:profile")
        key.selection = GridSelection(rows: [0], cell: GridCell(row: 0, column: 1))
        for command in [WorkspaceCommand.edit, .addRow, .deleteRows, .renameKey, .setExpiration, .deleteKey] { #expect(!fixture.workspace.canPerform(command)) }
        #expect(key.content.columns.allSatisfy { !$0.isEditable })
        #expect(fixture.server.purposes == [.interactive(readOnly: true)])
        try key.propose(.text("x"), at: GridCell(row: 0, column: 1))
        #expect(fixture.workspace.context.keyChange == nil)
    }

    @Test func theRulesCanChangeWhileTheQuestionIsOpen() async throws {
        let fixture = try await Fixture.keys()
        try await fixture.openKey("motd")
        fixture.workspace.perform(.deleteKey)
        let change = try fixture.question()
        #expect(change.canSubmit)
        var connection = fixture.workspace.connection
        connection.safeMode = .readOnly
        fixture.workspace.update(connection)
        #expect(!change.canSubmit)
        #expect(change.gate == .refused(["This connection is read-only."]))
        change.submit()
        await settle()
        #expect(fixture.server.mutations.isEmpty)
    }

    @Test func confirmingWritesNeedsTheCommandKey() async throws {
        let fixture = try await Fixture.keys(safeMode: .confirmWrites)
        try await fixture.openKey("motd")
        fixture.workspace.perform(.renameKey)
        let change = try fixture.question()
        #expect(change.gate == .needsConfirmation(["This connection asks before every write."]))
        #expect(change.needsCommandKey)
    }

    @Test func anUnknownResultIsNotTriedAgain() async throws {
        let fixture = try await Fixture.keys()
        try await fixture.openKey("motd")
        fixture.server.fail(.mutate, .outcomeUnknown("The connection was lost."))
        fixture.workspace.perform(.deleteKey)
        let change = try fixture.question()
        try await fixture.submit(change)
        guard case .failed(let failure) = change.phase else { throw Failure("It should have failed.") }
        #expect(failure.isOutcomeUnknown)
        #expect(!change.canSubmit)
    }

    @Test func aStoppedChangeMayHaveHappened() async throws {
        let fixture = try await Fixture.keys()
        try await fixture.openKey("motd")
        let gate = fixture.server.hold(.mutate)
        fixture.workspace.perform(.deleteKey)
        let change = try fixture.question()
        change.submit()
        try await until { fixture.server.calls(.mutate) == 1 }
        change.cancel()
        gate.open()
        try await until { change.phase != .saving }
        guard case .failed(let failure) = change.phase else { throw Failure("It should not be sure.") }
        #expect(failure.isOutcomeUnknown)
    }

    // MARK: Memcached

    @Test func memcachedHasNoNamesToChangeAndMayNotKnowTheExpiration() async throws {
        let server = FakeServer.keys(["product:1": .text("{}", attributes: ["flags": "2", "cas": "7", "ttl": "unknown"])])
        let fixture = try await Fixture.keys(server, engine: .memcached)
        let key = try await fixture.openKey("product:1")
        #expect(!fixture.workspace.canPerform(.renameKey))
        #expect(key.key.expiry == .unknown)
        fixture.workspace.perform(.edit)
        key.draft = "[]"
        fixture.workspace.perform(.saveChanges)
        let change = try fixture.question()
        #expect(change.warnings == ["This server does not say when a key expires. After saving, it will not expire."])
        try await fixture.submit(change)
        #expect(try await stored(fixture) == [#"set product:1 2 0 "[]""#])
    }

    // MARK: Console

    @Test func theConsoleIsAQueryTabWithTheLanguageOfTheServer() async throws {
        for (engine, language) in [(Engine.redis, QueryLanguage.redis), (.memcached, .memcached)] {
            let fixture = try await Fixture.keys(engine: engine)
            fixture.server.answer("get motd", ResultSet(columns: [ResultColumn(name: "value")], rows: [[.text("hello")]]))
            let query = try await fixture.query("get motd\nget other")
            #expect(query.language == language)
            query.selection = 3..<3
            query.run()
            try await query.settled()
            #expect(query.selectedResult?.set.rows == [[.text("hello")]])
            #expect(fixture.server.executed.last?.text == "get motd")
            // A session of its own: a slow command does not stop the browser.
            #expect(fixture.server.purposes.count == 2)
        }
    }

    // MARK: Text

    @Test func commandsAreWrittenAsTheConsoleReadsThem() {
        let key = Data("user 1".utf8), odd = Data([0x61, 0xFF, 0x22])
        #expect(KeyMutation.setHashField(key: key, field: Data(), value: Data("a\"b\\\n\té".utf8)).command(engine: .redis) == #"HSET "user 1" "" "a\"b\\\n\té""#)
        #expect(KeyMutation.delete(keys: [odd, key]).command(engine: .redis) == #"UNLINK "a\xff\"" "user 1""#)
        #expect(KeyMutation.delete(keys: [Data("a".utf8), Data("b".utf8)]).command(engine: .memcached) == "delete a\ndelete b")
        #expect(KeyMutation.setTTL(key: Data("a".utf8), ttl: nil).command(engine: .redis) == "PERSIST a")
        #expect(KeyMutation.setTTL(key: Data("a".utf8), ttl: .seconds(60)).command(engine: .memcached) == "touch a 60")
        #expect(KeyMutation.rename(key: Data("a".utf8), to: key).command(engine: .redis) == #"RENAMENX a "user 1""#)
    }

    @Test func timesAreShort() {
        #expect([0.2, 59, 60, 5_399, 90_000, 86_400 * 2_000].map { Duration.seconds($0).compactText } == ["1 s", "59 s", "1 min", "1 h", "1 d", "5 y"])
        #expect([0, 899.5, 3_600, 90_061].map { Duration.seconds($0).remainingText } == ["0 s", "15 min", "1 h", "1 d 1 h"])
        let far = LoadedKey(KeyInfo(name: "a", rawKey: Data(), type: .string, ttl: .seconds(Int64.max)))
        #expect(far.expiry.remaining(at: .now) != nil)
    }

    @Test func bytesAreShownInRows() {
        #expect(HexText.dump(Data("0123456789abcdef!\n".utf8)) == """
            00000000  30 31 32 33 34 35 36 37  38 39 61 62 63 64 65 66  0123456789abcdef
            00000010  21 0a                                             !·
            """)
        #expect(HexText.dump(Data()) == "")
    }
}

struct JSONTextTests {
    @Test func onlyTheSpacesChange() {
        let text = #"{"a": 1.10, "b" :[ ],"c":[1, {"d":"x, {y} \" z"}],"e":{}}"#
        #expect(JSONText.compact(text) == #"{"a":1.10,"b":[],"c":[1,{"d":"x, {y} \" z"}],"e":{}}"#)
        #expect(JSONText.pretty(text) == """
            {
              "a": 1.10,
              "b": [],
              "c": [
                1,
                {
                  "d": "x, {y} \\" z"
                }
              ],
              "e": {}
            }
            """)
        #expect(JSONText.compact(JSONText.pretty(text)) == JSONText.compact(text))
        // Nothing breaks with a text that is not JSON yet.
        #expect(JSONText.pretty("]}{\"") == "]\n}{\n  \"")
        let deep = String(repeating: "[", count: 100_000)
        #expect(JSONText.pretty(deep).utf8.count < 100_000 * 70)
    }

    @Test func aSimpleTextIsNotTakenForJSON() {
        #expect(JSONText.isJSON(" [1]\n"))
        for text in ["", "1", "\"a\"", "{", "{a: 1}"] { #expect(!JSONText.isJSON(text)) }
    }
}
