//
//  SystemStandIns.m
//  LiveContainer
//
//  For apps made to run outside the sandbox (often shared as .tipa). Union
//  can't give them that access, so when "Stand in for system access" is on for
//  an app (LCAppInfo "UnionStandIns"), it gets ordinary replacements:
//
//  - Files: a path the app can't reach leads to the same path in a private
//    folder of its own, "Documents/System Files". Nothing outside is read or
//    changed. Paths that do work (and files the user picked) are untouched.
//  - App list: the apps on this iPhone, which Union saved from the iPhone's
//    installer through the pairing tunnel, plus the ones in Union.
//  - Installing: the .ipa is handed to Union, which asks, signs and installs.
//  - Entitlement checks: the app is told it has what it was made with. That
//    only gets it past its own checks. iOS still decides what it can do.
//  - Other running apps: the app sees only itself and the apps Union knows.
//    The real process list is never touched.
//  - Hardware (IOKit): direct hardware calls fail cleanly instead of closing
//    the app. No real hardware access is given.
//  - Private data (TCC): protected-data checks are answered "ask the user", so
//    the app keeps running and iOS still prompts before any real access.
//  - Picked folder: a real folder the user chose in Files is made reachable at
//    its own path and at "System Files/Shared".
//
//  None of these give real system access. They only keep more apps from
//  crashing at launch.
//
//  Install links (itms-services://, sidestore://install...) are offered to
//  Union for every app.
//

@import UIKit;
@import ObjectiveC;
#import "../LiveContainer/UnionProcTable.h"
#include <dlfcn.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/mach.h>
#include <spawn.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#import "../LiveContainer/utils.h"
#import "SystemAppSubstitutes.h"

static BOOL LCStandInsOn(void) {
    static BOOL on;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Per-app "stand in for system access", OR the global fake-jailbreak
        // environment (default on). The latter lets every guest — .ipa as well
        // as .deb — see a writable fake root without being reinstalled.
        BOOL perApp = [NSUserDefaults.guestAppInfo[@"UnionStandIns"] boolValue];
        id globalFJB = [NSUserDefaults.lcSharedDefaults objectForKey:@"UnionFakeJailbreak"];
        BOOL globalOn = globalFJB ? [globalFJB boolValue] : YES;
        on = NSUserDefaults.lcGuestAppId && !NSUserDefaults.isSideStore && (perApp || globalOn);
    });
    return on;
}

#pragma mark - Files

static char LCFakeRoot[PATH_MAX];
static char *LCOwnFolders[12];
static int LCOwnFolderCount;

// Removes "//", "." and ".." and a leading /private, without touching the disk.
static bool LCCleanPath(const char *path, char *out) {
    size_t length = 0;
    const char *p = path;
    while(*p) {
        while(*p == '/') p++;
        const char *end = p;
        while(*end && *end != '/') end++;
        size_t size = end - p;
        if(size == 2 && p[0] == '.' && p[1] == '.') {
            while(length > 0 && out[--length] != '/') {}
        } else if(size > 0 && !(size == 1 && p[0] == '.')) {
            if(length + size + 2 > PATH_MAX) return false;
            out[length++] = '/';
            memcpy(out + length, p, size);
            length += size;
        }
        p = end;
    }
    if(length == 0) out[length++] = '/';
    out[length] = 0;
    if(!strncmp(out, "/private/", 9)) {
        const char *rest = out + 8;
        if(!strncmp(rest, "/var", 4) || !strncmp(rest, "/etc", 4) || !strncmp(rest, "/tmp", 4)) {
            memmove(out, rest, strlen(rest) + 1);
        }
    }
    return true;
}

static bool LCIsInside(const char *path, const char *folder) {
    size_t length = strlen(folder);
    return !strncmp(path, folder, length) && (path[length] == 0 || path[length] == '/');
}

static void LCAddOwnFolder(const char *path) {
    char clean[PATH_MAX];
    if(!path || path[0] != '/' || LCOwnFolderCount == 12) return;
    if(LCCleanPath(path, clean) && clean[1]) LCOwnFolders[LCOwnFolderCount++] = strdup(clean);
}

// YES if `path` can't be reached and leads to the private folder instead.
static bool LCMapPathQuietly(const char *path, char *out) {
    if(!path || path[0] != '/') return false;
    char clean[PATH_MAX];
    if(!LCCleanPath(path, clean)) return false;
    for(int i = 0; i < LCOwnFolderCount; i++) {
        if(LCIsInside(clean, LCOwnFolders[i])) return false;
    }
    if(LCIsInside(clean, "/dev")) return false;

    // iOS lets apps see that these exist, but not what is in them.
    bool alwaysMap = !strcmp(clean, "/") || !strcmp(clean, "/private") || !strcmp(clean, "/var") || !strcmp(clean, "/var/mobile");
    if(!alwaysMap) {
        int savedErrno = errno;
        bool reachable = access(clean, R_OK) == 0;
        if(!reachable) {
            char parent[PATH_MAX];
            strlcpy(parent, clean, sizeof(parent));
            char *slash = strrchr(parent, '/');
            slash[slash == parent ? 1 : 0] = 0;
            reachable = access(parent, W_OK) == 0;
        }
        errno = savedErrno;
        if(reachable) return false;
    }
    return snprintf(out, PATH_MAX, "%s%s", LCFakeRoot, clean[1] ? clean : "") < PATH_MAX;
}

// `operation` is what the app did, for the log.
static bool LCMapPath(const char *operation, const char *path, char *out) {
    if(!LCMapPathQuietly(path, out)) return false;
    int savedErrno = errno;
    bool exists = access(out, F_OK) == 0;
    errno = savedErrno;
    char key[PATH_MAX + 80];
    snprintf(key, sizeof(key), "%s %d %s", operation, exists, path);
    LCStandInLogOnce(key, "File, %s: %s -> System Files (%s)", operation, path, exists ? "there" : "NOT there");
    return true;
}

#define MAP(p) char p##Buffer[PATH_MAX]; const char *p##Mapped = LCMapPath(__func__ + 7, p, p##Buffer) ? p##Buffer : p

