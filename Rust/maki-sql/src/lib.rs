//! The door for Swift. `Sources/CMakiSQL/include/maki_sql.h` has the same declarations.

pub mod rewrite;

use rewrite::{Language, Refusal, STACK, rewrite};
use std::panic::catch_unwind;

#[repr(C)]
pub struct MakiSQLAnswer {
    /// 0: `bytes` is the statement. 1: it was not understood. 2: it does more than reading. 3: it is not the same when it is read again.
    /// 4: nothing is known. Except for 0, `bytes` is a sentence, and it can be empty.
    pub outcome: i32,
    /// UTF-8, without a zero at the end.
    pub bytes: *mut u8,
    pub count: usize,
}

fn answer(outcome: i32, text: String) -> MakiSQLAnswer {
    let bytes = Box::leak(text.into_bytes().into_boxed_slice());
    MakiSQLAnswer { outcome, bytes: bytes.as_mut_ptr(), count: bytes.len() }
}

/// In a thread of its own, for its stack.
fn rewrite_apart(text: String, language: Language) -> Option<Result<String, Refusal>> {
    let thread = std::thread::Builder::new().name("maki-sql".into()).stack_size(STACK).spawn(move || catch_unwind(|| rewrite(&text, language)).ok()).ok()?;
    thread.join().ok()?
}

/// # Safety
/// `bytes` has `count` bytes that can be read. The answer has to go to `maki_sql_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn maki_sql_rewrite(language: i32, bytes: *const u8, count: usize) -> MakiSQLAnswer {
    let language = match language {
        0 => Language::Postgres,
        1 => Language::MySql,
        2 => Language::Sqlite,
        3 => Language::BigQuery,
        _ => return answer(4, String::new()),
    };
    let text = if count == 0 { &[] } else { unsafe { std::slice::from_raw_parts(bytes, count) } };
    let Ok(text) = std::str::from_utf8(text) else { return answer(1, "The text is not UTF-8.".into()) };
    match rewrite_apart(text.to_owned(), language) {
        Some(Ok(statement)) => answer(0, statement),
        Some(Err(Refusal::Unreadable(reason))) => answer(1, reason),
        Some(Err(Refusal::NotARead(reason))) => answer(2, reason),
        Some(Err(Refusal::Unstable)) => answer(3, String::new()),
        None => answer(4, String::new()),
    }
}

/// # Safety
/// `answer` comes from `maki_sql_rewrite`, and is not used again.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn maki_sql_free(answer: MakiSQLAnswer) {
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(answer.bytes, answer.count)) });
}
