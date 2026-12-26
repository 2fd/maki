import DBCore
import Foundation
import Testing

/// The matrix of the CLI mode (D3).
@Suite struct AgentAccessTests {
    private static let all = AgentPermission.allCases.flatMap { read in AgentPermission.allCases.flatMap { update in AgentPermission.allCases.map { (read, update, $0) } } }

    @Test func noActionHasMoreThanTheOneBeforeIt() {
        for (read, update, delete) in Self.all {
            let access = AgentAccess(read: read, update: update, delete: delete)
            #expect(access.read == read && access.update == min(read, update) && access.delete == min(read, update, delete))
            for action in AgentAction.allCases {
                for permission in AgentPermission.allCases {
                    var changed = access
                    changed[action] = permission
                    #expect(changed.read >= changed.update && changed.update >= changed.delete)
                    #expect(changed[action] == min(permission, access.limit(of: action)))
                    for other in AgentAction.allCases { #expect(other == action || changed[other] == min(access[other], other > action ? changed[action] : .allow)) }
                }
            }
        }
        #expect(Set(Self.all.map(AgentAccess.init)).count == 10)
    }

    @Test func itIsDangerousWhenSomethingCanChangeWithoutAsking() {
        for (read, update, delete) in Self.all {
            let access = AgentAccess(read: read, update: update, delete: delete)
            #expect(access.isDangerous == (access.update == .allow || access.delete == .allow))
        }
        #expect(!AgentAccess(read: .allow, update: .ask, delete: .ask).isDangerous && AgentAccess(read: .allow, update: .allow).isDangerous)
    }

    /// SEC-2: more of any action is more, also with less of another one.
    @Test func moreOfAnyActionIsMore() {
        let free = AgentAccess(read: .allow), whole = AgentAccess.readWrite
        #expect(free.exceeds(whole) && whole.exceeds(free) && !whole.exceeds(whole) && whole.exceeds(.readOnly) && !AgentAccess.off.exceeds(.readOnly))
        #expect(free.limited(to: whole) == .readOnly && whole.limited(to: .off) == .off)
    }

    /// What a read hides must not go further than what the connection lets run in the same way.
    @Test func aReadOnlyReadsUnlessDeletingNeedsNoMore() {
        #expect(AgentAccess.readOnly.needsReadOnlySession(for: .read) && !AgentAccess.readWrite.needsReadOnlySession(for: .read))
        #expect(AgentAccess(read: .allow, update: .allow, delete: .ask).needsReadOnlySession(for: .read))
        #expect(!AgentAccess(read: .allow, update: .allow, delete: .allow).needsReadOnlySession(for: .read))
        for action in [AgentAction.update, .delete] { #expect(!AgentAccess.readWrite.needsReadOnlySession(for: action)) }
    }

    /// SVC-4
    @Test func theFirstVersionsCanReadWhatTheyHad() throws {
        for (access, text) in [(AgentAccess.off, #""off""#), (.readOnly, #""readOnly""#), (.readWrite, #""readWrite""#)] {
            #expect(String(decoding: try JSONEncoder().encode(access), as: UTF8.self) == text && !access.needsMatrix)
        }
        for (read, update, delete) in Self.all {
            let access = AgentAccess(read: read, update: update, delete: delete)
            #expect(try JSONDecoder().decode(AgentAccess.self, from: JSONEncoder().encode(access)) == access)
        }
        #expect(AgentAccess(read: .allow).needsMatrix)
        // Nobody can write in the vault that deleting needs less than reading.
        #expect(try JSONDecoder().decode(AgentAccess.self, from: Data(#"{"read":"ask","update":"deny","delete":"allow"}"#.utf8)) == .readOnly)
        for text in [#""everything""#, "{}", #"{"read":"ask"}"#, #"{"read":"ask","update":"maybe","delete":"deny"}"#, "1"] {
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(AgentAccess.self, from: Data(text.utf8)) }
        }
    }
}