static int LCFile_open(const char *path, int flags, ...) {
    mode_t mode = 0;
    if(flags & O_CREAT) {
        va_list list;
        va_start(list, flags);
        mode = (mode_t)va_arg(list, int);
        va_end(list);
    }
    MAP(path);
    return open(pathMapped, flags, mode);
}
static int LCFile_creat(const char *path, mode_t mode) { MAP(path); return creat(pathMapped, mode); }
static FILE *LCFile_fopen(const char *path, const char *mode) { MAP(path); return fopen(pathMapped, mode); }
static int LCFile_stat(const char *path, struct stat *info) { MAP(path); return stat(pathMapped, info); }
static int LCFile_lstat(const char *path, struct stat *info) { MAP(path); return lstat(pathMapped, info); }
static int LCFile_statfs(const char *path, struct statfs *info) { MAP(path); return statfs(pathMapped, info); }
static int LCFile_access(const char *path, int mode) { MAP(path); return access(pathMapped, mode); }
static DIR *LCFile_opendir(const char *path) { MAP(path); return opendir(pathMapped); }
static int LCFile_mkdir(const char *path, mode_t mode) { MAP(path); return mkdir(pathMapped, mode); }
static int LCFile_rmdir(const char *path) { MAP(path); return rmdir(pathMapped); }
static int LCFile_unlink(const char *path) { MAP(path); return unlink(pathMapped); }
static int LCFile_remove(const char *path) { MAP(path); return remove(pathMapped); }
static int LCFile_rename(const char *from, const char *to) { MAP(from); MAP(to); return rename(fromMapped, toMapped); }
static int LCFile_symlink(const char *target, const char *path) { MAP(path); return symlink(target, pathMapped); }
static ssize_t LCFile_readlink(const char *path, char *buffer, size_t size) { MAP(path); return readlink(pathMapped, buffer, size); }
static int LCFile_chmod(const char *path, mode_t mode) { MAP(path); return chmod(pathMapped, mode); }
static int LCFile_truncate(const char *path, off_t size) { MAP(path); return truncate(pathMapped, size); }
static int LCFile_utimes(const char *path, const struct timeval *times) { MAP(path); return utimes(pathMapped, times); }
static char *LCFile_realpath(const char *path, char *resolved) {
    char mapped[PATH_MAX];
    if(!LCMapPath("realpath", path, mapped)) return realpath(path, resolved);
    if(access(mapped, F_OK) != 0) return NULL;
    // The app should keep seeing the path it knows.
    char clean[PATH_MAX];
    LCCleanPath(path, clean);
    if(!resolved) return strdup(clean);
    strlcpy(resolved, clean, PATH_MAX);
    return resolved;
}
static FILE *LCFile_freopen(const char *path, const char *mode, FILE *stream) { MAP(path); return freopen(pathMapped, mode, stream); }
// Darwin's atomic renames. Foundation's -replaceItemAtURL: and libapt's "write to
// partial/, swap into lists/" both go through these rather than plain rename(2),
// so without them a downloaded Packages index escapes the fake root and APT then
// can't find it ("…_Packages doesn't exist"). MAP maps only absolute system paths.
extern int renamex_np(const char *from, const char *to, unsigned int flags);
extern int renameatx_np(int fromfd, const char *from, int tofd, const char *to, unsigned int flags);
static int LCFile_renamex_np(const char *from, const char *to, unsigned int flags) { MAP(from); MAP(to); return renamex_np(fromMapped, toMapped, flags); }
static int LCFile_renameat(int fromfd, const char *from, int tofd, const char *to) { MAP(from); MAP(to); return renameat(fromfd, fromMapped, tofd, toMapped); }
static int LCFile_renameatx_np(int fromfd, const char *from, int tofd, const char *to, unsigned int flags) { MAP(from); MAP(to); return renameatx_np(fromfd, fromMapped, tofd, toMapped, flags); }
// The *at family. For an absolute path the OS ignores the dirfd, so mapping the
// path (MAP leaves relative paths untouched) is correct.
static int LCFile_openat(int fd, const char *path, int flags, ...) {
    mode_t mode = 0;
    if(flags & O_CREAT) {
        va_list list;
        va_start(list, flags);
        mode = (mode_t)va_arg(list, int);
        va_end(list);
    }
    MAP(path);
    return openat(fd, pathMapped, flags, mode);
}
static int LCFile_fstatat(int fd, const char *path, struct stat *info, int flag) { MAP(path); return fstatat(fd, pathMapped, info, flag); }
static int LCFile_faccessat(int fd, const char *path, int mode, int flag) { MAP(path); return faccessat(fd, pathMapped, mode, flag); }
static int LCFile_mkdirat(int fd, const char *path, mode_t mode) { MAP(path); return mkdirat(fd, pathMapped, mode); }
static int LCFile_unlinkat(int fd, const char *path, int flag) { MAP(path); return unlinkat(fd, pathMapped, flag); }

#pragma mark File helper programs

// Package managers change their folders by launching mv, rm, mkdir, cp, ln,
// chmod and chown "as root" (Sileo moves every downloaded package list into place
// this way). Union can't launch programs, so do those few operations here, in
// this process and with this app's own permissions.

// Only the app's own storage may be changed: the private System Files folder,
// the app's home and its temporary folder. Never a folder the user picked.
static bool LCHelperPath(const char *path, char *out) {
    char full[PATH_MAX], parent[PATH_MAX], real[PATH_MAX], root[PATH_MAX];
    if(!path || path[0] != '/') return false;
    if(!LCMapPathQuietly(path, full) && !LCCleanPath(path, full)) return false;
    // Follow links in the nearest folder that exists, so a link can't lead out.
    strlcpy(parent, full, sizeof(parent));
    do {
        char *slash = strrchr(parent, '/');
        if(!slash || slash == parent) return false;
        *slash = 0;
    } while(!realpath(parent, real));
    const char *allowed[] = { getenv("HOME"), getenv("TMPDIR") };
    for(int i = 0; i < 2; i++) {
        if(!allowed[i] || !realpath(allowed[i], root)) continue;
        if(LCIsInside(real, root)) {
            strlcpy(out, full, PATH_MAX);
            return true;
        }
    }
    return false;
}

static void LCRunFileHelper(const char *name, char *const argv[]) {
    if(!strcmp(name, "chmod") || !strcmp(name, "chown")) return; // nothing to own
    NSFileManager *files = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    bool symbolic = false;
    for(int i = 1; argv && argv[0] && argv[i]; i++) {
        if(argv[i][0] == '-') {
            if(strchr(argv[i], 's')) symbolic = true;
            continue;
        }
        char path[PATH_MAX];
        if(!LCHelperPath(argv[i], path)) {
            LCStandInLog("FAILED %s: %s is outside the app's own storage", name, argv[i]);
            return;
        }
        [paths addObject:@(path)];
    }

    NSError *error = nil;
    bool ok = true;
    if(!strcmp(name, "rm") || !strcmp(name, "mkdir")) {
        for(NSString *path in paths) {
            if(!strcmp(name, "mkdir")) {
                ok = [files createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:&error] && ok;
            } else if([files attributesOfItemAtPath:path error:nil]) {
                ok = [files removeItemAtPath:path error:&error] && ok;
            }
        }
    } else if(paths.count == 2) { // mv, cp, ln
        NSString *from = paths[0], *to = paths[1];
        BOOL folder = NO;
        if([files fileExistsAtPath:to isDirectory:&folder] && folder) {
            to = [to stringByAppendingPathComponent:from.lastPathComponent];
        }
        if(![files attributesOfItemAtPath:from error:&error]) {
            ok = false; // keep what is already at the destination
        } else {
            [files removeItemAtPath:to error:nil];
            if(!strcmp(name, "mv")) ok = [files moveItemAtPath:from toPath:to error:&error];
            else if(symbolic) ok = [files createSymbolicLinkAtPath:to withDestinationPath:from error:&error];
            else ok = [files copyItemAtPath:from toPath:to error:&error];
        }
    } else {
        ok = false;
    }
    if(!ok) LCStandInLog("FAILED %s: %s", name, error.localizedDescription.UTF8String ?: "unexpected arguments");
}

// Defined below (needs LCSendInstallRequest): hands an apt/dpkg-downloaded .deb
// to Union's own installer. Returns YES if a package was handed over.
static BOOL LCHandlePackageInstall(char *const argv[]);

static int LCFile_posix_spawn(pid_t *pid, const char *path, const posix_spawn_file_actions_t *actions,
                              const posix_spawnattr_t *attributes, char *const argv[], char *const envp[]) {
    static const char *folders[] = { "/bin/", "/usr/bin/", "/var/jb/bin/", "/var/jb/usr/bin/" };
    static const char *names[] = { "mv", "rm", "mkdir", "cp", "ln", "chmod", "chown" };
    for(size_t f = 0; path && f < sizeof(folders) / sizeof(folders[0]); f++) {
        size_t length = strlen(folders[f]);
        if(strncmp(path, folders[f], length)) continue;
        for(size_t n = 0; n < sizeof(names) / sizeof(names[0]); n++) {
            if(strcmp(path + length, names[n])) continue;
            @autoreleasepool { LCRunFileHelper(names[n], argv); }
            // No process was made. waitpid() on this id fails and leaves the
            // caller's status at 0, and its output pipes reach end of file.
            if(pid) *pid = INT_MAX - 1;
            return 0;
        }
    }
    // Sileo and other apt front-ends shell out to apt-get/dpkg to install a
    // package. There is none here (real installing needs root + dpkg), so the
    // spawn would fail with "An unknown error occurred … /usr/bin/apt-get".
    // Instead, when it asks to *install*, hand the .deb it just downloaded to
    // Union's own installer, then report success so the front-end moves on.
    if(path) {
        const char *base = strrchr(path, '/');
        base = base ? base + 1 : path;
        BOOL isApt = (!strcmp(base, "apt-get") || !strcmp(base, "apt"));
        BOOL isDpkg = !strcmp(base, "dpkg");
        if(isApt || isDpkg) {
            BOOL isInstall = NO;
            for(int i = 0; argv && argv[i]; i++) {
                if(isApt && !strcmp(argv[i], "install")) { isInstall = YES; break; }
                if(isDpkg && (!strcmp(argv[i], "-i") || !strcmp(argv[i], "--install"))) { isInstall = YES; break; }
            }
            if(isInstall) {
                @autoreleasepool { LCHandlePackageInstall(argv); }
                if(pid) *pid = INT_MAX - 1;   // report success; Union now handles it
                return 0;
            }
        }
    }
    return posix_spawn(pid, path, actions, attributes, argv, envp);
}

