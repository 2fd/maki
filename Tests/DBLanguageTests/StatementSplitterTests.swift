import DBLanguage
import Testing

@Suite struct StatementSplitterTests {
    private func split(_ text: String, _ language: QueryLanguage) -> [String] {
        let statements = StatementSplitter.split(text, language: language)
        for statement in statements { #expect(slice(text, statement.range) == statement.text) }
        return statements.map(\.text)
    }

    @Test func splitsOnTopLevelSemicolons() {
        #expect(split("SELECT 1; SELECT ';' ;\n\n;;/* ; */ -- ;\n; SELECT 2 -- x", .sql(.postgres)) == ["SELECT 1", "SELECT ';'", "SELECT 2 -- x"])
        #expect(split("  \n -- only a comment\n", .sql(.postgres)).isEmpty)
        #expect(split("", .sql(.mysql)).isEmpty)
        #expect(split("SELECT $$ ; $$; SELECT 2", .sql(.postgres)) == ["SELECT $$ ; $$", "SELECT 2"])
    }

    @Test func keepsLeadingComments() {
        #expect(split("SELECT 1;\n/*+ SeqScan(a) */ SELECT 2;", .sql(.postgres)) == ["SELECT 1", "/*+ SeqScan(a) */ SELECT 2"])
    }

    @Test func parenthesesDoNotHideASecondStatement() {
        #expect(split("SELECT (1; DROP TABLE x", .sql(.postgres)) == ["SELECT (1", "DROP TABLE x"])
    }

    @Test func keepsRoutineBodiesWhole() {
        let function = """
            CREATE OR REPLACE FUNCTION f(a int) RETURNS int LANGUAGE sql BEGIN ATOMIC SELECT CASE WHEN a > 1 THEN 1 END; SELECT 2; END
            """
        #expect(split("\(function); SELECT 3", .sql(.postgres)) == [function, "SELECT 3"])
        let rule = "CREATE RULE r AS ON INSERT TO t DO ALSO (DELETE FROM a; DELETE FROM b)"
        #expect(split("\(rule); SELECT 3", .sql(.postgres)) == [rule, "SELECT 3"])
        let procedure = """
            CREATE PROCEDURE p() BEGIN IF 1 THEN SELECT 1; END IF; CASE x WHEN 1 THEN SELECT 2; END CASE; SELECT t.begin, t.end; END
            """
        #expect(split("\(procedure); SELECT 3", .sql(.mysql)) == [procedure, "SELECT 3"])
        // Transactions are not routine bodies.
        #expect(split("BEGIN; SELECT 1; END;", .sql(.postgres)) == ["BEGIN", "SELECT 1", "END"])
    }

    @Test func honoursDelimiterLines() {
        let text = """
            SELECT 1;
            DELIMITER $$
            CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW BEGIN SET @a = '$$'; END$$
            SELECT 2 $$
            delimiter ;
            SELECT 3; SELECT 4
            """
        #expect(split(text, .sql(.mysql)) == [
            "SELECT 1", "CREATE TRIGGER t BEFORE INSERT ON a FOR EACH ROW BEGIN SET @a = '$$'; END", "SELECT 2", "SELECT 3", "SELECT 4",
        ])
        #expect(split("DELIMITER //\nSELECT 1; SELECT 2//\nSELECT 3", .sql(.mysql)) == ["SELECT 1; SELECT 2", "SELECT 3"])
        // Only at the start of a line and between statements.
        #expect(split("SELECT 1 AS\nDELIMITER $$\n; SELECT 2", .sql(.mysql)).count == 2)
        #expect(split("DELIMITER //\nSELECT 1; SELECT 2", .sql(.postgres)) == ["DELIMITER //\nSELECT 1", "SELECT 2"])
    }

    /// `pg_dump` writes these names without quotes, because the grammar allows it. Taking them as a body would join the rest of the text.
    @Test func aNameLikeBeginOpensNoBody() {
        let function = "CREATE FUNCTION public.f(begin date, \"end\" date) RETURNS TABLE(begin date) LANGUAGE sql AS $$ SELECT 1; $$"
        #expect(split("\(function); SELECT 2", .sql(.postgres)) == [function, "SELECT 2"])
        let trigger = "CREATE TRIGGER begin BEFORE INSERT ON t FOR EACH ROW EXECUTE FUNCTION f()"
        #expect(split("\(trigger); SELECT 2", .sql(.postgres)) == [trigger, "SELECT 2"])
        let body = "CREATE FUNCTION f(begin int) RETURNS trigger BEGIN ATOMIC SELECT 1; END"
        #expect(split("\(body); SELECT 2", .sql(.postgres)) == [body, "SELECT 2"])
    }

    @Test func aDelimiterInsideAWordLosesNothing() {
        #expect(split("DELIMITER $$\nSELECT 1$$SELECT 2$$b$$", .sql(.mysql)) == ["SELECT 1", "SELECT 2", "b"])
        #expect(split("DELIMITER =\nSELECT 1 <=> 2=", .sql(.mysql)) == ["SELECT 1 <", "> 2"])
        #expect(split("DELIMITER ab\nSELECT xab @y ab SELECT @zab", .sql(.mysql)) == ["SELECT x", "@y", "SELECT @z"])
    }

    @Test func aDelimiterLineCanHaveBlanksBefore() {
        #expect(split("SELECT 1;\n \t DELIMITER //\nSELECT 2; SELECT 3//", .sql(.mysql)) == ["SELECT 1", "SELECT 2; SELECT 3"])
    }

    @Test func splitsConsoleLines() {
        #expect(split("GET a\r\n\n  SET b \"x;y\"  \n", .redis) == ["GET a", "SET b \"x;y\""])
        #expect(split("get a\nstats", .memcached) == ["get a", "stats"])
    }

    @Test func splitsMongoCommands() {
        let text = """
            // first
            db.a.find({
              x: 1,
            })
              .limit(5)
            db.b.find({t: "db.c.find()"}); show dbs
            { ping: 1 }
            """
        #expect(split(text, .mongo) == ["// first\ndb.a.find({\n  x: 1,\n})\n  .limit(5)", "db.b.find({t: \"db.c.find()\"})", "show dbs", "{ ping: 1 }"])
    }

    @Test func findsTheStatementAtTheCursor() {
        let text = "SELECT 1; SELECT 2;\n\nSELECT 3"
        func statement(_ offset: Int) -> String? { StatementSplitter.statement(at: offset, in: text, language: .sql(.postgres))?.text }
        #expect(statement(0) == "SELECT 1")
        #expect(statement(8) == "SELECT 1")
        #expect(statement(9) == "SELECT 1")
        #expect(statement(10) == "SELECT 2")
        #expect(statement(19) == "SELECT 2")
        #expect(statement(20) == "SELECT 3")
        #expect(statement(29) == "SELECT 3")
        #expect(statement(9_999) == "SELECT 3")
        #expect(statement(-1) == "SELECT 1")
        #expect(StatementSplitter.statement(at: 0, in: " \n", language: .sql(.postgres)) == nil)
    }
}
