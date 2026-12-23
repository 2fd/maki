@testable import DBPostgres
import DBCore
import Foundation
import Testing

/// Where the rows of an archive go, by its own table of contents.
@Suite struct ArchiveRowsTests {
    private let folder: TemporaryFolder

    init() throws { folder = try TemporaryFolder() }

    /// - Parameter list: What `pg_restore --list` says.
    private func rows(_ data: Data, list: String = "") throws -> ArchiveRows {
        let file = try folder.file("archive-\(UUID().uuidString)", data)
        defer { try? file.close() }
        var contents = ArchiveContents()
        contents.add(Data(list.utf8))
        return try ArchiveRows(of: DumpReader(file), contents)
    }

    private func targets(_ entries: FakeArchive.Entry..., preamble: [FakeArchive.Entry] = FakeArchive.preamble) throws -> [String] {
        try rows(FakeArchive(entries: preamble + entries).data).entries.map(\.target.text)
    }

    @Test func readsTheStatementAndNotTheName() throws {
        let rows = try rows(FakeArchive(entries: FakeArchive.preamble + [
            FakeArchive.Entry(kind: "TABLE DATA", name: "users backup", copy: "COPY public.users (id) FROM stdin;\n", data: "1\n"),
            FakeArchive.Entry(kind: "TABLE DATA", name: "users backup", data: "INSERT INTO public.users VALUES (1);\n"),
            FakeArchive.Entry(kind: "TABLE DATA", name: "part", definition: "-- load via partition root public.\"Who le\"", data: "INSERT INTO public.\"Who le\" VALUES (1);\n"),
            FakeArchive.Entry(kind: "TABLE DATA", name: "nothing", copy: "COPY public.nothing FROM stdin;\n"),
            FakeArchive.Entry(kind: "BLOBS", name: "BLOBS", schema: nil, blobs: [500: "one"]),
        ]).data)
        #expect(rows.entries.map(\.table.text) == ["public.users backup", "public.users backup", "public.part"])
        #expect(rows.entries.map(\.target.text) == ["public.users", "public.users backup", "public.Who le"])
        #expect(rows.oddStatement == nil)
    }

    @Test func aNameAloneIsOfTheSchemaOfTheEntryOnlyInAnOldArchive() throws {
        let entry = FakeArchive.Entry(kind: "TABLE DATA", name: "users", schema: "app", copy: "COPY users (id) FROM stdin;\n", data: "1\n")
        #expect(try targets(entry, preamble: Array(FakeArchive.preamble.prefix(2))) == ["app.users"])
        #expect(throws: DBError.self) { try targets(entry) }
        // Its place in the archive does not matter for the tool.
        #expect(throws: DBError.self) { try targets(entry, FakeArchive.preamble[2], preamble: []) }
    }

    @Test(arguments: ["COPY public.users FROM PROGRAM 'id';", "COPY public.users FROM stdin; DROP TABLE a;", "SELECT 1;", "COPY public.\(String(repeating: "x", count: 64)) FROM stdin;",
                      "COPY public.users (a) FROM stdin WHERE f(a);"])
    func keepsWhatIsNotACopy(statement: String) throws {
        let rows = try rows(FakeArchive(entries: [FakeArchive.Entry(kind: "TABLE DATA", name: "users", copy: statement, data: "1\n")]).data)
        #expect(rows.oddStatement == Data(statement.utf8) && rows.entries.isEmpty)
    }

    /// The tool stops at a zero.
    @Test func aZeroEndsAName() throws {
        #expect(try targets(FakeArchive.Entry(kind: "TABLE DATA\0x", name: "users\0 backup", data: "")) == ["public.users"])
        #expect(try targets(FakeArchive.Entry(kind: "TABLE DATA", name: "zzz", copy: "COPY public.users FROM stdin;\0 COPY public.zzz FROM stdin;", data: "")) == ["public.users"])
    }

    /// `pg_restore` can read it and this app does not. Then a name that could be two is an error.
    @Test func anUnknownFormatHasOnlyNamesWithoutDoubt() throws {
        var newer = FakeArchive.shop.data
        newer[6] = 17
        #expect(try rows(newer, list: "5; 0 1 TABLE DATA public users ana\n6; 1259 1 TABLE public users ana\n7; 0 1 TABLE DATA app ñandú ana\n").entries.map(\.target.text) == ["public.users", "app.ñandú"])
        for name in ["public users backup ana", "public users ana maría", "public users", "public us\u{FFFD}ers ana", "public \(String(repeating: "x", count: 700)) ana"] {
            #expect(throws: DBError.self) { try rows(newer, list: "5; 0 1 TABLE DATA \(name)\n") }
        }
    }

    /// Sizes and counts come from the file.
    @Test(.timeLimit(.minutes(1))) func brokenContentsAreNotAProblem() throws {
        let whole = FakeArchive.shop.data, end = try #require(whole.range(of: Data("1\n2\n".utf8))).lowerBound
        for cut in stride(from: 0, to: end - 40, by: 7) { #expect(try rows(whole.prefix(cut)).entries.isEmpty) }
        var random = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            var data = whole
            for _ in 0..<Int.random(in: 1...4, using: &random) { data[Int.random(in: 11..<end, using: &random)] = [0, 1, 0x7F, 0x80, 0xFF, UInt8.random(in: 0...255, using: &random)].randomElement(using: &random)! }
            do { _ = try rows(data) } catch is DBError {}
        }
    }

    @Test(.timeLimit(.minutes(1))) func readsManyEntriesInLittleTime() throws {
        let archive = FakeArchive(entries: (0..<20_000).map { FakeArchive.Entry(kind: "TABLE DATA", name: "t\($0)", copy: "COPY public.t\($0) (id) FROM stdin;\n", data: "") }).data
        let start = ContinuousClock.now
        #expect(try rows(archive).entries.count == 20_000)
        #expect(.now - start < .seconds(20))
    }
}
