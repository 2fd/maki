#ifndef CSQLITE_SHIM_H
#define CSQLITE_SHIM_H

#include <sqlite3.h>

/* What the SQLite of macOS needs from C: functions that Swift cannot call, because they take a variable number of arguments or a pointer that is not one,
 * and the parts that SQLite calls for each row or for each page. Everything else comes from `import SQLite3`. */

/* sqlite3_db_config() for the options that are on or off, such as SQLITE_DBCONFIG_DEFENSIVE.
 *
 * `value` is 1 to turn the option on, 0 to turn it off, and negative to leave it as it is. `state` gets what the option is afterwards.
 * Always look at `state`: an option that this SQLite does not have can answer SQLITE_OK, and then `state` is -1. */
int csqlite_db_config(sqlite3 *db, int option, int value, int *state);

/* SQLITE_TRANSIENT: SQLite makes its own copy of what it gets before the call returns. */
sqlite3_destructor_type csqlite_transient(void);

/* Puts others in the place of the functions of SQL that can take hours with a few megabytes and that nobody can stop: instr, replace, trim, ltrim, rtrim,
 * unhex, json_patch and jsonb_patch. The results are the same.
 *
 * `must_stop` is called now and then in the thread of the connection. When it says 1, the statement ends with SQLITE_INTERRUPT. json_patch, jsonb_patch and
 * unhex never ask: they fail when their arguments would take more than about a second. Both `must_stop` and `context` must live as long as the connection. */
int csqlite_replace_functions(sqlite3 *db, int (*must_stop)(void *), void *context);

/* Bytes that the connections of this thread can have together, and 0 for no limit. Over it, the statement ends with SQLITE_NOMEM and gives them back. The other
 * threads go on as they were. Returns 0 if SQLite does not let this program count its memory, and then there is no limit. */
int csqlite_memory_limit(sqlite3_int64 most);
/* Bytes that they have now. */
sqlite3_int64 csqlite_memory_used(void);
/* Whether the last SQLITE_NOMEM of this thread happened here. It is forgotten after this. */
int csqlite_memory_refusal(void);

/* The system of files (VFS) of one connection, which limits its temporary files: SQLite itself has no limit for them. For one thread at a time, as the
 * connection. */
typedef struct csqlite_files csqlite_files;

enum {
    CSQLITE_FILES_FINE = 0,
    /* They needed more than their limit. */
    CSQLITE_FILES_TOO_LARGE = 1,
    /* They were about to take more than what they leave free in their disk. */
    CSQLITE_FILES_DISK_LOW = 2
};

/* NULL if it cannot be made. */
csqlite_files *csqlite_files_create(void);
/* For sqlite3_open_v2(). */
const char *csqlite_files_name(const csqlite_files *files);
/* `most` is for all of them together, in bytes, and negative for no limit. They always leave free in the disk as much as they have and `reserve`. */
void csqlite_files_limit(csqlite_files *files, sqlite3_int64 most, sqlite3_int64 reserve);
/* Bytes that they have now. */
sqlite3_int64 csqlite_files_size(const csqlite_files *files);
/* Why the last SQLITE_FULL happened, if it was here. It is forgotten after this. */
int csqlite_files_refusal(csqlite_files *files);
/* After the connection closed. */
void csqlite_files_drop(csqlite_files *files);

#endif
