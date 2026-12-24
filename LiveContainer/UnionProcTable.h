//
//  UnionProcTable.h
//  Union
//
//  A shared process table for Union's separate guest processes.
//
//  LiveContainer already runs guest apps as separate processes (the LiveProcess
//  app-extension, one per multitasking window). On stock iOS each of those is a
//  sandboxed process that can only ever see itself, so a package manager or a
//  shell running inside one has no idea the others exist.
//
//  This module gives them a single view of each other, the way a normal Unix
//  system has one process table. The host (which spawns every guest and learns
//  its pid) writes one record per live guest into a small fixed-size file in
//  the shared app-group container; any guest can read the whole set. It is the
//  userspace stand-in for a kernel process table — no real kernel, no real
//  privilege, just a coherent list the guests agree on.
//
//  Reimplemented independently from public Darwin/POSIX headers. Best-effort
//  throughout: every call fails quietly and never crashes its caller. Reads are
//  only surfaced to a guest when its system stand-ins are on (fake-jailbreak /
//  per-app UnionStandIns), so ordinary apps are unaffected.
//

#ifndef UNION_PROC_TABLE_H
#define UNION_PROC_TABLE_H

#import <Foundation/Foundation.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/stat.h>

#define UNION_PROC_CAP   128   /* most guests we track at once */
#define UNION_PROC_COMM  32
#define UNION_PROC_BUNDLE 128
#define UNION_PROC_FLAG_INUSE 1u

typedef struct {
    int32_t  pid;
    int32_t  ppid;
    uint32_t flags;                     /* UNION_PROC_FLAG_INUSE */
    double   startTime;                 /* CFAbsoluteTime when registered */
    char     comm[UNION_PROC_COMM];     /* short name, NUL-terminated */
    char     bundle[UNION_PROC_BUNDLE]; /* bundle id, NUL-terminated */
} UnionProcRecord;

/* LCSharedUtils already resolves the app-group id in both host and guest; we
   only forward-declare the class method so this header needs none of its headers.
   The real implementation lives in LCSharedUtils. */
@interface NSObject (UnionLCSharedUtilsAppGroup)
+ (NSString *)appGroupID;
@end

/* Absolute path of the table file in the shared app-group container, or nil. */
static inline NSString *UnionProcTablePath(void) {
    Class shared = NSClassFromString(@"LCSharedUtils");
    if (!shared) return nil;
    NSString *gid = [shared appGroupID];
    if (gid.length == 0 || [gid isEqualToString:@"Unknown"]) return nil;
    NSURL *container = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:gid];
    if (!container) return nil;
    return [container.path stringByAppendingPathComponent:@"UnionProcTable.bin"];
}

/* Open the table file (creating and sizing it on first use). Returns fd or -1. */
static inline int UnionProcTableOpen(int flags) {
    NSString *path = UnionProcTablePath();
    if (!path) return -1;
    int fd = open(path.fileSystemRepresentation, flags | O_CREAT, 0644);
    if (fd < 0) return -1;
    off_t want = (off_t)UNION_PROC_CAP * (off_t)sizeof(UnionProcRecord);
    struct stat st;
    if (fstat(fd, &st) == 0 && st.st_size < want) {
        if (ftruncate(fd, want) != 0) { /* keep going; pread handles short files */ }
    }
    return fd;
}

/* Register (or refresh) a live guest. Returns 0 on success, -1 otherwise. */
static inline int UnionProcRegister(int pid, int ppid, const char *comm, const char *bundle) {
    if (pid <= 0) return -1;
    int fd = UnionProcTableOpen(O_RDWR);
    if (fd < 0) return -1;
    int rc = -1;
    if (flock(fd, LOCK_EX) == 0) {
        UnionProcRecord rec;
        int freeSlot = -1, slot = -1;
        for (int i = 0; i < UNION_PROC_CAP; i++) {
            ssize_t n = pread(fd, &rec, sizeof(rec), (off_t)i * sizeof(rec));
            if (n != (ssize_t)sizeof(rec)) { if (freeSlot < 0) freeSlot = i; continue; }
            if ((rec.flags & UNION_PROC_FLAG_INUSE) && rec.pid == pid) { slot = i; break; }
            if (!(rec.flags & UNION_PROC_FLAG_INUSE) && freeSlot < 0) freeSlot = i;
        }
        if (slot < 0) slot = freeSlot;
        if (slot >= 0) {
            memset(&rec, 0, sizeof(rec));
            rec.pid = pid;
            rec.ppid = ppid;
            rec.flags = UNION_PROC_FLAG_INUSE;
            rec.startTime = CFAbsoluteTimeGetCurrent();
            if (comm)   strlcpy(rec.comm, comm, sizeof(rec.comm));
            if (bundle) strlcpy(rec.bundle, bundle, sizeof(rec.bundle));
            if (pwrite(fd, &rec, sizeof(rec), (off_t)slot * sizeof(rec)) == (ssize_t)sizeof(rec)) rc = 0;
        }
        flock(fd, LOCK_UN);
    }
    close(fd);
    return rc;
}

/* Remove a guest from the table (on termination). */
static inline void UnionProcUnregister(int pid) {
    if (pid <= 0) return;
    int fd = UnionProcTableOpen(O_RDWR);
    if (fd < 0) return;
    if (flock(fd, LOCK_EX) == 0) {
        UnionProcRecord rec;
        for (int i = 0; i < UNION_PROC_CAP; i++) {
            if (pread(fd, &rec, sizeof(rec), (off_t)i * sizeof(rec)) != (ssize_t)sizeof(rec)) continue;
            if ((rec.flags & UNION_PROC_FLAG_INUSE) && rec.pid == pid) {
                memset(&rec, 0, sizeof(rec));
                pwrite(fd, &rec, sizeof(rec), (off_t)i * sizeof(rec));
            }
        }
        flock(fd, LOCK_UN);
    }
    close(fd);
}

/* Fill `out` with up to `maxCount` live records; returns the count written.
   Records whose process is provably gone (kill(pid,0) -> ESRCH) are skipped. */
static inline int UnionProcSnapshot(UnionProcRecord *out, int maxCount) {
    if (!out || maxCount <= 0) return 0;
    int fd = UnionProcTableOpen(O_RDWR);
    if (fd < 0) return 0;
    int count = 0;
    if (flock(fd, LOCK_SH) == 0) {
        UnionProcRecord rec;
        for (int i = 0; i < UNION_PROC_CAP && count < maxCount; i++) {
            if (pread(fd, &rec, sizeof(rec), (off_t)i * sizeof(rec)) != (ssize_t)sizeof(rec)) continue;
            if (!(rec.flags & UNION_PROC_FLAG_INUSE)) continue;
            /* skip entries whose process is certainly dead; keep on EPERM/uncertain */
            if (rec.pid != getpid() && kill(rec.pid, 0) != 0 && errno == ESRCH) continue;
            out[count++] = rec;
        }
        flock(fd, LOCK_UN);
    }
    close(fd);
    return count;
}

#endif /* UNION_PROC_TABLE_H */
