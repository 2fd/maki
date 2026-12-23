import DBCore
import Foundation
import Testing

@Suite struct DumpInspectionTests {
    /// The log of activity can have some of an older version.
    @Test func readsTheOnesWithoutTheNewValues() throws {
        let old = #"{"format":"postgresCustom","engine":"postgres","objects":["public.users"],"isDestructive":true,"warnings":["a"]}"#
        let inspection = try JSONDecoder().decode(DumpInspection.self, from: Data(old.utf8))
        #expect(inspection == DumpInspection(format: .postgresCustom, engine: .postgres, objects: ["public.users"], isDestructive: true, warnings: ["a"]))
        #expect(inspection.canReplace && !inspection.addsRows && inspection.replacement == nil)
    }

    @Test func keepsAllItsValues() throws {
        let inspection = DumpInspection(format: .sql, engine: .mysql, source: "MySQL 8", database: "shop", objects: ["a"], items: 3, isDestructive: true, warnings: ["b"],
                                        canReplace: false, addsRows: true, replacement: "Drops and creates again 1 table.")
        #expect(try JSONDecoder().decode(DumpInspection.self, from: JSONEncoder().encode(inspection)) == inspection)
    }
}
