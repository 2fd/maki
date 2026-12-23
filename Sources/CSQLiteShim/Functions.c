#include "CSQLiteShim.h"
#include <limits.h>
#include <string.h>

/* What SQLite does inside of one instruction cannot be stopped: it only asks between two of them. The time of these functions is the product of the
 * lengths of their arguments, so a few megabytes take hours. The ones here give the same results, because the indexes and the generated columns of a file
 * can have them, and they ask while they work. */

typedef struct {
    int references;
    int (*must_stop)(void *);
    void *context;
    /* A database in memory, for the functions of SQLite that are only called when their arguments are short enough. */
    sqlite3 *plain;
    sqlite3_stmt *calls[4];
} Functions;

enum Plain { PLAIN_UNHEX, PLAIN_PATCH, PLAIN_BINARY_PATCH, PLAIN_REPLACE };


static void release(void *pointer) {
    Functions *functions = pointer;
    if (--functions->references > 0) return;
    for (int index = 0; index < 4; index++) sqlite3_finalize(functions->calls[index]);
    sqlite3_close_v2(functions->plain);
    sqlite3_free(functions);
}

/* Bytes compared between two questions: about a millisecond. */
enum { INTERVAL = 1 << 20, PIECE = 1 << 16, GLANCE = 32 };

typedef struct {
    Functions *functions;
    int left;
    int is_stopped;
} Work;

static Work begin(sqlite3_context *call) { return (Work){sqlite3_user_data(call), INTERVAL, 0}; }

/* Returns whether to go on. */
static inline int spend(Work *work, int bytes) {
    work->left -= bytes;
    if (work->left > 0) return !work->is_stopped;
    work->left = INTERVAL;
    if (work->functions->must_stop(work->functions->context)) work->is_stopped = 1;
    return !work->is_stopped;
}

static int is_equal(Work *work, const unsigned char *one, const unsigned char *other, int count) {
    /* Most of the times they differ here, and then there is nothing to count. */
    int start = count < GLANCE ? count : GLANCE;
    if (memcmp(one, other, (size_t)start) != 0) return 0;
    for (int piece; start < count; start += piece) {
        piece = count - start < PIECE ? count - start : PIECE;
        int differs = memcmp(one + start, other + start, (size_t)piece);
        if (!spend(work, piece) || differs) return 0;
    }
    return 1;
}

static void stop(sqlite3_context *call) { sqlite3_result_error_code(call, SQLITE_INTERRUPT); }

/* As the memory that SQLite takes for a function: never more than the longest value. */
static void *take(sqlite3_context *call, sqlite3_int64 bytes) {
    if (bytes > sqlite3_limit(sqlite3_context_db_handle(call), SQLITE_LIMIT_LENGTH, -1)) {
        sqlite3_result_error_toobig(call);
        return 0;
    }
    void *memory = sqlite3_malloc64((sqlite3_uint64)bytes);
    if (!memory) sqlite3_result_error_nomem(call);
    return memory;
}

/* instr(X, Y) */

