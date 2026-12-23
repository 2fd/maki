#include "CSQLiteShim.h"
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>

/* SQLite sorts and groups in temporary files, and nothing limits them: a statement that only reads can fill the disk. SQLite knows how much it wrote only
 * when the statement ends, so this is the system of files of a connection, which counts what goes to its temporary ones and says that the disk is full before
 * it is. The database and its logs go straight to the one of SQLite. */

struct csqlite_files {
    sqlite3_vfs vfs;
    sqlite3_vfs *real;
    char name[40];
    sqlite3_int64 most;
    sqlite3_int64 reserve;
    /* Now, in all the temporary files of the connection. */
    sqlite3_int64 size;
    /* The size at which to look at the disk again. */
    sqlite3_int64 next_look;
    int refusal;
    int files;
    int is_dropped;
    /* Where SQLite puts them. */
    char folder[MAXPATHLEN];
};

typedef struct {
    sqlite3_file base;
    csqlite_files *owner;
    sqlite3_int64 size;
    /* The memory of this one is after the struct. */
    sqlite3_file *real;
} TemporaryFile;

/* Small ones are never refused, and the disk is looked at each time that this much more is there. */
static const sqlite3_int64 PACE = 32 << 20;

static const int TEMPORARY = SQLITE_OPEN_TEMP_DB | SQLITE_OPEN_TRANSIENT_DB | SQLITE_OPEN_TEMP_JOURNAL | SQLITE_OPEN_SUBJOURNAL;

static csqlite_files *owner(sqlite3_vfs *vfs) { return vfs->pAppData; }
static sqlite3_vfs *real(sqlite3_vfs *vfs) { return owner(vfs)->real; }

static void free_if_unused(csqlite_files *files) { if (files->is_dropped && files->files == 0) sqlite3_free(files); }

/* Whether they can have this many bytes more. */
static int has_room(csqlite_files *files, sqlite3_int64 bytes) {
    sqlite3_int64 size = files->size + bytes;
    if (files->most >= 0 && size > files->most) {
        files->refusal = CSQLITE_FILES_TOO_LARGE;
        return 0;
    }
    if (size < files->next_look) return 1;
    struct statfs disk;
    /* As much for them as for everything else. */
    if (files->folder[0] && statfs(files->folder, &disk) == 0 && (sqlite3_uint64)size + (sqlite3_uint64)files->reserve > (sqlite3_uint64)disk.f_bavail * disk.f_bsize) {
        files->refusal = CSQLITE_FILES_DISK_LOW;
        return 0;
    }
    files->next_look = size + PACE;
    return 1;
}

static void resize(TemporaryFile *file, sqlite3_int64 size) {
    file->owner->size += size - file->size;
    file->size = size;
}

/* Temporary files */

static int file_close(sqlite3_file *base) {
    TemporaryFile *file = (TemporaryFile *)base;
    int status = file->real->pMethods->xClose(file->real);
    resize(file, 0);
    if (file->owner->next_look > PACE + file->owner->size) file->owner->next_look = PACE + file->owner->size;
    file->owner->files--;
    base->pMethods = 0;
    free_if_unused(file->owner);
    return status;
}

static int file_read(sqlite3_file *base, void *bytes, int count, sqlite3_int64 place) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xRead(file, bytes, count, place);
}

static int file_write(sqlite3_file *base, const void *bytes, int count, sqlite3_int64 place) {
    TemporaryFile *file = (TemporaryFile *)base;
    sqlite3_int64 end = place + count;
    if (end > file->size && !has_room(file->owner, end - file->size)) return SQLITE_FULL;
    int status = file->real->pMethods->xWrite(file->real, bytes, count, place);
    /* Also after an error, which may have come after some of it. */
    if (end > file->size) resize(file, end);
    return status;
}

static int file_truncate(sqlite3_file *base, sqlite3_int64 size) {
    TemporaryFile *file = (TemporaryFile *)base;
    if (size > file->size && !has_room(file->owner, size - file->size)) return SQLITE_FULL;
    int status = file->real->pMethods->xTruncate(file->real, size);
    if (status == SQLITE_OK) resize(file, size);
    return status;
}

static int file_sync(sqlite3_file *base, int flags) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xSync(file, flags);
}

static int file_size(sqlite3_file *base, sqlite3_int64 *size) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xFileSize(file, size);
}

static int file_lock(sqlite3_file *base, int level) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xLock(file, level);
}

static int file_unlock(sqlite3_file *base, int level) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xUnlock(file, level);
}

static int file_check_lock(sqlite3_file *base, int *is_reserved) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xCheckReservedLock(file, is_reserved);
}

static int file_control(sqlite3_file *base, int operation, void *argument) {
    /* They make the file larger without writing in it. */
    if (operation == SQLITE_FCNTL_SIZE_HINT || operation == SQLITE_FCNTL_CHUNK_SIZE) return SQLITE_NOTFOUND;
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xFileControl(file, operation, argument);
}

static int file_sector_size(sqlite3_file *base) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xSectorSize(file);
}

static int file_characteristics(sqlite3_file *base) {
    sqlite3_file *file = ((TemporaryFile *)base)->real;
    return file->pMethods->xDeviceCharacteristics(file);
}

/* The first version, so without files in memory, where nothing would be counted. */
static const sqlite3_io_methods METHODS = {
    1, file_close, file_read, file_write, file_truncate, file_sync, file_size, file_lock, file_unlock, file_check_lock, file_control, file_sector_size,
    file_characteristics, 0, 0, 0, 0, 0, 0,
};

