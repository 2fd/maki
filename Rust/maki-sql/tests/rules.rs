//! The rules of `rewrite.rs`, one by one. The ones of `DBPolicy` (`ReadRewriterTests`) go through the C functions.

use maki_sql::rewrite::{LONGEST_TEXT, Language, Refusal, STACK, rewrite};

const ALL: [Language; 4] = [Language::Postgres, Language::MySql, Language::Sqlite, Language::BigQuery];

fn run(text: &str, language: Language) -> Result<String, Refusal> {
    let text = text.to_owned();
    std::thread::Builder::new().stack_size(STACK).spawn(move || rewrite(&text, language)).unwrap().join().unwrap()
}

#[test]
fn one_statement() {
    for language in ALL {
        assert_eq!(run("SELECT 1;", language), Ok("SELECT 1".into()));
        assert!(matches!(run("SELECT 1; SELECT 2", language), Err(Refusal::NotARead(_))));
        assert!(matches!(run("SELECT 1; DROP", language), Err(Refusal::Unreadable(_))));
        assert!(matches!(run(" -- nothing", language), Err(Refusal::Unreadable(_))));
    }
}

#[test]
fn only_queries() {
    for text in ["DELETE FROM t", "UPDATE t SET a = 1", "INSERT INTO t VALUES (1)", "DROP TABLE t", "CREATE TABLE t (a INT)", "COMMIT", "SHOW a", "EXPLAIN DELETE FROM t"] {
        for language in ALL {
            assert!(matches!(run(text, language), Err(Refusal::NotARead(_) | Refusal::Unreadable(_))), "{text} {language:?}");
        }
    }
}

#[test]
fn nothing_inside_writes() {
    for text in [
        "WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d",
        "SELECT (WITH d AS (UPDATE t SET a = 1 RETURNING a) SELECT a FROM d)",
        "SELECT 1 UNION (WITH d AS (INSERT INTO t VALUES (1) RETURNING *) SELECT 1)",
        "SELECT a INTO b FROM t",
        "SELECT 1 WHERE EXISTS (SELECT a INTO b FROM t)",
        "SELECT * FROM (SELECT * FROM t FOR UPDATE) x",
        "SELECT * FROM t FOR SHARE",
        "EXPLAIN SELECT * FROM t FOR UPDATE",
    ] {
        assert!(matches!(run(text, Language::Postgres), Err(Refusal::NotARead(_))), "{text}");
    }
}

#[test]
fn comments_and_hints_are_gone() {
    assert_eq!(run("-- a\nSELECT /*+ Set(x 1) */ 1 /* b */ -- c", Language::Postgres), Ok("SELECT 1".into()));
    assert_eq!(run("SELECT (SELECT /*+ SET_VAR(x=1) */ 1) # c", Language::MySql), Ok("SELECT (SELECT 1)".into()));
}

/// The library can take a quote away from the second one if it is not told to leave the strings alone. Then the rest would run.
#[test]
fn strings_stay_as_they_are() {
    for (text, language) in [
        (r"SELECT 'a\', '; x'", Language::Postgres),
        (r"SELECT 'a\''; DELETE FROM t --'", Language::Postgres),
        (r"SELECT E'\\', E'a\'b', $q$ ' $q$", Language::Postgres),
        (r#"SELECT 'a\\', 'it\'s', "x\"y", 'q''r', '\_%'"#, Language::MySql),
        (r"SELECT 'a\\', '''t'''", Language::BigQuery),
        ("SELECT 'one\n  two'", Language::Sqlite),
    ] {
        assert_eq!(run(text, language), Ok(text.into()));
    }
}

#[test]
fn long_texts_are_refused() {
    let list = |count: usize| format!("SELECT 1{}", "+1".repeat(count));
    assert!(run(&list(LONGEST_TEXT / 2 - 10), Language::Postgres).is_ok());
    assert!(matches!(run(&list(LONGEST_TEXT), Language::Postgres), Err(Refusal::Unreadable(_))));
}