static void find(sqlite3_context *call, int count, sqlite3_value **arguments) {
    (void)count;
    int type = sqlite3_value_type(arguments[0]), other = sqlite3_value_type(arguments[1]);
    if (type == SQLITE_NULL || other == SQLITE_NULL) return;
    int left = sqlite3_value_bytes(arguments[0]), length = sqlite3_value_bytes(arguments[1]);
    if (length == 0) {
        sqlite3_result_int(call, 1);
        return;
    }

    const unsigned char *text, *pattern;
    sqlite3_value *copies[2] = {0, 0};
    int is_text = type != SQLITE_BLOB || other != SQLITE_BLOB;
    if (!is_text) {
        text = sqlite3_value_blob(arguments[0]);
        pattern = sqlite3_value_blob(arguments[1]);
    } else if (type != SQLITE_BLOB && other != SQLITE_BLOB) {
        text = sqlite3_value_text(arguments[0]);
        pattern = sqlite3_value_text(arguments[1]);
    } else {
        /* A value that is read as text is a text from then on, also for the next function that gets it. */
        copies[0] = sqlite3_value_dup(arguments[0]);
        copies[1] = sqlite3_value_dup(arguments[1]);
        text = copies[0] ? sqlite3_value_text(copies[0]) : 0;
        pattern = copies[1] ? sqlite3_value_text(copies[1]) : 0;
        left = text ? sqlite3_value_bytes(copies[0]) : 0;
        length = pattern ? sqlite3_value_bytes(copies[1]) : 0;
        if (!text) pattern = 0;
    }
    if (!pattern || (left && !text)) {
        sqlite3_result_error_nomem(call);
    } else {
        Work work = begin(call);
        int place = 1;
        while (length <= left && (text[0] != pattern[0] || !is_equal(&work, text, pattern, length))) {
            place++;
            do {
                left--;
                text++;
            } while (is_text && left > 0 && (text[0] & 0xC0) == 0x80);
            if (!spend(&work, 1)) break;
        }
        if (work.is_stopped) stop(call); else sqlite3_result_int(call, length <= left ? place : 0);
    }
    sqlite3_value_free(copies[0]);
    sqlite3_value_free(copies[1]);
}

/* Functions of SQLite itself */

/* Calls one of them in a database that has nothing else.
 * Returns the type of what it gave, or 0 if it failed. */
static int call_plain(sqlite3_context *call, int count, sqlite3_value **arguments, enum Plain which) {
    static const char *const all[] = {"SELECT unhex(?1, ?2)", "SELECT json_patch(?1, ?2)", "SELECT jsonb_patch(?1, ?2)", "SELECT replace(?1, ?2, ?3)"};
    Functions *functions = sqlite3_user_data(call);
    if (!functions->plain && sqlite3_open_v2(":memory:", &functions->plain, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, 0) != SQLITE_OK) {
        sqlite3_close_v2(functions->plain);
        functions->plain = 0;
        sqlite3_result_error_nomem(call);
        return 0;
    }
    int status = functions->calls[which] ? SQLITE_OK : sqlite3_prepare_v2(functions->plain, all[which], -1, &functions->calls[which], 0);
    sqlite3_stmt *statement = functions->calls[which];
    for (int index = 0; index < count && status == SQLITE_OK; index++) status = sqlite3_bind_value(statement, index + 1, arguments[index]);
    if (status == SQLITE_OK) status = sqlite3_step(statement);
    int type = status == SQLITE_ROW ? sqlite3_column_type(statement, 0) : 0;
    if (type) {
        switch (type) {
        case SQLITE_TEXT: {
            const char *text = (const char *)sqlite3_column_text(statement, 0);
            sqlite3_result_text64(call, text, (sqlite3_uint64)sqlite3_column_bytes(statement, 0), SQLITE_TRANSIENT, SQLITE_UTF8);
            break;
        }
        case SQLITE_BLOB: {
            const void *bytes = sqlite3_column_blob(statement, 0);
            /* Without bytes there is no pointer, and SQLite would take it for NULL. */
            sqlite3_result_blob64(call, bytes ? bytes : "", (sqlite3_uint64)sqlite3_column_bytes(statement, 0), SQLITE_TRANSIENT);
            break;
        }
        case SQLITE_INTEGER: sqlite3_result_int64(call, sqlite3_column_int64(statement, 0)); break;
        case SQLITE_FLOAT: sqlite3_result_double(call, sqlite3_column_double(statement, 0)); break;
        default: sqlite3_result_null(call);
        }
    } else {
        sqlite3_result_error(call, sqlite3_errmsg(functions->plain), -1);
        if (status == SQLITE_NOMEM || status == SQLITE_TOOBIG) sqlite3_result_error_code(call, status);
    }
    sqlite3_reset(statement);
    sqlite3_clear_bindings(statement);
    return type;
}

