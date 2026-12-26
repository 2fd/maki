//! What a statement has to be so that an agent that only reads can send it, and how it is written again (RO-9).
//!
//! These are the rules, in order:
//!
//! 1. The library understands all of the text, and it is one statement.
//! 2. It is a query, or EXPLAIN of a query. SHOW, DESCRIBE and PRAGMA do not come here: this library loses parts of them, and `DBPolicy` has whole lists.
//! 3. No query in it, at any depth, writes, locks rows, or has INTO.
//! 4. It is written again from the tree. The comments and the hints are not in the tree, so they are gone.
//! 5. What was written is read again, and it has to give the same tree.

use sqlparser::ast::{Query, Select, SetExpr, Statement, Visit, VisitMut, Visitor, VisitorMut};
use sqlparser::dialect::{BigQueryDialect, Dialect, MySqlDialect, PostgreSqlDialect, SQLiteDialect};
use sqlparser::parser::{Parser, ParserError, ParserOptions};
use std::ops::ControlFlow;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Language {
    Postgres,
    MySql,
    Sqlite,
    BigQuery,
}

/// Why a statement is refused. Each text is a sentence for the agent.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The library does not understand it. The server could.
    Unreadable(String),
    NotARead(String),
    /// Rule 5.
    Unstable,
}

/// Longer texts are refused: a tree can be as deep as its text is long, and it is walked with recursion.
pub const LONGEST_TEXT: usize = 256 * 1024;
/// Only what is used takes memory.
pub const STACK: usize = 1 << 30;
/// A statement that is not longer stays in one line.
const LONGEST_LINE: usize = 100;

impl Language {
    fn dialect(self) -> Box<dyn Dialect> {
        match self {
            Language::Postgres => Box::new(PostgreSqlDialect {}),
            Language::MySql => Box::new(MySqlDialect {}),
            Language::Sqlite => Box::new(SQLiteDialect {}),
            Language::BigQuery => Box::new(BigQueryDialect {}),
        }
    }
}

/// Needs `STACK`.
pub fn rewrite(text: &str, language: Language) -> Result<String, Refusal> {
    if text.len() > LONGEST_TEXT {
        return Err(Refusal::Unreadable(format!("The statement is too long. The limit is {} KB.", LONGEST_TEXT / 1024)));
    }
    let mut statement = one_statement(text, language)?;
    check(&statement)?;
    let _ = VisitMut::visit(&mut statement, &mut HintRemover);
    let is_same = |written: &str| matches!(one_statement(written, language), Ok(again) if again == statement);
    let short = statement.to_string();
    if short.len() > LONGEST_LINE {
        // A line for each clause, for the person who reads it. It also moves the lines of a string that has several, and then it is not the same.
        let long = format!("{statement:#}");
        if is_same(&long) {
            return Ok(long);
        }
    }
    if is_same(&short) { Ok(short) } else { Err(Refusal::Unstable) }
}

fn one_statement(text: &str, language: Language) -> Result<Statement, Refusal> {
    let dialect = language.dialect();
    // Without `unescape`, a string keeps the characters that the agent wrote, and no rule about backslashes has to be right.
    let options = ParserOptions { trailing_commas: dialect.supports_trailing_commas(), ..ParserOptions::default() }.with_unescape(false);
    let statements = Parser::new(&*dialect).with_options(options).try_with_sql(text).and_then(|mut parser| parser.parse_statements());
    let mut statements = statements.map_err(|error| Refusal::Unreadable(explain(error)))?;
    match statements.len() {
        1 => Ok(statements.remove(0)),
        0 => Err(Refusal::Unreadable("There is no statement.".into())),
        count => Err(Refusal::NotARead(format!("There are {count} statements, and only one can run."))),
    }
}

fn explain(error: ParserError) -> String {
    match error {
        ParserError::TokenizerError(message) | ParserError::ParserError(message) => message,
        ParserError::RecursionLimitExceeded => "It has too many levels, one inside of another.".into(),
    }
}

// Rules 2 and 3.

fn check(statement: &Statement) -> Result<(), Refusal> {
    match Visit::visit(statement, &mut WriteFinder { depth: 0 }) {
        ControlFlow::Continue(()) => Ok(()),
        ControlFlow::Break(reason) => Err(Refusal::NotARead(reason.into())),
    }
}

struct WriteFinder {
    /// Statements that are open now. The outer one is 1.
    depth: usize,
}

impl Visitor for WriteFinder {
    type Break = &'static str;

    fn pre_visit_statement(&mut self, statement: &Statement) -> ControlFlow<Self::Break> {
        self.depth += 1;
        let is_read = match statement {
            Statement::Query(_) => true,
            // What it explains is a statement too, and is checked as one.
            Statement::Explain { .. } => self.depth == 1,
            _ => false,
        };
        if is_read { ControlFlow::Continue(()) } else { ControlFlow::Break("It is not only a query.") }
    }

    fn post_visit_statement(&mut self, _: &Statement) -> ControlFlow<Self::Break> {
        self.depth -= 1;
        ControlFlow::Continue(())
    }

    fn pre_visit_query(&mut self, query: &Query) -> ControlFlow<Self::Break> {
        if !query.locks.is_empty() {
            return ControlFlow::Break("It locks the rows that it reads.");
        }
        if writes(&query.body) { ControlFlow::Break("A part of it changes data.") } else { ControlFlow::Continue(()) }
    }

    fn pre_visit_select(&mut self, select: &Select) -> ControlFlow<Self::Break> {
        if select.into.is_some() { ControlFlow::Break("INTO stores the result.") } else { ControlFlow::Continue(()) }
    }
}

/// The queries inside of a body are visited on their own.
fn writes(body: &SetExpr) -> bool {
    match body {
        SetExpr::Select(_) | SetExpr::Query(_) | SetExpr::Values(_) | SetExpr::Table(_) => false,
        SetExpr::SetOperation { left, right, .. } => writes(left) || writes(right),
        SetExpr::Insert(_) | SetExpr::Update(_) | SetExpr::Delete(_) | SetExpr::Merge(_) => true,
    }
}

// Rule 4.

struct HintRemover;

impl VisitorMut for HintRemover {
    type Break = ();

    fn pre_visit_select(&mut self, select: &mut Select) -> ControlFlow<()> {
        select.optimizer_hints.clear();
        ControlFlow::Continue(())
    }
}
