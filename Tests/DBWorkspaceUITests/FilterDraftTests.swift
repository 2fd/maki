import DBCore
import Testing
@testable import DBWorkspaceUI

struct FilterDraftTests {
    @Test func onlyTheEnabledConditionsAreSent() {
        var draft = FilterDraft()
        #expect(draft.rowFilter == .none)
        draft.addCondition(column: "id")
        draft.addCondition(after: draft.conditions[0].id, column: "email")
        #expect(draft.conditions.map(\.column) == ["id", "id"])
        draft.conditions[0].isEnabled = false
        draft.matchesAll = false
        #expect(draft.rowFilter == .conditions([draft.conditions[1]], matchAll: false))
        draft.conditions[1].isEnabled = false
        #expect(draft.rowFilter == .none)
    }

    @Test func aBlankTextIsNoFilter() {
        #expect(FilterDraft(mode: .text, text: " \n").rowFilter == .none)
        #expect(FilterDraft(mode: .text, text: "id > 5").rowFilter == .raw("id > 5"))
        #expect(FilterDraft(mode: .text, text: "id > 5").rowFilter.partCount == 1)
    }

    @Test func theColumnDecidesTheOperators() {
        var draft = FilterDraft(conditions: [FilterCondition(column: "email", op: .startsWith, value: "a")])
        let id = draft.conditions[0].id
        draft.setColumn(ColumnInfo(name: "notes", typeName: "text", kind: .text), of: id)
        #expect(draft.conditions[0].op == .startsWith)
        draft.setColumn(ColumnInfo(name: "is_active", typeName: "boolean", kind: .boolean), of: id)
        #expect(draft.conditions[0].op == .equals)
        #expect(draft.conditions[0].value == "a")
    }

    @Test func matchingAValueReplacesTheOldConditionOfTheColumn() {
        var draft = FilterDraft(conditions: [FilterCondition(column: "id"), FilterCondition(column: "role", value: "admin"), FilterCondition(column: "email", value: "x")])
        draft.match(.text("support"), column: "role")
        #expect(draft.conditions.map(\.column) == ["email", "role"])
        #expect(draft.conditions.last?.value == "support")
        draft.mode = .text
        draft.match(.null, column: "id")
        #expect(draft.mode == .conditions)
        #expect(draft.conditions.map(\.op) == [.isNull])
    }

    @Test func everyTypeOffersNullAndEveryOperatorIsReachable() {
        for kind in [ValueKind.text, .integer, .decimal, .boolean, .temporal, .json, .binary, .uuid, .enumeration, .array, .other] {
            let options = FilterOperator.options(for: kind)
            #expect(options.contains(.isNull) && options.contains(.equals))
            #expect(Set(options).count == options.count)
        }
        #expect(Set(FilterOperator.options(for: .text)) == Set(FilterOperator.allCases))
    }
}