static void LCHookFileFunctions(void) {
    struct { void *function, *replacement; } functions[] = {
        { open, LCFile_open }, { creat, LCFile_creat }, { fopen, LCFile_fopen },
        { stat, LCFile_stat }, { lstat, LCFile_lstat }, { statfs, LCFile_statfs },
        { access, LCFile_access }, { opendir, LCFile_opendir }, { mkdir, LCFile_mkdir },
        { rmdir, LCFile_rmdir }, { unlink, LCFile_unlink }, { remove, LCFile_remove },
        { rename, LCFile_rename }, { symlink, LCFile_symlink }, { readlink, LCFile_readlink },
        { chmod, LCFile_chmod }, { truncate, LCFile_truncate }, { utimes, LCFile_utimes },
        { realpath, LCFile_realpath }, { freopen, LCFile_freopen },
        { renamex_np, LCFile_renamex_np }, { renameat, LCFile_renameat }, { renameatx_np, LCFile_renameatx_np },
        { openat, LCFile_openat }, { fstatat, LCFile_fstatat }, { faccessat, LCFile_faccessat },
        { mkdirat, LCFile_mkdirat }, { unlinkat, LCFile_unlinkat },
        { posix_spawn, LCFile_posix_spawn },
    };
    for(size_t i = 0; i < sizeof(functions) / sizeof(functions[0]); i++) {
        LCReplaceFunction(functions[i].function, functions[i].replacement);
    }
}

// The path or file URL to use instead, or nil to keep the original.
static id LCMapObject(const char *operation, id object) {
    char mapped[PATH_MAX];
    if([object isKindOfClass:NSString.class]) {
        if(![object hasPrefix:@"/"] || !LCMapPath(operation, [object fileSystemRepresentation], mapped)) return nil;
        return @(mapped);
    }
    if([object isKindOfClass:NSURL.class] && [object isFileURL]) {
        NSString *path = [object path];
        if(!path.length || !LCMapPath(operation, path.fileSystemRepresentation, mapped)) return nil;
        return [NSURL fileURLWithPath:@(mapped) isDirectory:[object hasDirectoryPath]];
    }
    return nil;
}

typedef uintptr_t (*LCRawMethod)(void *, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t, uintptr_t);

// Maps the arguments in `mask` (bit 0 = first) and passes everything else on
// as it came. Every method used here only has pointer and integer arguments,
// at most six, so they are all in registers on arm64.
static void LCHookPathMethod(Class cls, const char *name, unsigned mask) {
    SEL sel = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, sel);
    if(!method) return;
    LCRawMethod original = (LCRawMethod)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^uintptr_t(void *receiver, uintptr_t a, uintptr_t b, uintptr_t c, uintptr_t d, uintptr_t e, uintptr_t f) {
        uintptr_t arguments[6] = { a, b, c, d, e, f };
        __attribute__((objc_precise_lifetime)) NSMutableArray *kept = [NSMutableArray new];
        for(int i = 0; i < 6; i++) {
            if(!(mask & (1u << i)) || !arguments[i]) continue;
            id mapped = LCMapObject(name, (__bridge id)(void *)arguments[i]);
            if(!mapped) continue;
            [kept addObject:mapped];
            arguments[i] = (uintptr_t)(__bridge void *)mapped;
        }
        return original(receiver, sel, arguments[0], arguments[1], arguments[2], arguments[3], arguments[4], arguments[5]);
    });
    class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(method));
}

static void LCHookPathMethods(Class cls, const char *const *names, unsigned mask) {
    for(; cls && *names; names++) LCHookPathMethod(cls, *names, mask);
}

// Sileo writes its sileolists files through a file handle and, when the file
// isn't there yet, with Swift's Data.write. Swift's own file code doesn't go
// through these hooks, so it would aim at the real /var ("The folder ...
// doesn't exist"). Make the empty file first, so the handle is used instead.
static void LCHookSileoLists(void) {
    SEL sel = @selector(fileHandleForWritingAtPath:);
    Method method = class_getClassMethod(NSFileHandle.class, sel);
    if(!method) return;
    id (*original)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^id(id receiver, NSString *path) {
        char mapped[PATH_MAX];
        if([path containsString:@"/var/lib/apt/sileolists/"] && LCMapPathQuietly(path.fileSystemRepresentation, mapped)) {
            int fd = open(mapped, O_WRONLY | O_CREAT, 0644);
            if(fd >= 0) close(fd);
        }
        return original(receiver, sel, path);
    }));
}

static void LCHookFoundation(void) {
    LCHookPathMethods(NSFileManager.class, (const char *[]){
        "fileExistsAtPath:", "fileExistsAtPath:isDirectory:", "isReadableFileAtPath:", "isWritableFileAtPath:",
        "isExecutableFileAtPath:", "isDeletableFileAtPath:", "contentsOfDirectoryAtPath:error:",
        "contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:", "subpathsOfDirectoryAtPath:error:",
        "subpathsAtPath:", "enumeratorAtPath:", "enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:",
        "attributesOfItemAtPath:error:", "attributesOfFileSystemForPath:error:", "contentsAtPath:",
        "createDirectoryAtPath:withIntermediateDirectories:attributes:error:",
        "createDirectoryAtURL:withIntermediateDirectories:attributes:error:", "createFileAtPath:contents:attributes:",
        "removeItemAtPath:error:", "removeItemAtURL:error:", "destinationOfSymbolicLinkAtPath:error:",
        "createSymbolicLinkAtPath:withDestinationPath:error:", NULL }, 1);
    LCHookPathMethods(NSFileManager.class, (const char *[]){ "setAttributes:ofItemAtPath:error:", NULL }, 2);
    LCHookPathMethods(NSFileManager.class, (const char *[]){
        "copyItemAtPath:toPath:error:", "copyItemAtURL:toURL:error:", "moveItemAtPath:toPath:error:", "moveItemAtURL:toURL:error:",
        "linkItemAtPath:toPath:error:", "linkItemAtURL:toURL:error:", "contentsEqualAtPath:andPath:", NULL }, 3);

    const char *const *make = (const char *[]){
        "dataWithContentsOfFile:", "dataWithContentsOfFile:options:error:", "dataWithContentsOfURL:", "dataWithContentsOfURL:options:error:",
        "stringWithContentsOfFile:encoding:error:", "stringWithContentsOfFile:usedEncoding:error:",
        "stringWithContentsOfURL:encoding:error:", "stringWithContentsOfURL:usedEncoding:error:",
        "dictionaryWithContentsOfFile:", "dictionaryWithContentsOfURL:", "dictionaryWithContentsOfURL:error:",
        "arrayWithContentsOfFile:", "arrayWithContentsOfURL:", "arrayWithContentsOfURL:error:",
        "fileHandleForReadingAtPath:", "fileHandleForWritingAtPath:", "fileHandleForUpdatingAtPath:",
        "fileHandleForReadingFromURL:error:", "fileHandleForWritingToURL:error:", "fileHandleForUpdatingURL:error:",
        "inputStreamWithFileAtPath:", "inputStreamWithURL:", "outputStreamToFileAtPath:append:", "outputStreamWithURL:append:",
        "imageWithContentsOfFile:", NULL };
    const char *const *use = (const char *[]){
        "initWithContentsOfFile:", "initWithContentsOfFile:options:error:", "initWithContentsOfURL:", "initWithContentsOfURL:options:error:",
        "initWithContentsOfFile:encoding:error:", "initWithContentsOfFile:usedEncoding:error:",
        "initWithContentsOfURL:encoding:error:", "initWithContentsOfURL:usedEncoding:error:", "initWithContentsOfURL:error:",
        "writeToFile:atomically:", "writeToFile:options:error:", "writeToFile:atomically:encoding:error:",
        "writeToURL:atomically:", "writeToURL:options:error:", "writeToURL:atomically:encoding:error:", "writeToURL:error:", NULL };
    for(Class cls in @[NSData.class, NSMutableData.class, NSString.class, NSMutableString.class, NSDictionary.class, NSMutableDictionary.class,
                       NSArray.class, NSMutableArray.class, NSFileHandle.class, NSInputStream.class, NSOutputStream.class, UIImage.class]) {
        LCHookPathMethods(object_getClass(cls), make, 1);
        LCHookPathMethods(cls, use, 1);
        // +alloc of these gives an object of a hidden class with its own init.
        // Mapping twice is harmless: a mapped path is one of our own.
        if(cls == NSFileHandle.class || cls == NSInputStream.class || cls == NSOutputStream.class || cls == UIImage.class) continue;
        Class hidden = object_getClass([cls alloc]);
        if(hidden != cls) LCHookPathMethods(hidden, use, 1);
    }
    LCHookSileoLists();
}