/* The system of files */

/* Asks where SQLite puts them, once. */
static void find_folder(csqlite_files *files, sqlite3_file *file) {
    char *path = 0;
    if (files->folder[0] || file->pMethods->xFileControl(file, SQLITE_FCNTL_TEMPFILENAME, &path) != SQLITE_OK || !path) return;
    char *end = strrchr(path, '/');
    if (end && end != path && end - path < (long)sizeof(files->folder)) memcpy(files->folder, path, (size_t)(end - path));
    sqlite3_free(path);
}

static int vfs_open(sqlite3_vfs *vfs, sqlite3_filename name, sqlite3_file *base, int flags, int *given) {
    csqlite_files *files = owner(vfs);
    if (!(flags & TEMPORARY)) return files->real->xOpen(files->real, name, base, flags, given);
    TemporaryFile *file = (TemporaryFile *)base;
    memset(file, 0, sizeof(*file));
    file->owner = files;
    file->real = (sqlite3_file *)(file + 1);
    file->real->pMethods = 0;
    int status = files->real->xOpen(files->real, name, file->real, flags, given);
    if (status != SQLITE_OK) {
        if (file->real->pMethods) file->real->pMethods->xClose(file->real);
        return status;
    }
    find_folder(files, file->real);
    files->files++;
    file->base.pMethods = &METHODS;
    return SQLITE_OK;
}

static int vfs_delete(sqlite3_vfs *vfs, const char *name, int must_sync) { return real(vfs)->xDelete(real(vfs), name, must_sync); }
static int vfs_access(sqlite3_vfs *vfs, const char *name, int flags, int *result) { return real(vfs)->xAccess(real(vfs), name, flags, result); }
static int vfs_full_name(sqlite3_vfs *vfs, const char *name, int size, char *output) { return real(vfs)->xFullPathname(real(vfs), name, size, output); }
static int vfs_random(sqlite3_vfs *vfs, int size, char *output) { return real(vfs)->xRandomness(real(vfs), size, output); }
static int vfs_sleep(sqlite3_vfs *vfs, int microseconds) { return real(vfs)->xSleep(real(vfs), microseconds); }
static int vfs_time(sqlite3_vfs *vfs, double *time) { return real(vfs)->xCurrentTime(real(vfs), time); }
static int vfs_time_64(sqlite3_vfs *vfs, sqlite3_int64 *time) { return real(vfs)->xCurrentTimeInt64(real(vfs), time); }
static int vfs_error(sqlite3_vfs *vfs, int size, char *output) { return real(vfs)->xGetLastError(real(vfs), size, output); }

/* Nothing loads extensions here. */
static void *vfs_load(sqlite3_vfs *vfs, const char *name) { (void)vfs; (void)name; return 0; }
static void vfs_load_error(sqlite3_vfs *vfs, int size, char *output) { (void)vfs; sqlite3_snprintf(size, output, "not allowed"); }
static void (*vfs_symbol(sqlite3_vfs *vfs, void *library, const char *name))(void) { (void)vfs; (void)library; (void)name; return 0; }
static void vfs_unload(sqlite3_vfs *vfs, void *library) { (void)vfs; (void)library; }

csqlite_files *csqlite_files_create(void) {
    sqlite3_vfs *real = sqlite3_vfs_find(0);
    /* Every SQLite of macOS has the second version. */
    if (!real || real->iVersion < 2 || !real->xCurrentTimeInt64) return 0;
    csqlite_files *files = sqlite3_malloc64(sizeof(*files));
    if (!files) return 0;
    memset(files, 0, sizeof(*files));
    files->real = real;
    files->most = -1;
    files->next_look = PACE;
    /* No two that exist at the same time have the same place. */
    sqlite3_snprintf((int)sizeof(files->name), files->name, "csqlite-%p", (void *)files);
    files->vfs = (sqlite3_vfs){
        .iVersion = 2, .szOsFile = (int)sizeof(TemporaryFile) + real->szOsFile, .mxPathname = real->mxPathname, .zName = files->name, .pAppData = files,
        .xOpen = vfs_open, .xDelete = vfs_delete, .xAccess = vfs_access, .xFullPathname = vfs_full_name, .xDlOpen = vfs_load, .xDlError = vfs_load_error,
        .xDlSym = vfs_symbol, .xDlClose = vfs_unload, .xRandomness = vfs_random, .xSleep = vfs_sleep, .xCurrentTime = vfs_time, .xGetLastError = vfs_error,
        .xCurrentTimeInt64 = vfs_time_64,
    };
    if (sqlite3_vfs_register(&files->vfs, 0) == SQLITE_OK) return files;
    sqlite3_free(files);
    return 0;
}

const char *csqlite_files_name(const csqlite_files *files) { return files->name; }
void csqlite_files_limit(csqlite_files *files, sqlite3_int64 most, sqlite3_int64 reserve) {
    files->most = most;
    files->reserve = reserve < 0 ? 0 : reserve;
}
sqlite3_int64 csqlite_files_size(const csqlite_files *files) { return files->size; }

int csqlite_files_refusal(csqlite_files *files) {
    int refusal = files->refusal;
    files->refusal = CSQLITE_FILES_FINE;
    return refusal;
}

void csqlite_files_drop(csqlite_files *files) {
    sqlite3_vfs_unregister(&files->vfs);
    files->is_dropped = 1;
    free_if_unused(files);
}
