#include "CSQLiteShim.h"

/* SQLite has a limit for its memory, but the one of macOS does not count what it takes, and it would be one for the whole process: a hostile file could leave the
 * database of the app itself without any. Each connection has a thread of its own, so this counts by thread. */

static sqlite3_mem_methods system_memory;
static int is_counted = 0;

static _Thread_local struct {
    /* What another thread frees is missing here, which only matters to a thread that ends. */
    sqlite3_int64 used, most;
    int was_refused;
} memory;

static int is_refused(sqlite3_int64 more) {
    if (memory.most <= 0 || more <= 0 || memory.used + more <= memory.most) return 0;
    memory.was_refused = 1;
    return 1;
}

static void *take(int size) {
    if (is_refused(size)) return 0;
    void *pointer = system_memory.xMalloc(size);
    if (pointer) memory.used += system_memory.xSize(pointer);
    return pointer;
}

static void give_back(void *pointer) {
    if (pointer) memory.used -= system_memory.xSize(pointer);
    system_memory.xFree(pointer);
}

static void *resize(void *pointer, int size) {
    sqlite3_int64 before = system_memory.xSize(pointer);
    if (is_refused(size - before)) return 0;
    void *other = system_memory.xRealloc(pointer, size);
    if (other) memory.used += system_memory.xSize(other) - before;
    return other;
}

/* SQLite only accepts it before its first use, which can be of any framework of the system, so it cannot wait for `main`. */
__attribute__((constructor)) static void count_memory(void) {
    if (sqlite3_config(SQLITE_CONFIG_GETMALLOC, &system_memory) != SQLITE_OK) return;
    sqlite3_mem_methods counted = system_memory;
    counted.xMalloc = take;
    counted.xFree = give_back;
    counted.xRealloc = resize;
    is_counted = sqlite3_config(SQLITE_CONFIG_MALLOC, &counted) == SQLITE_OK;
}

int csqlite_memory_limit(sqlite3_int64 most) {
    memory.most = most;
    return is_counted;
}

sqlite3_int64 csqlite_memory_used(void) { return memory.used; }

int csqlite_memory_refusal(void) {
    int was_refused = memory.was_refused;
    memory.was_refused = 0;
    return was_refused;
}