static void LCSetUpFiles(void) {
    LCAddOwnFolder(getenv("HOME"));
    LCAddOwnFolder(getenv("LC_HOME_PATH"));
    LCAddOwnFolder(getenv("LP_HOME_PATH"));
    LCAddOwnFolder(getenv("CFFIXED_USER_HOME"));
    LCAddOwnFolder(getenv("TMPDIR"));
    LCAddOwnFolder(NSTemporaryDirectory().fileSystemRepresentation);
    LCAddOwnFolder(NSUserDefaults.lcAppGroupPath.fileSystemRepresentation);
    LCAddOwnFolder(NSBundle.mainBundle.bundlePath.fileSystemRepresentation);
    LCAddOwnFolder(NSUserDefaults.lcMainBundle.bundlePath.fileSystemRepresentation);

    const char *home = getenv("HOME");
    if(!home) {
        LCStandInLog("FAILED files: the app has no home folder");
        return;
    }
    snprintf(LCFakeRoot, sizeof(LCFakeRoot), "%s/Documents/System Files", home);
    // What an app expects to find when it looks around.
    NSString *root = @(LCFakeRoot);
    int failed = 0;
    for(NSString *folder in @[@"Applications", @"Library", @"System", @"etc", @"tmp", @"usr", @"private/etc", @"private/tmp", @"private/var",
                              @"var/containers/Bundle/Application", @"var/mobile/Containers/Data/Application",
                              @"var/mobile/Containers/Shared/AppGroup", @"var/mobile/Documents", @"var/mobile/Library/Caches",
                              @"var/mobile/Library/Preferences", @"var/mobile/Media/DCIM", @"var/mobile/Media/Downloads", @"var/root", @"var/tmp",
                              // Jailbreak / dpkg / apt skeleton, so .deb apps (Sileo etc.) find the
                              // directory tree they expect. These live only in the app's fake root.
                              @"var/lib/apt/lists/partial", @"var/lib/apt/lists/auxfiles", @"var/cache/apt/archives/partial",
                              @"var/lib/dpkg/info", @"var/lib/dpkg/updates", @"var/lib/dpkg/triggers",
                              @"etc/apt/sources.list.d", @"etc/apt/preferences.d", @"usr/lib", @"usr/bin", @"usr/share",
                              // Sileo's own layout: it keeps its dpkg database under /Library/dpkg
                              // (the classic Cydia path) and its sources under /etc/apt/sileo.list.d,
                              // not the standard /var/lib/dpkg + sources.list.d. The device Stand-In
                              // Log showed it reading exactly these, so seed them too.
                              @"Library/dpkg/info", @"Library/dpkg/updates", @"Library/dpkg/triggers",
                              @"etc/apt/sileo.list.d", @"var/lib/apt/sileolists", @"var/jb/var/lib/apt/sileolists",
                              @"var/jb/var/lib/apt/lists/partial", @"var/jb/var/cache/apt/archives/partial",
                              @"var/jb/var/lib/dpkg/info", @"var/jb/var/lib/dpkg/updates", @"var/jb/var/lib/dpkg/triggers",
                              @"var/jb/etc/apt/sources.list.d", @"var/jb/etc/apt/sileo.list.d",
                              @"var/jb/etc/apt/preferences.d", @"var/jb/usr/lib", @"var/jb/Library/dpkg/info"]) {
        if(![NSFileManager.defaultManager createDirectoryAtPath:[root stringByAppendingPathComponent:folder]
                                    withIntermediateDirectories:YES attributes:nil error:nil]) failed++;
    }
    // dpkg expects a status (and available) database to exist; an empty one means
    // "nothing installed", which is fine for browsing repos.
    for(NSString *dbRel in @[@"var/lib/dpkg", @"var/jb/var/lib/dpkg", @"Library/dpkg", @"var/jb/Library/dpkg"]) {
        for(NSString *dbFile in @[@"status", @"available"]) {
            NSString *p = [[root stringByAppendingPathComponent:dbRel] stringByAppendingPathComponent:dbFile];
            if(![NSFileManager.defaultManager fileExistsAtPath:p])
                [NSFileManager.defaultManager createFileAtPath:p contents:[NSData data] attributes:nil];
        }
    }
    LCStandInLog("%sfiles: System Files folder is ready (%d folders couldn't be made)", failed ? "FAILED " : "OK ", failed);
    LCHookFoundation();
    LCHookFileFunctions();
}

// A real folder the user picked in Files. Union resolves its security-scoped
// bookmark before the app starts (LCBootstrap.m) and leaves the path here. It
// stays reachable at its real path, so the file hooks don't redirect it, and
// it is linked at "System Files/Shared" so apps have a known place to look.
static void LCSetUpPickedFolder(void) {
    const char *picked = getenv("UNION_REAL_FOLDER");
    if(!picked || !picked[0]) return;
    LCAddOwnFolder(picked);
    if(LCFakeRoot[0]) {
        char link[PATH_MAX];
        if(snprintf(link, sizeof(link), "%s/Shared", LCFakeRoot) < (int)sizeof(link)) {
            unlink(link);
            int made = symlink(picked, link);
            LCStandInLog("%spicked folder: %s reachable (also at System Files/Shared)", made == 0 ? "OK " : "", picked);
            return;
        }
    }
    LCStandInLog("OK picked folder: %s reachable", picked);
}

#pragma mark - App list

NSDictionary<NSString *, NSDictionary *> *LCDeviceApps(void) {
    static NSDictionary *apps;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *found = [NSMutableDictionary new];
        NSString *group = LCStandInsOn() ? NSUserDefaults.lcAppGroupPath : nil;
        NSDictionary *saved = group ? [NSDictionary dictionaryWithContentsOfFile:[group stringByAppendingPathComponent:@"LiveContainer/UnionInstalledApps.plist"]] : nil;
        for(NSDictionary *app in saved[@"apps"]) {
            if([app[@"id"] isKindOfClass:NSString.class]) found[app[@"id"]] = app;
        }
        if(LCStandInsOn()) {
            LCStandInLog("%sapp list: %lu apps from this iPhone%s", found.count ? "OK " : "FAILED ", (unsigned long)found.count,
                         found.count ? "" : " (open Union with LocalDevVPN on and this iPhone paired, then reopen this app)");
        }
        apps = found;
    });
    return apps;
}

@interface NSObject (LCAppProxyStandIn)
+ (id)applicationProxyForIdentifier:(NSString *)identifier;
@end

static id (*LCOrigProxyForIdentifier)(id, SEL, NSString *);

// Looks like an LSApplicationProxy, with the details Union knows. Anything
// else is asked of iOS's own object, which has little for apps it hides.
@interface LCStandInAppProxy : NSObject
@end