/* Whether the time of a function, which goes with this product, is short. The limits are about a second. */
static int is_short(sqlite3_context *call, sqlite3_value **arguments, const char *name, sqlite3_int64 most) {
    sqlite3_int64 first = sqlite3_value_bytes(arguments[0]), second = sqlite3_value_bytes(arguments[1]);
    if (first == 0 || second <= most / first) return 1;
    char *message = sqlite3_mprintf("the values of %s() are too long together, and it could not be stopped", name);
    if (message) sqlite3_result_error(call, message, -1); else sqlite3_result_error_nomem(call);
    sqlite3_free(message);
    return 0;
}

static void from_hexadecimal(sqlite3_context *call, int count, sqlite3_value **arguments) {
    if (is_short(call, arguments, "unhex", 1LL << 32)) call_plain(call, count, arguments, PLAIN_UNHEX);
}

static void patch(sqlite3_context *call, int count, sqlite3_value **arguments) {
    if (!is_short(call, arguments, "json_patch", 1LL << 35)) return;
    /* Other functions of JSON take it for JSON, and not for a text, because of this mark. */
    if (call_plain(call, count, arguments, PLAIN_PATCH) == SQLITE_TEXT) sqlite3_result_subtype(call, 'J');
}

static void patch_binary(sqlite3_context *call, int count, sqlite3_value **arguments) {
    if (is_short(call, arguments, "jsonb_patch", 1LL << 35)) call_plain(call, count, arguments, PLAIN_BINARY_PATCH);
}

/* replace(X, Y, Z) */

/* Returns `output`, or a larger one with room for `needed`. On an error it is freed. */
static unsigned char *grow(sqlite3_context *call, unsigned char *output, sqlite3_int64 *room, sqlite3_int64 needed) {
    if (needed - 1 > sqlite3_limit(sqlite3_context_db_handle(call), SQLITE_LIMIT_LENGTH, -1)) {
        sqlite3_free(output);
        sqlite3_result_error_toobig(call);
        return 0;
    }
    if (needed <= *room) return output;
    *room = needed + needed / 2;
    unsigned char *larger = sqlite3_realloc64(output, (sqlite3_uint64)*room);
    if (larger) return larger;
    sqlite3_free(output);
    sqlite3_result_error_nomem(call);
    return 0;
}

static void replace(sqlite3_context *call, int count, sqlite3_value **arguments) {
    const unsigned char *text = sqlite3_value_text(arguments[0]);
    if (!text) return;
    int length = sqlite3_value_bytes(arguments[0]);
    const unsigned char *pattern = sqlite3_value_text(arguments[1]);
    if (!pattern) return;
    if (pattern[0] == 0) {
        /* What comes out is not the same in all the versions. */
        call_plain(call, count, arguments, PLAIN_REPLACE);
        return;
    }
    int width = sqlite3_value_bytes(arguments[1]);
    const unsigned char *substitute = sqlite3_value_text(arguments[2]);
    if (!substitute) return;
    int added = sqlite3_value_bytes(arguments[2]);

    sqlite3_int64 room = (sqlite3_int64)length + 1, end = 0;
    unsigned char *output = take(call, room);
    if (!output) return;
    Work work = begin(call);
    int place = 0;
    while (place <= length - width && spend(&work, 1)) {
        if (text[place] != pattern[0] || !is_equal(&work, text + place, pattern, width)) {
            output[end++] = text[place++];
            continue;
        }
        place += width;
        /* With what is left of the text, and its zero. */
        output = grow(call, output, &room, end + added + (length - place) + 1);
        if (!output) return;
        memcpy(output + end, substitute, (size_t)added);
        end += added;
        spend(&work, added);
    }
    if (work.is_stopped) {
        sqlite3_free(output);
        stop(call);
        return;
    }
    memcpy(output + end, text + place, (size_t)(length - place));
    end += length - place;
    output[end] = 0;
    sqlite3_result_text64(call, (char *)output, (sqlite3_uint64)end, sqlite3_free, SQLITE_UTF8);
}

/* trim(X, Y), ltrim(X, Y) and rtrim(X, Y) */

typedef struct {
    const unsigned char *start;
    int length;
} Character;

