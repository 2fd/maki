#include "CSQLiteShim.h"

int csqlite_db_config(sqlite3 *db, int option, int value, int *state) {
    int current = -1;
    /* These take other arguments, and reading an int as one of them would be undefined. */
    if (db == 0 || option == SQLITE_DBCONFIG_MAINDBNAME || option == SQLITE_DBCONFIG_LOOKASIDE) {
        if (state) *state = current;
        return SQLITE_MISUSE;
    }
    int status = sqlite3_db_config(db, option, value, &current);
    if (state) *state = status == SQLITE_OK ? current : -1;
    return status;
}

sqlite3_destructor_type csqlite_transient(void) { return SQLITE_TRANSIENT; }