@implementation LCStandInAppProxy {
    NSDictionary *_app;
    id _real;
}
- (instancetype)initWithApp:(NSDictionary *)app {
    self = [super init];
    _app = app;
    Class cls = objc_getClass("LSApplicationProxy");
    if(LCOrigProxyForIdentifier) _real = LCOrigProxyForIdentifier(cls, @selector(applicationProxyForIdentifier:), app[@"id"]);
    return self;
}
- (NSString *)applicationIdentifier { return _app[@"id"]; }
- (NSString *)bundleIdentifier { return _app[@"id"]; }
- (NSString *)localizedName { return _app[@"name"] ?: _app[@"id"]; }
- (NSString *)localizedShortName { return self.localizedName; }
- (NSString *)itemName { return self.localizedName; }
- (NSString *)applicationType { return _app[@"type"] ?: @"User"; }
- (NSString *)shortVersionString { return _app[@"version"] ?: @""; }
- (NSString *)bundleVersion { return _app[@"build"] ?: @""; }
- (NSString *)bundleExecutable { return _app[@"executable"]; }
- (NSString *)teamID { return _app[@"team"]; }
- (NSArray *)claimedURLSchemes { return _app[@"schemes"] ?: @[]; }
- (NSURL *)bundleURL { return _app[@"path"] ? [NSURL fileURLWithPath:_app[@"path"] isDirectory:YES] : nil; }
- (NSURL *)bundleContainerURL { return self.bundleURL.URLByDeletingLastPathComponent; }
- (NSURL *)dataContainerURL { return _app[@"container"] ? [NSURL fileURLWithPath:_app[@"container"] isDirectory:YES] : nil; }
- (NSURL *)containerURL { return self.dataContainerURL; }
- (NSString *)canonicalExecutablePath {
    return _app[@"path"] && _app[@"executable"] ? [_app[@"path"] stringByAppendingPathComponent:_app[@"executable"]] : nil;
}
- (NSDictionary *)entitlements { return @{}; }
- (NSDictionary *)groupContainerURLs { return @{}; }
- (BOOL)isInstalled { return YES; }
- (BOOL)isPlaceholder { return NO; }
- (BOOL)isRestricted { return NO; }
- (BOOL)isKindOfClass:(Class)cls {
    Class proxy = objc_getClass("LSApplicationProxy");
    return [super isKindOfClass:cls] || (proxy && [proxy isSubclassOfClass:cls]);
}
- (BOOL)isEqual:(id)other { return [other respondsToSelector:@selector(applicationIdentifier)] && [[other applicationIdentifier] isEqual:_app[@"id"]]; }
- (NSUInteger)hash { return [_app[@"id"] hash]; }
- (NSString *)description { return [NSString stringWithFormat:@"<LSApplicationProxy: %@>", _app[@"id"]]; }
- (id)valueForUndefinedKey:(NSString *)key {
    @try { return [_real valueForKey:key]; } @catch(NSException *exception) { return nil; }
}
- (BOOL)respondsToSelector:(SEL)sel { return [super respondsToSelector:sel] || [_real respondsToSelector:sel]; }
- (id)forwardingTargetForSelector:(SEL)sel {
    LCStandInLogOnce(sel_getName(sel), "App list: asked iOS for %s, which Union doesn't know%s", sel_getName(sel), _real ? "" : " (FAILED: iOS has nothing)");
    return _real;
}
@end

static NSArray *LCStandInApps(NSString *type) {
    static NSArray *all;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *byID = [LCDeviceApps() mutableCopy];
        NSDictionary *inUnion = LCUnionApps();
        for(NSString *path in inUnion) {
            NSString *identifier = inUnion[path][@"id"];
            if(byID[identifier]) continue;
            NSMutableDictionary *app = [inUnion[path] mutableCopy];
            app[@"path"] = path;
            byID[identifier] = app;
        }
        NSMutableArray *proxies = [NSMutableArray new];
        for(NSString *identifier in byID) [proxies addObject:[[LCStandInAppProxy alloc] initWithApp:byID[identifier]]];
        all = proxies;
    });
    if(!type) return all;
    return [all filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(LCStandInAppProxy *proxy, NSDictionary *bindings) {
        return [proxy.applicationType isEqualToString:type];
    }]];
}

static LCStandInAppProxy *LCStandInApp(NSString *identifier) {
    for(LCStandInAppProxy *proxy in LCStandInApps(nil)) {
        if([proxy.applicationIdentifier isEqual:identifier]) return proxy;
    }
    return nil;
}

// 0 = user apps, 1 = system apps.
static NSString *LCTypeName(NSUInteger type) {
    return type == 0 ? @"User" : type == 1 ? @"System" : nil;
}

static IMP LCHookMethod(Class cls, const char *name, id block) {
    SEL sel = sel_registerName(name);
    Method method = class_getInstanceMethod(cls, sel);
    if(!method) {
        LCStandInLog("Note: this iOS has no %s", name);
        return NULL;
    }
    IMP original = method_getImplementation(method);
    class_replaceMethod(cls, sel, imp_implementationWithBlock(block), method_getTypeEncoding(method));
    return original;
}

// Only for the guest's own calls: iOS's code needs the real object.
static id LCProxyForIdentifier(id self, SEL _cmd, NSString *identifier) {
    if(LCIsGuestImage(__builtin_return_address(0)) && ![identifier isEqual:NSBundle.mainBundle.bundleIdentifier]) {
        id proxy = LCStandInApp(identifier);
        if(proxy) return proxy;
    }
    return LCOrigProxyForIdentifier(self, _cmd, identifier);
}

static void LCSetUpAppList(void) {
    Class proxy = objc_getClass("LSApplicationProxy");
    Method method = class_getClassMethod(proxy, @selector(applicationProxyForIdentifier:));
    if(method) {
        LCOrigProxyForIdentifier = (id (*)(id, SEL, NSString *))method_getImplementation(method);
        class_replaceMethod(object_getClass(proxy), @selector(applicationProxyForIdentifier:), (IMP)LCProxyForIdentifier, method_getTypeEncoding(method));
    }

    Class workspace = objc_getClass("LSApplicationWorkspace");
    if(!workspace) {
        LCStandInLog("FAILED app list: iOS has no LSApplicationWorkspace here");
        return;
    }
    for(NSString *name in @[@"allApplications", @"allInstalledApplications"]) {
        LCHookMethod(workspace, name.UTF8String, ^NSArray *(id self) { return LCStandInApps(nil); });
    }
    LCHookMethod(workspace, "applicationsOfType:", ^NSArray *(id self, NSUInteger type) { return LCStandInApps(LCTypeName(type)); });
    for(NSString *name in @[@"enumerateApplicationsOfType:block:", @"enumerateBundlesOfType:block:"]) {
        LCHookMethod(workspace, name.UTF8String, ^(id self, NSUInteger type, void (^block)(id)) {
            if(!block) return;
            for(id app in LCStandInApps(LCTypeName(type))) block(app);
        });
    }
    __block BOOL (*installed)(id, SEL, NSString *) = NULL;
    installed = (BOOL (*)(id, SEL, NSString *))LCHookMethod(workspace, "applicationIsInstalled:", ^BOOL(id self, NSString *identifier) {
        return LCStandInApp(identifier) != nil || (installed && installed(self, sel_registerName("applicationIsInstalled:"), identifier));
    });
}

#pragma mark - Installing

@interface NSObject (LCSharedUtilsLaunch)
+ (BOOL)launchToGuestAppWithURL:(NSURL *)url;
@end

static NSString *LCGuestName(void) {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    return info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: @"This app";
}

