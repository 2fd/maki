// The Rust library of `Rust/maki-sql`, whose lib.rs has the same declarations.
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct {
    int32_t outcome;
    uint8_t *_Nonnull bytes;
    size_t count;
} MakiSQLAnswer;

/// 0 PostgreSQL, 1 MySQL, 2 SQLite, 3 BigQuery.
MakiSQLAnswer maki_sql_rewrite(int32_t language, const uint8_t *_Nullable bytes, size_t count);
void maki_sql_free(MakiSQLAnswer answer);