static const unsigned char *next(const unsigned char *text) {
    if (*text++ >= 0xC0) while ((*text & 0xC0) == 0x80) text++;
    return text;
}

/* The bytes that one of the characters takes at a side of the text, or 0. */
static int find_character(Work *work, const unsigned char *text, int length, const Character *characters, int count, int is_end) {
    for (int index = 0; index < count; index++) {
        int size = characters[index].length;
        if (size <= length && is_equal(work, is_end ? text + length - size : text, characters[index].start, size)) return size;
        if (!spend(work, 1)) return 0;
    }
    return 0;
}

static void trim_sides(sqlite3_context *call, int count, sqlite3_value **arguments, int has_start, int has_end) {
    if (sqlite3_value_type(arguments[0]) == SQLITE_NULL) return;
    const unsigned char *text = sqlite3_value_text(arguments[0]);
    if (!text) return;
    int length = sqlite3_value_bytes(arguments[0]);

    Character space = {(const unsigned char *)" ", 1}, *characters = &space;
    int total = 1;
    if (count > 1) {
        const unsigned char *set = sqlite3_value_text(arguments[1]);
        if (!set) return;
        total = 0;
        for (const unsigned char *place = set; *place; total++) place = next(place);
        characters = 0;
        if (total > 0) {
            characters = take(call, (sqlite3_int64)total * (sqlite3_int64)sizeof(Character));
            if (!characters) return;
            for (int index = 0; index < total; index++) {
                const unsigned char *end = next(set);
                characters[index] = (Character){set, (int)(end - set)};
                set = end;
            }
        }
    }
    Work work = begin(call);
    int size;
    while (has_start && length > 0 && (size = find_character(&work, text, length, characters, total, 0)) > 0) {
        text += size;
        length -= size;
    }
    while (has_end && length > 0 && (size = find_character(&work, text, length, characters, total, 1)) > 0) length -= size;
    if (work.is_stopped) stop(call); else sqlite3_result_text(call, (const char *)text, length, SQLITE_TRANSIENT);
    if (characters != &space) sqlite3_free(characters);
}

static void trim(sqlite3_context *call, int count, sqlite3_value **arguments) { trim_sides(call, count, arguments, 1, 1); }
static void trim_start(sqlite3_context *call, int count, sqlite3_value **arguments) { trim_sides(call, count, arguments, 1, 0); }
static void trim_end(sqlite3_context *call, int count, sqlite3_value **arguments) { trim_sides(call, count, arguments, 0, 1); }

int csqlite_replace_functions(sqlite3 *db, int (*must_stop)(void *), void *context) {
    static const struct {
        const char *name;
        int count;
        void (*function)(sqlite3_context *, int, sqlite3_value **);
        int flags;
    } all[] = {
        {"instr", 2, find, 0},
        {"replace", 3, replace, 0},
        {"trim", 1, trim, 0},
        {"trim", 2, trim, 0},
        {"ltrim", 1, trim_start, 0},
        {"ltrim", 2, trim_start, 0},
        {"rtrim", 1, trim_end, 0},
        {"rtrim", 2, trim_end, 0},
        {"unhex", 2, from_hexadecimal, 0},
        {"json_patch", 2, patch, SQLITE_RESULT_SUBTYPE},
        {"jsonb_patch", 2, patch_binary, 0},
    };
    Functions *functions = sqlite3_malloc64(sizeof(Functions));
    if (!functions) return SQLITE_NOMEM;
    /* One of this call, so that a failure in the first does not free it. */
    *functions = (Functions){.references = 1, .must_stop = must_stop, .context = context};
    int status = SQLITE_OK;
    for (size_t index = 0; index < sizeof(all) / sizeof(all[0]) && status == SQLITE_OK; index++) {
        functions->references++;
        /* On an error, SQLite calls `release` too. */
        status = sqlite3_create_function_v2(db, all[index].name, all[index].count, SQLITE_UTF8 | SQLITE_DETERMINISTIC | SQLITE_INNOCUOUS | all[index].flags, functions,
                                            all[index].function, 0, 0, release);
    }
    release(functions);
    return status;
}