// Leaves the request for Union (UnionInstallRequests.swift) and opens it.
// Union asks again before it installs anything.
static void LCSendInstallRequest(NSString *source) {
    LCStandInLog("Install: handing it to Union");
    [NSUserDefaults.lcSharedDefaults setObject:@{ @"source": source, @"from": LCGuestName(), @"date": NSDate.date } forKey:@"UnionInstallRequest"];
    LCNoteOnMain(^{
        NSString *scheme = NSUserDefaults.lcAppUrlScheme ?: @"union";
        if(NSUserDefaults.isLiveProcess) {
            if([scheme isEqualToString:@"liveprocess"]) scheme = @"union";
            NSURL *url = [NSURL URLWithString:[scheme stringByAppendingString:@"://union-install"]];
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        } else {
            NSURL *url = [NSURL URLWithString:[scheme stringByAppendingString:@"://livecontainer-launch?bundle-name=ui"]];
            [NSUserDefaults.lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
            [NSClassFromString(@"LCSharedUtils") launchToGuestAppWithURL:url];
        }
    });
}

static NSString *LCInstallQuestion(void) {
    return [NSString stringWithFormat:@"“%@” wants to install an app. Union can sign it with your Apple Account and install it. This opens Union.", LCGuestName()];
}

static BOOL LCInstallFile(NSString *path) {
    if(![NSFileManager.defaultManager isReadableFileAtPath:path] || !NSUserDefaults.lcAppGroupPath) {
        LCStandInLog("FAILED install: can't read %s", path.UTF8String);
        return NO;
    }
    // Copied right away: the app may delete its file when this returns.
    NSString *inbox = [NSUserDefaults.lcAppGroupPath stringByAppendingPathComponent:@"LiveContainer/UnionInstallInbox"];
    [NSFileManager.defaultManager createDirectoryAtPath:inbox withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *copy = [inbox stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"ipa"]];
    NSError *error = nil;
    if(![NSFileManager.defaultManager copyItemAtPath:path toPath:copy error:&error]) {
        LCStandInLog("FAILED install: couldn't copy the app: %s", error.localizedDescription.UTF8String ?: "?");
        return NO;
    }
    LCAskUser(@"Install with Union?", LCInstallQuestion(), @[@"Open Union", @"Cancel"], ^(NSInteger index) {
        if(index == 0) LCSendInstallRequest([NSURL fileURLWithPath:copy].absoluteString);
        else [NSFileManager.defaultManager removeItemAtPath:copy error:nil];
    });
    return YES;
}

static BOOL LCInstallObject(id package) {
    if([package isKindOfClass:NSURL.class]) package = [package isFileURL] ? [package path] : nil;
    return [package isKindOfClass:NSString.class] && LCInstallFile(package);
}

// One field value out of a deb-control / Packages stanza ("Key: value").
static NSString *LCStanzaField(NSString *stanza, NSString *key) {
    NSString *prefix = [key stringByAppendingString:@": "];
    for(NSString *line in [stanza componentsSeparatedByString:@"\n"]) {
        if([line hasPrefix:prefix])
            return [[line substringFromIndex:prefix.length] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    }
    return nil;
}

// The repo base URLs the app configured (Sileo/Zebra write them into apt's
// sources dirs). A package's Filename is relative to one of these.
static NSArray<NSString*> *LCAptRepoBases(void) {
    NSMutableArray *bases = [NSMutableArray array];
    if(!LCFakeRoot[0]) return bases;
    NSFileManager *fm = NSFileManager.defaultManager;
    for(NSString *rel in @[@"etc/apt/sources.list.d", @"etc/apt/sileo.list.d",
                           @"var/jb/etc/apt/sources.list.d", @"var/jb/etc/apt/sileo.list.d"]) {
        NSString *dir = [@(LCFakeRoot) stringByAppendingPathComponent:rel];
        for(NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
            NSString *text = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name]
                                                       encoding:NSUTF8StringEncoding error:nil];
            if(!text) continue;
            for(NSString *tok in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet])
                if(([tok hasPrefix:@"http://"] || [tok hasPrefix:@"https://"]) && ![bases containsObject:tok])
                    [bases addObject:tok];
        }
    }
    return bases;
}

// Download the package's .deb (trying each repo base), save it to the shared
// inbox, and hand it to Union's installer. Runs off the caller's thread.
static void LCDownloadDebAndHandoff(NSString *filename, NSArray<NSString*> *bases) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString*> *tries = [NSMutableArray array];
    if([filename hasPrefix:@"http://"] || [filename hasPrefix:@"https://"]) {
        [tries addObject:filename];
    } else {
        NSString *fn = [filename hasPrefix:@"/"] ? [filename substringFromIndex:1] : filename;
        for(NSString *b in bases) {
            NSString *base = [b hasSuffix:@"/"] ? [b substringToIndex:b.length-1] : b;
            [tries addObject:[NSString stringWithFormat:@"%@/%@", base, fn]];
        }
    }
    NSData *deb = nil; NSString *usedURL = nil;
    for(NSString *s in tries) {
        NSURL *u = [NSURL URLWithString:s];
        if(!u) u = [NSURL URLWithString:[s stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet] ?: @""];
        if(!u) continue;
        NSData *d = [NSData dataWithContentsOfURL:u options:0 error:nil];
        if(d.length > 8 && memcmp(d.bytes, "!<arch>\n", 8) == 0) { deb = d; usedURL = s; break; }  // ar magic = a real .deb
    }
    if(!deb) { LCStandInLog("apt install: couldn't download the .deb (tried %lu source%s)", (unsigned long)tries.count, tries.count==1?"":"s"); return; }

    NSString *inbox = [NSUserDefaults.lcAppGroupPath stringByAppendingPathComponent:@"LiveContainer/UnionInstallInbox"];
    [fm createDirectoryAtPath:inbox withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *copy = [inbox stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"deb"]];
    if(![deb writeToFile:copy atomically:YES]) { LCStandInLog("apt install: couldn't save the downloaded .deb"); return; }
    LCStandInLog("apt install: downloaded %s, handing to Union", usedURL.lastPathComponent.UTF8String);
    LCSendInstallRequest([NSURL fileURLWithPath:copy].absoluteString);
}

// Sileo/apt can't really install here: it shells out to apt-get/dpkg, which need
// root + dpkg. But it has already written the repo Packages lists to disk, and a
// .deb is just an HTTPS download. So when it asks to install a package, look that
// package up in the saved lists, fetch its .deb ourselves, and hand it to Union's
// own installer. Order: an explicit .deb path (dpkg -i), then a .deb already in
// apt's cache, then download it from the repo. Union asks again before installing;
// an app .deb installs, a tweak/CLI .deb only opens the inspector (it would need a
// real jailbreak to do anything).
static BOOL LCHandlePackageInstall(char *const argv[]) {
    if(!NSUserDefaults.lcAppGroupPath) { LCStandInLog("apt install: no app group, can't hand over"); return NO; }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *best = nil;
    unsigned long long bestSize = 0;

    // 1) an explicit .deb argument (dpkg -i /path/to/x.deb)
    for(int i = 0; argv && argv[i]; i++) {
        NSString *arg = @(argv[i]);
        if(![arg.pathExtension isEqualToString:@"deb"] || ![fm isReadableFileAtPath:arg]) continue;
        unsigned long long sz = [[fm attributesOfItemAtPath:arg error:nil] fileSize];
        if(sz >= bestSize) { bestSize = sz; best = arg; }
    }

    // 2) a .deb already sitting in apt's archives cache
    if(!best && LCFakeRoot[0]) {
        for(NSString *rel in @[@"var/cache/apt/archives", @"var/jb/var/cache/apt/archives"]) {
            NSString *dir = [@(LCFakeRoot) stringByAppendingPathComponent:rel];
            for(NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
                if(![name.pathExtension isEqualToString:@"deb"]) continue;
                NSString *p = [dir stringByAppendingPathComponent:name];
                unsigned long long sz = [[fm attributesOfItemAtPath:p error:nil] fileSize];
                if(sz >= bestSize) { bestSize = sz; best = p; }
            }
        }
    }

    if(best) {
        NSString *inbox = [NSUserDefaults.lcAppGroupPath stringByAppendingPathComponent:@"LiveContainer/UnionInstallInbox"];
        [fm createDirectoryAtPath:inbox withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *copy = [inbox stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"deb"]];
        NSError *err = nil;
        if(![fm copyItemAtPath:best toPath:copy error:&err]) {
            LCStandInLog("apt install: couldn't copy %s: %s", best.lastPathComponent.UTF8String, err.localizedDescription.UTF8String ?: "?");
            return NO;
        }
        LCStandInLog("apt install: handing %s to Union's installer", best.lastPathComponent.UTF8String);
        LCSendInstallRequest([NSURL fileURLWithPath:copy].absoluteString);
        return YES;
    }

    // 3) nothing cached (the usual case: apt bailed before downloading). Find the
    //    package in the saved repo lists and download its .deb ourselves.
    if(!LCFakeRoot[0]) { LCStandInLog("apt install: no fake root, can't look up the package"); return NO; }

    // Which package(s) is it installing? Everything after "install" that isn't a
    // flag, a removal (trailing '-'), or a local path. "id=version" or "id".
    NSMutableDictionary<NSString*,NSString*> *want = [NSMutableDictionary dictionary];
    BOOL seenInstall = NO;
    for(int i = 0; argv && argv[i]; i++) {
        NSString *a = @(argv[i]);
        if([a isEqualToString:@"install"]) { seenInstall = YES; continue; }
        if(!seenInstall || [a hasPrefix:@"-"] || [a hasSuffix:@"-"] || [a containsString:@"/"]) continue;
        NSString *pid = a, *ver = @"";
        NSRange eq = [a rangeOfString:@"=" options:NSBackwardsSearch];
        if(eq.location != NSNotFound) { pid = [a substringToIndex:eq.location]; ver = [a substringFromIndex:eq.location+1]; }
        if(pid.length) want[pid] = ver;
    }
    if(want.count == 0) { LCStandInLog("apt install: no package named to install"); return NO; }

    // Scan every saved Packages list for the wanted package(s). Pick the app one
    // (Section ~ Application), then the largest — apps dwarf their library deps,
    // which Union bundles itself anyway.
    NSString *bestFilename = nil; unsigned long long bestFSize = 0; BOOL bestIsApp = NO;
    for(NSString *rel in @[@"var/lib/apt/sileolists", @"var/lib/apt/lists",
                           @"var/jb/var/lib/apt/sileolists", @"var/jb/var/lib/apt/lists"]) {
        NSString *dir = [@(LCFakeRoot) stringByAppendingPathComponent:rel];
        for(NSString *name in [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[]) {
            if(![name containsString:@"Packages"]) continue;
            NSString *text = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name]
                                                       encoding:NSUTF8StringEncoding error:nil];
            if(!text) continue;
            for(NSString *stanza in [text componentsSeparatedByString:@"\n\n"]) {
                NSString *pid = LCStanzaField(stanza, @"Package");
                NSString *wantVer = pid ? want[pid] : nil;
                if(!pid || !wantVer) continue;
                NSString *ver = LCStanzaField(stanza, @"Version");
                if(wantVer.length && ver && ![ver isEqualToString:wantVer]) continue;
                NSString *fn = LCStanzaField(stanza, @"Filename");
                if(!fn.length) continue;
                unsigned long long sz = (unsigned long long)[LCStanzaField(stanza, @"Size") longLongValue];
                BOOL isApp = ([(LCStanzaField(stanza, @"Section") ?: @"") rangeOfString:@"application"
                                                                              options:NSCaseInsensitiveSearch].location != NSNotFound);
                if(!bestFilename || (isApp && !bestIsApp) || (isApp == bestIsApp && sz >= bestFSize)) {
                    bestFilename = fn; bestFSize = sz; bestIsApp = isApp;
                }
            }
        }
    }
    if(!bestFilename) { LCStandInLog("apt install: package(s) not found in the saved repo lists"); return NO; }

    // Don't hand the same package over twice for one tap (apt may retry).
    static NSString *lastFile = nil; static NSTimeInterval lastAt = 0;
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if(lastFile && [lastFile isEqualToString:bestFilename] && now - lastAt < 30) {
        LCStandInLog("apt install: already handing this package over");
        return YES;
    }
    lastFile = bestFilename; lastAt = now;

    NSArray<NSString*> *bases = LCAptRepoBases();
    LCStandInLog("apt install: fetching %s from %lu repo(s)", bestFilename.lastPathComponent.UTF8String, (unsigned long)bases.count);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool { LCDownloadDebAndHandoff(bestFilename, bases); }
    });
    return YES;
}

static int LCMobileInstallationInstall(CFStringRef path, CFDictionaryRef options, void *callback, void *context) {
    return LCInstallObject((__bridge NSString *)path) ? 0 : -1;
}

static void LCSetUpInstalling(void) {
    Class workspace = objc_getClass("LSApplicationWorkspace");
    if(workspace) {
        LCHookMethod(workspace, "installApplication:withOptions:", ^BOOL(id self, id package, id options) { return LCInstallObject(package); });
        for(NSString *name in @[@"installApplication:withOptions:error:", @"installApplication:withOptions:error:usingBlock:"]) {
            LCHookMethod(workspace, name.UTF8String, ^BOOL(id self, id package, id options, NSError *__autoreleasing *error) {
                if(LCInstallObject(package)) return YES;
                if(error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadUnknownError userInfo:nil];
                return NO;
            });
        }
    }
    // MobileInstallationInstall is an optional fallback for apps that install
    // through the C API instead of LSApplicationWorkspace. It isn't exported on
    // every iOS version; its absence doesn't affect startup, so say so plainly
    // rather than printing the generic "failed to replace a function".
    void *installer = dlopen("/System/Library/PrivateFrameworks/MobileInstallation.framework/MobileInstallation", RTLD_LAZY);
    void *install = installer ? dlsym(installer, "MobileInstallationInstall") : NULL;
    if(install) {
        LCReplaceFunction(install, LCMobileInstallationInstall);
    } else {
        LCStandInLog("Note installing: MobileInstallationInstall isn't on this iOS; the app-install path (LSApplicationWorkspace) still works");
    }
}

// What to install, or nil if this isn't an install link.
static NSString *LCInstallLinkSource(NSURL *url) {
    if(!NSUserDefaults.lcGuestAppId || NSUserDefaults.isSideStore) return nil;
    NSString *scheme = url.scheme.lowercaseString;
    if([scheme isEqualToString:@"itms-services"]) return url.absoluteString;
    if(![@[@"sidestore", @"altstore", @"altstore-classic", @"apple-magnifier"] containsObject:scheme ?: @""]) return nil;
    if(![url.host.lowercaseString isEqualToString:@"install"]) return nil;
    for(NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
        NSString *link = [item.name.lowercaseString isEqualToString:@"url"] ? item.value : nil;
        if([link.lowercaseString hasPrefix:@"https://"] || [link.lowercaseString hasPrefix:@"http://"]) return link;
    }
    return nil;
}

BOOL LCIsInstallLink(NSURL *url) {
    return LCInstallLinkSource(url) != nil;
}

BOOL LCHandleInstallLink(NSURL *url, void (^completion)(BOOL)) {
    static NSURL *openAsUsual; // main thread only
    NSString *source = LCInstallLinkSource(url);
    if(!source) return NO;
    if(NSThread.isMainThread && [openAsUsual isEqual:url]) {
        openAsUsual = nil;
        return NO;
    }
    LCAskUser(@"Install with Union?", LCInstallQuestion(), @[@"Open Union", @"Open Link Normally", @"Cancel"], ^(NSInteger index) {
        if(index == 0) {
            LCSendInstallRequest(source);
        } else if(index == 1) {
            openAsUsual = url;
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:completion];
            openAsUsual = nil;
            return;
        }
        if(completion) completion(index == 0);
    });
    return YES;
}

#pragma mark - Dependency loading (diagnostics)

// When a guest app tries to load a library that isn't here (e.g. a jailbreak
// runtime like /usr/lib/systemhook.dylib), note it in the Stand-In Log so the
// missing dependency is obvious. This only observes and reports: it calls the
// real dlopen and returns its real result, never faking a load. dlerror() is
// left untouched so the app's own error handling still works.

static void *LCGuest_dlopen(const char *path, int mode) {
    void *handle = dlopen(path, mode);
    if(path && !handle) {
        LCStandInLogOnce(path, "Load: %s is not available (the app asked to load it)", path);
    }
    return handle;
}

static void LCSetUpDependencyLogging(void) {
    LCReplaceFunction(dlopen, LCGuest_dlopen);
    LCStandInLog("OK dependency logging: missing libraries the app loads will be named");
}

#pragma mark - Other running apps

// Apps with "proc_info-allow" expect to list running processes. Union never
// touches the real process list: the app is shown only itself. (Which apps are
// installed is answered separately by the app-list stand-in above.)

// <libproc.h> isn't on the iOS SDK include path; the symbols exist at runtime,
// so declaring them is enough to take their address and hook them.
int proc_listpids(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize);
int proc_listallpids(void *buffer, int buffersize);

static int LCProc_listpids(uint32_t type, uint32_t typeinfo, void *buffer, int buffersize) {
    // Union: answer from the shared process table so a guest sees every Union
    // guest process (and the host), not just itself. Falls back to self alone
    // when the table is empty or unreachable.
    UnionProcRecord recs[UNION_PROC_CAP];
    int n = UnionProcSnapshot(recs, UNION_PROC_CAP);
    pid_t pids[UNION_PROC_CAP + 1];
    int c = 0;
    BOOL haveSelf = NO;
    for (int i = 0; i < n && c < (int)(sizeof(pids)/sizeof(pids[0])); i++) {
        pids[c++] = recs[i].pid;
        if (recs[i].pid == getpid()) haveSelf = YES;
    }
    if (!haveSelf && c < (int)(sizeof(pids)/sizeof(pids[0]))) pids[c++] = getpid();
    LCStandInLogOnce("proc_listpids", "Other apps: process list asked, showed Union's guest processes");
    int need = c * (int)sizeof(pid_t);
    if(!buffer || buffersize <= 0) return need;
    int canCopy = buffersize / (int)sizeof(pid_t);
    if (canCopy > c) canCopy = c;
    if (canCopy <= 0) { errno = ENOMEM; return -1; }
    memcpy(buffer, pids, (size_t)canCopy * sizeof(pid_t));
    return canCopy * (int)sizeof(pid_t);
}

static int LCProc_listallpids(void *buffer, int buffersize) {
    return LCProc_listpids(0, 0, buffer, buffersize);
}

static void LCSetUpProcessList(void) {
    LCReplaceFunction(proc_listpids, LCProc_listpids);
    LCReplaceFunction(proc_listallpids, LCProc_listallpids);
    LCStandInLog("OK other running apps: the app will see only itself (no real process list)");
}

#pragma mark - Hardware

// Apps with an IOKit exception expect to talk to hardware directly. iOS denies
// that to a normally signed app. Union makes the calls fail cleanly so the app
// can carry on instead of closing. No real hardware access is given.

#ifndef kIOReturnNotPermitted
#define kIOReturnNotPermitted 0xe00002e2
#endif

static mach_port_t LCIOServiceGetMatchingService(mach_port_t main, CFDictionaryRef match) {
    if(match) CFRelease(match); // this call consumes one reference to `match`
    LCStandInLogOnce("IOServiceGetMatchingService", "Hardware: a service was asked for, answered none");
    return MACH_PORT_NULL;
}

static kern_return_t LCIOServiceGetMatchingServices(mach_port_t main, CFDictionaryRef match, mach_port_t *existing) {
    if(match) CFRelease(match);
    if(existing) *existing = MACH_PORT_NULL;
    LCStandInLogOnce("IOServiceGetMatchingServices", "Hardware: services were asked for, answered none");
    return kIOReturnNotPermitted;
}

static kern_return_t LCIOServiceOpen(mach_port_t service, mach_port_t owner, uint32_t type, mach_port_t *connect) {
    if(connect) *connect = MACH_PORT_NULL;
    LCStandInLogOnce("IOServiceOpen", "Hardware: open refused cleanly (no real access)");
    return kIOReturnNotPermitted;
}

static void LCSetUpHardware(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
    if(!iokit) {
        LCStandInLog("Note hardware: IOKit isn't loaded, nothing to stand in for");
        return;
    }
    void *matching = dlsym(iokit, "IOServiceGetMatchingService");
    void *matchings = dlsym(iokit, "IOServiceGetMatchingServices");
    void *serviceOpen = dlsym(iokit, "IOServiceOpen");
    if(matching) LCReplaceFunction(matching, LCIOServiceGetMatchingService);
    if(matchings) LCReplaceFunction(matchings, LCIOServiceGetMatchingServices);
    if(serviceOpen) LCReplaceFunction(serviceOpen, LCIOServiceOpen);
    LCStandInLog("%shardware: direct hardware calls fail cleanly (no real access)", matching || serviceOpen ? "OK " : "FAILED ");
}

#pragma mark - Private data

// Apps with a private "com.apple.private.tcc.*" entitlement expect to reach
// protected data (contacts, photos, location, ...) without the usual prompt.
// Union can't give that. It answers the quiet pre-check with "not determined"
// so the app doesn't crash and then goes through iOS's normal request, which
// still shows the user the real prompt before any access.

// 0 = granted, 1 = denied, 2 = not determined.
static int64_t LCTCCPreflight(CFStringRef service, CFDictionaryRef options) {
    char name[128] = "a service";
    if(service) CFStringGetCString(service, name, sizeof(name), kCFStringEncodingUTF8);
    LCStandInLogOnce(name, "Private data: %s checked, answered 'not determined' (iOS still asks)", name);
    return 2;
}

static void LCSetUpPrivateData(void) {
    void *tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY);
    void *preflight = tcc ? dlsym(tcc, "TCCAccessPreflight") : NULL;
    if(preflight) {
        LCReplaceFunction(preflight, LCTCCPreflight);
        LCStandInLog("OK private data: protected-data checks answered 'ask the user' (no real access)");
    } else {
        LCStandInLog("Note private data: no TCC pre-check to stand in for");
    }
}

#pragma mark - Entitlement checks

static CFTypeRef (*LCOrigEntitlement)(CFTypeRef, CFStringRef, CFErrorRef *);
static CFTypeRef LCEntitlement(CFTypeRef task, CFStringRef name, CFErrorRef *error) {
    NSDictionary *original = NSUserDefaults.guestAppInfo[@"UnionEntitlements"];
    id value = name && [original isKindOfClass:NSDictionary.class] ? original[(__bridge NSString *)name] : nil;
    const char *text = [(__bridge NSString *)name UTF8String] ?: "?";
    LCStandInLogOnce(text, "Permission check %s: %s", text, value ? "answered yes" : "the app wasn't made with it, asked iOS");
    return value ? CFBridgingRetain(value) : LCOrigEntitlement(task, name, error);
}

static void LCSetUpEntitlements(void) {
    LCOrigEntitlement = dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    if(LCOrigEntitlement) LCReplaceFunction(LCOrigEntitlement, LCEntitlement);
    NSDictionary *original = NSUserDefaults.guestAppInfo[@"UnionEntitlements"];
    LCStandInLog("%spermission checks: %lu known from the original app", LCOrigEntitlement ? "OK " : "FAILED ",
                 [original isKindOfClass:NSDictionary.class] ? (unsigned long)original.count : 0UL);
}

__attribute__((constructor))
static void LCSystemStandInsInit(void) {
    if(!LCStandInsOn()) return;
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    LCStandInLog("%s %s, iOS %s, %s", [NSString stringWithFormat:@"%@", info[@"CFBundleIdentifier"]].UTF8String,
                 [NSString stringWithFormat:@"%@", info[@"CFBundleShortVersionString"]].UTF8String,
                 UIDevice.currentDevice.systemVersion.UTF8String, NSUserDefaults.isLiveProcess ? "multitask" : "full screen");
    LCSetUpFiles();
    LCSetUpPickedFolder();
    LCSetUpDependencyLogging();
    LCSetUpAppList();
    LCSetUpProcessList();
    LCSetUpHardware();
    LCSetUpInstalling();
    LCSetUpPrivateData();
    LCSetUpEntitlements();
    LCStandInLog("Setup finished, the app starts now");
}
