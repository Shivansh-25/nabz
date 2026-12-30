// Nabz updating itself. It replaces a program on somebody's Mac, so: every byte from the network is taken as
// hostile, nothing is installed that the release key did not sign, and whatever dies at whatever moment, there is
// a working Nabz where Nabz was.
//
// Ask GitHub -> Nabz-<v>.dmg.sig -> the DMG -> size and hash -> mount it unseen -> check the bundle -> copy it
// beside the app -> check the copy -> wait for a quiet moment -> start a helper (this same program, already
// trusted) -> quit -> the helper exchanges the two bundles in one rename and opens the new one -> the new one
// reports that it has opened -> the old one is deleted. No report: they are exchanged back.
//
// The contract in nabz.h is for the main thread. The network, the disk and other programs are used elsewhere.
#import <AppKit/AppKit.h>
#include <crt_externs.h>
#include <fcntl.h>
#include <libproc.h>
#include <objc/runtime.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <sys/attr.h>
#include <sys/file.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>

#include "nabz.h"
#include "release.h"

#define RELEASES_API @"https://api.github.com/repos/Shivansh-25/nabz/releases?per_page=10"
#define RELEASES_FILES @"https://github.com/Shivansh-25/nabz/releases/download/"
#define RELEASES_PAGE @"https://github.com/Shivansh-25/nabz/releases"
#define HELPER_FLAG "--nabz-update-helper"
enum { ANSWER_MAX = 1 << 20, DAY_S = 86400, ASK_GAP_S = 5, TRIES = 2 };

// Changed by the tests only. In the app nothing from outside reaches any of these.
static NSString *api_url = RELEASES_API, *files_url = RELEASES_FILES, *public_key = @NABZ_RELEASE_KEY;
static NSDictionary *info_override;
static NSString *app_override, *cache_override;
static NSUserDefaults *store;
static double exit_s = 30, appear_s = 30, report_s = 90, settle_s = 5;

#ifdef NABZ_UPDATE_TEST
// A test build may be pointed at a server on this Mac and be stopped between two steps, by a file beside the app.
// package.sh refuses to package a binary that contains this mark.
__attribute__((used)) static const char test_mark[] = "NABZ-TEST-BUILD";
static NSDictionary *test;
static NSString *test_dir;

static void test_config(NSString *app) {
    test_dir = app.stringByDeletingLastPathComponent;
    test = [NSDictionary dictionaryWithContentsOfFile:[test_dir stringByAppendingPathComponent:@"update-test.plist"]];
    if (test[@"api"]) api_url = test[@"api"];
    if (test[@"files"]) files_url = test[@"files"];
    if (test[@"key"]) public_key = test[@"key"];
    if (test[@"appear"]) appear_s = [test[@"appear"] doubleValue];
    if (test[@"report"]) report_s = [test[@"report"] doubleValue];
    if (test[@"exit"]) exit_s = [test[@"exit"] doubleValue];
}
static void note(NSString *what) {
    if (!test_dir) return;
    int fd = open([test_dir stringByAppendingPathComponent:@"update.log"].fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0600);
    if (fd < 0) return;
    dprintf(fd, "%d %s\n", getpid(), what.UTF8String);
    close(fd);
}
// Waits at this stage for as long as the file it leaves lies there: the test kills it, or removes the file.
static void pause_at(NSString *stage) {
    note(stage);
    if (![test[@"pause"] isEqual:stage]) return;
    NSString *held = [test_dir stringByAppendingPathComponent:@"paused"];
    [[NSString stringWithFormat:@"%d", getpid()] writeToFile:held atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    while (access(held.fileSystemRepresentation, F_OK) == 0) usleep(50000);
}
#else
#define test_config(app) ((void)0)
#define note(...) ((void)0)
#define pause_at(stage) ((void)0)
#endif

// ---- who and where we are ------------------------------------------------------------------------

static NSString *info(NSString *key) {
    id value = info_override ? info_override[key] : [NSBundle.mainBundle objectForInfoDictionaryKey:key];
    return [value isKindOfClass:NSString.class] ? value : nil;
}
static NSString *own_app(void) { return app_override ?: NSBundle.mainBundle.bundlePath; }
static NSString *own_id(void) { return info(@"CFBundleIdentifier"); }
static NSString *own_version(void) { return info(@"CFBundleShortVersionString"); }
static NSString *own_name(void) { return info(@"CFBundleName"); }
static NSString *own_exe(void) { return info(@"CFBundleExecutable"); }
static NSString *exe_in(NSString *app) { return [NSString stringWithFormat:@"%@/Contents/MacOS/%@", app, own_exe()]; }
static NSUserDefaults *kept(void) { return store ?: NSUserDefaults.standardUserDefaults; }
static double uptime(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; } // stands still while asleep
static double wall(void) { return NSDate.date.timeIntervalSince1970; }

static NSString *cache(NSString *file) {
    NSString *folder = cache_override ?: [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:own_id()];
    return [folder stringByAppendingPathComponent:file];
}

// A folder of ours that nobody else can read or write.
static BOOL private_folder(NSString *path) {
    const char *p = path.fileSystemRepresentation;
    struct stat st;
    if (mkdir(p, 0700) != 0 && errno != EEXIST) return NO;
    return lstat(p, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == getuid() && chmod(p, 0700) == 0;
}

static BOOL there(NSString *path) {
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0;
}

static BOOL same_path(NSString *a, NSString *b) {
    char x[PATH_MAX], y[PATH_MAX];
    return a && b && realpath(a.fileSystemRepresentation, x) && realpath(b.fileSystemRepresentation, y) && !strcmp(x, y);
}

// Held by whoever is working on an update: one copy of Nabz, then its helper, which inherits it.
static int lock_fd = -1;
static BOOL have_lock(void) {
    if (lock_fd >= 0) return YES;
    if (!private_folder(cache(@""))) return NO;
    int fd = open(cache(@"lock").fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return NO;
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) { close(fd); return NO; }
    lock_fd = fd;
    return YES;
}

static BOOL write_all(int fd, const void *bytes, size_t length) {
    for (size_t done = 0; done < length;) {
        ssize_t n = write(fd, (const char *)bytes + done, length - done);
        if (n <= 0) return NO;
        done += (size_t)n;
    }
    return YES;
}

// The journal and the outcome: written whole or not at all, and on the disk before anything relies on them.
static BOOL save(NSString *path, NSDictionary *what) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:what format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    NSString *part = [path stringByAppendingString:@".new"];
    int fd = open(part.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0600);
    BOOL good = fd >= 0 && data && write_all(fd, data.bytes, data.length) && fsync(fd) == 0;
    if (fd >= 0) close(fd);
    return good && rename(part.fileSystemRepresentation, path.fileSystemRepresentation) == 0;
}

static NSDictionary *load(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    id plist = data.length && data.length < 65536 ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL] : nil;
    return [plist isKindOfClass:NSDictionary.class] ? plist : nil;
}
static NSString *text_in(NSDictionary *d, NSString *key) { return [d[key] isKindOfClass:NSString.class] ? d[key] : nil; }

// ---- other processes -----------------------------------------------------------------------------

static uint64_t start_of(pid_t pid) {
    struct proc_bsdinfo about;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &about, sizeof about) != sizeof about) return 0;
    return about.pbi_start_tvsec * 1000000 + about.pbi_start_tvusec;
}

// Our own person's processes, other than this one, that run the program at exe.
static int running(NSString *exe, pid_t *out, int cap) {
    char want[PATH_MAX], has[PROC_PIDPATHINFO_MAXSIZE];
    if (!realpath(exe.fileSystemRepresentation, want)) return 0;
    static _Thread_local pid_t pids[8192];
    int bytes = proc_listpids(PROC_UID_ONLY, getuid(), pids, sizeof pids), count = 0;
    for (int i = 0; i < bytes / (int)sizeof *pids; i++) {
        if (pids[i] <= 0 || pids[i] == getpid() || proc_pidpath(pids[i], has, sizeof has) <= 0 || strcmp(has, want)) continue;
        if (out && count >= cap) break;
        if (out) out[count] = pids[i];
        count++;
    }
    return count;
}

// Starts a program with nothing of ours open in it, except `keep`. 0 when it could not be started.
static pid_t spawn(NSArray<NSString *> *args, int keep, short flags) {
    char *argv[16] = {0};
    for (NSUInteger i = 0; i < args.count && i < 15; i++) argv[i] = (char *)args[i].fileSystemRepresentation;
    posix_spawn_file_actions_t files;
    posix_spawnattr_t how;
    posix_spawn_file_actions_init(&files);
    posix_spawnattr_init(&how);
    for (int fd = 0; fd < 3; fd++) posix_spawn_file_actions_addopen(&files, fd, "/dev/null", O_RDWR, 0);
    if (keep >= 0) posix_spawn_file_actions_addinherit_np(&files, keep);
    posix_spawnattr_setflags(&how, (short)(POSIX_SPAWN_CLOEXEC_DEFAULT | flags));
    pid_t pid = 0;
    if (posix_spawn(&pid, argv[0], &files, &how, argv, *_NSGetEnviron()) != 0) pid = 0;
    posix_spawn_file_actions_destroy(&files);
    posix_spawnattr_destroy(&how);
    return pid;
}

// The exit status of a system tool, or -1. It is killed when it takes longer than allowed.
static int run(NSArray<NSString *> *args, double allowed) {
    pid_t pid = spawn(args, -1, 0);
    if (!pid) return -1;
    int status = 0;
    for (double until = uptime() + allowed;;) {
        pid_t done = waitpid(pid, &status, WNOHANG);
        if (done == pid) return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        if (done < 0 && errno != EINTR) return -1;
        if (uptime() > until) { kill(pid, SIGKILL); waitpid(pid, &status, 0); return -1; }
        usleep(20000);
    }
}

// ---- the disk image ------------------------------------------------------------------------------

static BOOL mounted(NSString *at) {
    struct statfs fs;
    char real[PATH_MAX];
    return realpath(at.fileSystemRepresentation, real) && statfs(real, &fs) == 0 && !strcmp(fs.f_mntonname, real);
}

static BOOL attach(NSString *dmg, NSString *at) {
    return private_folder(at) && run(@[ @"/usr/bin/hdiutil", @"attach", @"-readonly", @"-nobrowse", @"-noautoopen", @"-mountpoint", at, dmg ], 60) == 0 && mounted(at);
}

static void detach(NSString *at) {
    if (mounted(at) && run(@[ @"/usr/bin/hdiutil", @"detach", at ], 30) != 0) run(@[ @"/usr/bin/hdiutil", @"detach", at, @"-force" ], 30);
    rmdir(at.fileSystemRepresentation);
}

// ---- is this bundle what it should be ------------------------------------------------------------

// The hash of the code seal, when the seal over the whole bundle holds. nil otherwise.
static NSData *sealed(NSString *app) {
    NSString *name = own_id();
    if ([name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\"\\"]].location != NSNotFound) return nil;
    SecStaticCodeRef code = NULL;
    SecRequirementRef must = NULL;
    CFDictionaryRef about = NULL;
    NSData *hash = nil;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:app isDirectory:YES], kSecCSDefaultFlags, &code) == errSecSuccess
        && SecRequirementCreateWithString((__bridge CFStringRef)[NSString stringWithFormat:@"identifier \"%@\"", name], kSecCSDefaultFlags, &must) == errSecSuccess
        && SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode, must) == errSecSuccess
        && SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &about) == errSecSuccess)
        hash = ((__bridge NSDictionary *)about)[(__bridge NSString *)kSecCodeInfoUnique];
    if (about) CFRelease(about);
    if (must) CFRelease(must);
    if (code) CFRelease(code);
    return hash;
}

// The same, when the bundle is also this app, in exactly this version, and runs on this Mac.
static NSString *checked(NSString *app, NSString *version, uint32_t *why) {
    *why = NABZ_WHY_BUNDLE;
    struct stat st;
    for (NSString *folder in @[ app, [app stringByAppendingString:@"/Contents"], [app stringByAppendingString:@"/Contents/MacOS"] ])
        if (lstat(folder.fileSystemRepresentation, &st) != 0 || !S_ISDIR(st.st_mode)) return nil; // a link is no folder
    NSString *plist = [app stringByAppendingString:@"/Contents/Info.plist"], *exe = exe_in(app);
    for (NSString *file in @[ plist, exe ])
        if (lstat(file.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) return nil;
    NSDictionary *about = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:plist] error:NULL];
    if (![about[@"CFBundleIdentifier"] isEqual:own_id()] || ![about[@"CFBundleShortVersionString"] isEqual:version]
        || ![about[@"CFBundleExecutable"] isEqual:own_exe()]) return nil;
    uint32_t need[4];
    NSOperatingSystemVersion os = NSProcessInfo.processInfo.operatingSystemVersion;
    uint32_t have[4] = { (uint32_t)os.majorVersion, (uint32_t)os.minorVersion, (uint32_t)os.patchVersion, 0 };
    if (!version_of(about[@"LSMinimumSystemVersion"], need)) return nil;
    if (compare_versions(need, have) > 0) { *why = NABZ_WHY_MACOS; return nil; }
    NSArray *chips = CFBridgingRelease(CFBundleCopyExecutableArchitecturesForURL((__bridge CFURLRef)[NSURL fileURLWithPath:exe]));
    if (![chips containsObject:@(kCFBundleExecutableArchitectureARM64)]) return nil;
    NSData *hash = sealed(app);
    if (!hash) return nil;
    *why = NABZ_WHY_NONE;
    return hex_of(hash);
}

// ---- can this copy replace itself ----------------------------------------------------------------

static BOOL can_exchange(const char *volume) {
    struct { uint32_t length; vol_capabilities_attr_t has; } __attribute__((packed)) got;
    struct attrlist ask = { .bitmapcount = ATTR_BIT_MAP_COUNT, .volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES };
    if (getattrlist(volume, &ask, &got, sizeof got, 0) != 0) return NO;
    return (got.has.capabilities[VOL_CAPABILITIES_INTERFACES] & got.has.valid[VOL_CAPABILITIES_INTERFACES] & VOL_CAP_INT_RENAME_SWAP) != 0;
}

// What runs here is what is on the disk: nobody has put another copy in its place meanwhile.
static BOOL is_what_runs(void) {
    SecCodeRef me = NULL;
    BOOL same = SecCodeCopySelf(kSecCSDefaultFlags, &me) == errSecSuccess && SecCodeCheckValidity(me, kSecCSDefaultFlags, NULL) == errSecSuccess;
    if (me) CFRelease(me);
    NSDictionary *about = [NSDictionary dictionaryWithContentsOfURL:[NSURL fileURLWithPath:[own_app() stringByAppendingString:@"/Contents/Info.plist"]] error:NULL];
    return same && [about[@"CFBundleShortVersionString"] isEqual:own_version()];
}

// NONE when this copy may put another in its place without asking anybody for a password.
static uint32_t cannot_replace(void) {
    NSString *app = own_app();
    uint32_t v[4];
    if (!own_id() || !own_exe() || !own_name() || ![app hasSuffix:@".app"] || !version_of(own_version(), v)) return NABZ_WHY_NOT_APP;
    SecKeyRef key = release_key(public_key);
    if (!key) return NABZ_WHY_NO_KEY;
    CFRelease(key);
    if ([app containsString:@"/AppTranslocation/"]) return NABZ_WHY_TRANSLOCATED;
    const char *path = app.fileSystemRepresentation;
    struct stat st;
    struct statfs fs;
    if (lstat(path, &st) != 0 || !S_ISDIR(st.st_mode) || statfs(path, &fs) != 0) return NABZ_WHY_CHANGED;
    if (fs.f_flags & MNT_RDONLY) return NABZ_WHY_READONLY;
    if (access(app.stringByDeletingLastPathComponent.fileSystemRepresentation, W_OK) != 0) return NABZ_WHY_PERMISSION;
    // All of it ours and unlocked, or the old copy could not be deleted afterwards.
    NSMutableArray<NSString *> *all = [NSMutableArray arrayWithObject:@""];
    [all addObjectsFromArray:[NSFileManager.defaultManager subpathsOfDirectoryAtPath:app error:NULL] ?: @[]];
    for (NSString *part in all) {
        if (lstat([app stringByAppendingPathComponent:part].fileSystemRepresentation, &st) != 0 || st.st_uid != getuid()
            || (st.st_flags & (UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)) || (S_ISDIR(st.st_mode) && !(st.st_mode & S_IWUSR)))
            return NABZ_WHY_PERMISSION;
    }
    if (!can_exchange(fs.f_mntonname)) return NABZ_WHY_VOLUME;
    return is_what_runs() ? NABZ_WHY_NONE : NABZ_WHY_CHANGED;
}

// ---- beside the app ------------------------------------------------------------------------------

// Where the new copy waits, on the app's own volume: a hidden folder next to it, holding "next".
static NSString *staging_for(NSString *app) {
    return [app.stringByDeletingLastPathComponent stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.update-%u", app.lastPathComponent, getuid()]];
}

static void remove_staging(NSString *app) {
    NSString *staging = staging_for(app);
    struct stat st;
    if (app.length && lstat(staging.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode) && st.st_uid == getuid())
        [NSFileManager.defaultManager removeItemAtPath:staging error:NULL];
}

static void remove_downloads(void) {
    detach(cache(@"mnt"));
    for (NSString *file in @[ @"update.dmg", @"update.sig" ]) unlink(cache(file).fileSystemRepresentation);
}

// ---- the helper ----------------------------------------------------------------------------------
//
// The journal (in the cache folder) says what is being done: app, from, to, token, closed, login, when and,
// once the new one has been given up on, rolledback. Which of the two bundles is at which path is read from the
// disk, never from the journal, so a death between two steps leaves nothing that could be believed wrongly.
//
// Crash points, and what is at the app's path then. The next start is what a person or the login item does.
//   before the exchange            old   next start deletes the journal and the copy
//   after the exchange, not open   new   next start of new finds no helper, starts one from the old copy to watch it
//   new open, not yet reported     new   the same: it is watched, and exchanged back if it does not report
//   reported, old not deleted      new   next start deletes the old copy
//   rolling back, before exchange  new   as "new open": watched again, and exchanged back again
//   rolled back, not tidied        old   next start reads "rolledback", remembers the version, tidies

static NSString *journal_path(void) { return cache(@"journal.plist"); }
static NSString *outcome_path(void) { return cache(@"outcome.plist"); }
static NSString *waiting_path(void) { return cache(@"waiting"); }
static NSString *opened_path(NSString *token) { return cache([@"opened-" stringByAppendingString:token]); }

static void forget(NSDictionary *journal) {
    NSString *token = text_in(journal, @"token");
    unlink(journal_path().fileSystemRepresentation);
    unlink(waiting_path().fileSystemRepresentation);
    if (token) unlink(opened_path(token).fileSystemRepresentation);
    remove_staging(text_in(journal, @"app"));
}

static BOOL open_behind(NSString *app) { // without coming to the front; a new instance even if another copy runs
    return run(@[ @"/usr/bin/open", @"-g", @"-n", app ], 30) == 0;
}

// Only ever for our own new copy, which has not said that it opened.
static void end_all(NSString *exe) {
    pid_t pids[32];
    int n = running(exe, pids, 32);
    for (int i = 0; i < n; i++) kill(pids[i], SIGTERM);
    for (double until = uptime() + 2; n && uptime() < until; usleep(50000)) n = running(exe, pids, 32);
    for (int i = 0; i < n; i++) kill(pids[i], SIGKILL);
    for (double until = uptime() + 2; n && uptime() < until; usleep(50000)) n = running(exe, pids, 32);
}

// YES once the new copy has said it opened. NO when it went away without saying so, or took too long.
static BOOL await_report(NSString *app, NSString *opened) {
    double from = uptime();
    for (BOOL seen = NO;; usleep(100000)) {
        if (there(opened)) return YES;
        double spent = uptime() - from;
        if (running(exe_in(app), NULL, 0)) seen = YES;
        else if (seen || spent > appear_s) { usleep(500000); return there(opened); }
        if (spent > report_s) return NO;
    }
}

static void say_outcome(NSDictionary *journal, NSString *kind, uint32_t why) {
    save(outcome_path(), @{ @"kind": kind, @"version": text_in(journal, @"to") ?: @"", @"why": @(why),
        @"closed": @([journal[@"closed"] boolValue]), @"when": @(wall()) });
}

// Nothing was exchanged. Nabz has quit for it, so it is opened again.
static int give_up(NSDictionary *journal, uint32_t why) {
    NSString *app = text_in(journal, @"app");
    note([NSString stringWithFormat:@"gave up, why %u", why]);
    say_outcome(journal, @"failed", why);
    forget(journal);
    if (!running(exe_in(app), NULL, 0)) open_behind(app);
    return 1;
}

static int roll_back(NSDictionary *journal) {
    NSString *app = text_in(journal, @"app"), *next = [staging_for(app) stringByAppendingPathComponent:@"next"];
    end_all(exe_in(app));
    pause_at(@"before-swap-back");
    NSMutableDictionary *marked = [journal mutableCopy];
    marked[@"rolledback"] = @YES;
    save(journal_path(), marked);
    pause_at(@"swap-back-marked");
    if (renamex_np(next.fileSystemRepresentation, app.fileSystemRepresentation, RENAME_SWAP) != 0) {
        note(@"could not exchange back"); // the journal stays: the next start tries again
        open_behind(app);
        return 1;
    }
    pause_at(@"after-swap-back");
    say_outcome(journal, @"rolledback", NABZ_WHY_DID_NOT_OPEN);
    forget(journal);
    open_behind(app);
    return 0;
}

// argv: flag, "install" or "watch", the pid and start of the Nabz that asked, the lock, the two code hashes.
static int helper(char **argv) {
    BOOL watch = !strcmp(argv[2], "watch");
    pid_t parent = atoi(argv[3]);
    uint64_t parent_start = strtoull(argv[4], NULL, 10);
    lock_fd = atoi(argv[5]);
    NSString *old_hash = @(argv[6]), *new_hash = @(argv[7]);
    // Read now: after the exchange the same path holds the other bundle's Info.plist.
    NSString *mine = own_app();
    (void)own_id(), (void)own_exe(), (void)own_name(), (void)own_version();

    NSDictionary *journal = load(journal_path());
    NSString *app = text_in(journal, @"app"), *to = text_in(journal, @"to"), *token = text_in(journal, @"token");
    if (!app || !to || !token) return 1;
    NSString *next = [staging_for(app) stringByAppendingPathComponent:@"next"];
    // Only ever our own bundle, and only against what waits beside it.
    if (!same_path(mine, watch ? next : app)) return 1;
    test_config(app);
    NSString *opened = opened_path(token);

    if (watch) {
        note(@"watching");
        if (await_report(app, opened)) { forget(journal); return 0; }
        return roll_back(journal);
    }

    for (double until = uptime() + exit_s; kill(parent, 0) == 0 && start_of(parent) == parent_start; usleep(50000))
        if (uptime() > until) { forget(journal); return 1; } // it never quit: nothing has been touched
    pause_at(@"before-swap");
    if (running(exe_in(app), NULL, 0)) { forget(journal); return 0; } // opened again meanwhile: leave it alone

    uint32_t why;
    BOOL good = [hex_of(sealed(app)) isEqual:old_hash] && [checked(next, to, &why) isEqual:new_hash];
    if (!good) return give_up(journal, NABZ_WHY_BUNDLE);
    int fd = open(waiting_path().fileSystemRepresentation, O_WRONLY | O_CREAT | O_NOFOLLOW, 0600);
    if (fd < 0) return give_up(journal, NABZ_WHY_SPACE);
    close(fd);
    if (renamex_np(next.fileSystemRepresentation, app.fileSystemRepresentation, RENAME_SWAP) != 0) return give_up(journal, NABZ_WHY_SWAP);
    pause_at(@"after-swap");
    // What was checked is what was exchanged.
    if (![hex_of(sealed(app)) isEqual:new_hash] || !open_behind(app)) return roll_back(journal);
    pause_at(@"after-open");
    if (!await_report(app, opened)) return roll_back(journal);
    pause_at(@"confirmed");
    forget(journal);
    return 0;
}

static pid_t spawn_helper(NSString *program, NSString *kind, NSString *old_hash, NSString *new_hash) {
    NSArray *args = @[ program, @HELPER_FLAG, kind, [NSString stringWithFormat:@"%d", getpid()],
        [NSString stringWithFormat:@"%llu", start_of(getpid())], [NSString stringWithFormat:@"%d", lock_fd], old_hash, new_hash ];
    // A session of its own, or macOS would end it together with the Nabz it waits for.
    return spawn(args, lock_fd, POSIX_SPAWN_SETSID);
}

// ---- at the very start ---------------------------------------------------------------------------

static uint32_t relaunch, happened;
static NSString *happened_version, *confirm_path;
static BOOL login_again;

static void report(void) {
    if (!confirm_path) return;
    rename(waiting_path().fileSystemRepresentation, confirm_path.fileSystemRepresentation);
    confirm_path = nil;
}

// An update relaunch was not asked for by anyone at this moment, so it does not take the keyboard.
static void stay_behind(void) {
    static BOOL kept_back;
    if (kept_back) return;
    kept_back = YES;
    Method loud = class_getInstanceMethod(NSApplication.class, @selector(activateIgnoringOtherApps:));
    IMP was_loud = method_setImplementation(loud, imp_implementationWithBlock(^(id app, BOOL regardless) { (void)app; (void)regardless; }));
    Method quiet = class_getInstanceMethod(NSApplication.class, sel_registerName("activate"));
    IMP was_quiet = quiet ? method_setImplementation(quiet, imp_implementationWithBlock(^(id app) { (void)app; })) : NULL;
    dispatch_async(dispatch_get_main_queue(), ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            method_setImplementation(loud, was_loud);
            if (quiet) method_setImplementation(quiet, was_quiet);
        });
    });
}

static void came_up(BOOL closed) {
    relaunch = closed ? NABZ_RELAUNCH_CLOSED : NABZ_RELAUNCH_OPEN;
    stay_behind();
}

// Before anything of Nabz runs, so that a new version which fails at once is still caught.
static void wake_up(void) {
    test_config(own_app());
    NSDictionary *outcome = load(outcome_path());
    if (outcome && text_in(outcome, @"version")) {
        unlink(outcome_path().fileSystemRepresentation);
        happened_version = text_in(outcome, @"version");
        if ([outcome[@"kind"] isEqual:@"rolledback"]) happened = NABZ_HAPPENED_ROLLED_BACK;
        // Whatever stopped it, it is not tried again on its own.
        [kept() setObject:happened_version forKey:@"updateFailed"];
        if (wall() - [outcome[@"when"] doubleValue] < 120) came_up([outcome[@"closed"] boolValue]);
    }
    NSDictionary *journal = load(journal_path());
    NSString *from = text_in(journal, @"from"), *to = text_in(journal, @"to"), *token = text_in(journal, @"token");
    if (!from || !to || !token || !same_path(text_in(journal, @"app"), own_app())) return;

    if ([own_version() isEqual:to]) {
        if (wall() - [journal[@"when"] doubleValue] < 120) came_up([journal[@"closed"] boolValue]);
        happened = NABZ_HAPPENED_UPDATED;
        happened_version = from;
        login_again = [journal[@"login"] boolValue];
        if ([journal[@"rolledback"] boolValue]) happened = NABZ_HAPPENED_NOTHING;
        BOOL alone = have_lock(); // no helper is waiting for our report
        if (there(opened_path(token))) {
            if (alone) forget(journal);
            return;
        }
        confirm_path = opened_path(token);
        NSString *old = [staging_for(own_app()) stringByAppendingPathComponent:@"next"];
        NSData *old_seal = alone && there(old) ? sealed(old) : nil;
        if (old_seal) spawn_helper(exe_in(old), @"watch", hex_of(old_seal), @"-");
        // "I have opened": the main run loop has gone on turning for a while, or a person quit us properly.
        dispatch_async(dispatch_get_main_queue(), ^{
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(settle_s * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ report(); });
        });
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            (void)n;
            report();
        }];
    } else if ([own_version() isEqual:from] && have_lock()) {
        // Still the old one, or back to it, and no helper left.
        if ([journal[@"rolledback"] boolValue]) {
            happened = NABZ_HAPPENED_ROLLED_BACK;
            happened_version = to;
            [kept() setObject:to forKey:@"updateFailed"];
        }
        forget(journal);
    }
}

__attribute__((constructor)) static void update_early(void) {
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    @autoreleasepool {
        if (argc == 8 && !strcmp(argv[1], HELPER_FLAG)) _exit(helper(argv));
        // Not for --tree, --render and the like: those come and go, and are nobody opening Nabz.
        if (NSBundle.mainBundle.bundleIdentifier && !(argc > 1 && !strncmp(argv[1], "--", 2))) wake_up();
    }
}

// ---- the network ---------------------------------------------------------------------------------

// Where a release's files may come from: GitHub, and the hosts it sends a download on to.
static BOOL allowed_url(NSURL *url) {
    if (url.user || url.password || !url.host) return NO;
#ifdef NABZ_UPDATE_TEST
    if ([url.scheme isEqualToString:@"http"] && [url.host isEqualToString:@"127.0.0.1"]) return YES;
#endif
    return [url.scheme isEqualToString:@"https"] && !url.port
        && [@[ @"github.com", @"release-assets.githubusercontent.com", @"objects.githubusercontent.com" ] containsObject:url.host];
}

static atomic_uint_fast64_t job; // goes up to drop whatever is being done
static NSURLSession *open_session; // the one request there may be, under @synchronized(NabzFetch.class)

@interface NabzFetch : NSObject <NSURLSessionDataDelegate> {
@public
    int fd; // -1: into data
    uint64_t limit, got;
    uint32_t why;
    long status;
    BOOL follow;
    int hops;
    NSMutableData *data;
    dispatch_semaphore_t done;
    void (^progress)(uint64_t got);
}
@end
@implementation NabzFetch
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))answer {
    status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
    if (status != 200) why = NABZ_WHY_SERVER;
    else if (response.expectedContentLength > 0 && (uint64_t)response.expectedContentLength > limit) why = NABZ_WHY_SIZE;
    answer(why ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)part {
    if (why) return;
    if (part.length > limit - got) why = NABZ_WHY_SIZE;
    else if (fd < 0) [data appendData:part];
    else {
        __block BOOL good = YES;
        [part enumerateByteRangesUsingBlock:^(const void *bytes, NSRange range, BOOL *stop) {
            if (!write_all(fd, bytes, range.length)) { good = NO; *stop = YES; }
        }];
        if (!good) why = NABZ_WHY_SPACE;
    }
    if (why) { [task cancel]; return; }
    got += part.length;
    if (progress) progress(got);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))go {
    go(follow && ++hops <= 4 && allowed_url(request.URL) ? request : nil); // nil: the redirect itself is the answer
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (!why && error) {
        NSArray *offline = @[ @(NSURLErrorNotConnectedToInternet), @(NSURLErrorNetworkConnectionLost), @(NSURLErrorCannotFindHost),
            @(NSURLErrorCannotConnectToHost), @(NSURLErrorDNSLookupFailed), @(NSURLErrorTimedOut), @(NSURLErrorDataNotAllowed),
            @(NSURLErrorInternationalRoamingOff) ];
        why = [error.domain isEqualToString:NSURLErrorDomain] && [offline containsObject:@(error.code)] ? NABZ_WHY_OFFLINE : NABZ_WHY_SERVER;
    }
    if (!why && status != 200) why = NABZ_WHY_SERVER;
    dispatch_semaphore_signal(done);
}
@end

// One GET, waited for. Nothing is stored or sent along: no cookies, cache or passwords, and no word about this Mac.
static uint32_t fetch(NSString *address, NabzFetch *into, uint64_t of_job) {
    NSURL *url = [NSURL URLWithString:address];
    if (!url) return NABZ_WHY_SERVER;
    NSURLSessionConfiguration *how = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    how.HTTPCookieStorage = nil;
    how.HTTPShouldSetCookies = NO;
    how.URLCache = nil;
    how.URLCredentialStorage = nil;
    how.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    how.timeoutIntervalForRequest = 30;
    how.timeoutIntervalForResource = 600;
    // Left alone, Accept-Language lists the person's languages.
    how.HTTPAdditionalHeaders = @{ @"User-Agent": @"Nabz", @"Accept-Language": @"en", @"Accept": into->follow ? @"application/octet-stream" : @"application/vnd.github+json" };
    into->done = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:how delegate:into delegateQueue:nil];
    @synchronized (NabzFetch.class) {
        if (of_job != job) { [session invalidateAndCancel]; return NABZ_WHY_CANCELLED; }
        open_session = session;
        [[session dataTaskWithURL:url] resume];
    }
    dispatch_semaphore_wait(into->done, DISPATCH_TIME_FOREVER);
    [session finishTasksAndInvalidate];
    @synchronized (NabzFetch.class) { if (open_session == session) open_session = nil; }
    return of_job != job ? NABZ_WHY_CANCELLED : into->why;
}

// GitHub's answer, taken as hostile. NO when it is not a list. Only version numbers are taken from it: the
// addresses are put together here. *file is what the newest release's .sig is named after, nil when it has none.
// A release counts when its tag is a plain version ("v0.4.0", not "v0.4.0-beta"). GitHub's "pre-release" box
// does not matter: every Nabz release has had it ticked.
static BOOL newest_in(NSData *answer, NSString **version, NSString **tag, NSString **file) {
    *version = *tag = *file = nil;
    if (!answer.length || answer.length > ANSWER_MAX) return NO;
    id list = [NSJSONSerialization JSONObjectWithData:answer options:0 error:NULL];
    if (![list isKindOfClass:NSArray.class]) return NO;
    uint32_t most[4] = {0};
    for (id release in list) {
        if (![release isKindOfClass:NSDictionary.class]) continue;
        id draft = release[@"draft"], named = release[@"tag_name"];
        if (![draft isKindOfClass:NSNumber.class] || [draft boolValue] || ![named isKindOfClass:NSString.class]) continue;
        NSString *plain = [named hasPrefix:@"v"] ? [named substringFromIndex:1] : named;
        uint32_t v[4];
        if (!version_of(plain, v) || (*version && compare_versions(v, most) <= 0)) continue;
        memcpy(most, v, sizeof most);
        *version = plain;
        *tag = named;
        *file = nil;
        id assets = release[@"assets"];
        if (![assets isKindOfClass:NSArray.class]) continue;
        NSMutableSet *names = [NSMutableSet new];
        for (id asset in assets)
            if ([asset isKindOfClass:NSDictionary.class] && [asset[@"name"] isKindOfClass:NSString.class]) [names addObject:asset[@"name"]];
        NSString *start = [own_name() stringByAppendingString:@"-"];
        for (NSString *name in names) {
            if (![name hasPrefix:start] || ![name hasSuffix:@".dmg.sig"] || name.length <= start.length + 8) continue;
            NSString *x = [name substringWithRange:NSMakeRange(start.length, name.length - start.length - 8)];
            uint32_t w[4];
            if (version_of(x, w) && compare_versions(w, v) == 0 && [names containsObject:[name substringToIndex:name.length - 4]]) *file = x;
        }
    }
    return YES;
}

static NSString *file_url(NSString *tag, NSString *file, NSString *ending) {
    return [NSString stringWithFormat:@"%@%@/%@-%@.dmg%@", files_url, tag, own_name(), file, ending];
}

// ---- download and unpack -------------------------------------------------------------------------

// From the release's .sig to a checked copy waiting beside the app. On the worker queue.
static uint32_t obtain(NSString *version, NSString *tag, NSString *file, uint64_t of_job, void (^percent)(uint32_t), NSString **hash) {
    uint32_t why = cannot_replace();
    if (why) return why;
    if (load(journal_path())) return NABZ_WHY_BUSY; // another copy's update is not finished
    remove_downloads();
    remove_staging(own_app());
    if (!allowed_url([NSURL URLWithString:file_url(tag, file, @"")])) return NABZ_WHY_SERVER;

    NabzFetch *sig = [NabzFetch new];
    sig->fd = -1;
    sig->follow = YES;
    sig->limit = NABZ_SIG_MAX;
    sig->data = [NSMutableData new];
    if ((why = fetch(file_url(tag, file, @".sig"), sig, of_job))) return why;
    NabzRelease *release = release_from(sig->data, public_key);
    if (!release) return NABZ_WHY_SIGNATURE;
    // The version inside the signed text decides, so an old release cannot be passed off as a new one.
    uint32_t signed_as[4], listed[4];
    if (!version_of(release.version, signed_as) || !version_of(version, listed) || compare_versions(signed_as, listed) != 0
        || !newer(release.version, own_version())) return NABZ_WHY_NOT_NEWER;

    NSString *dmg = cache(@"update.dmg");
    int fd = open(dmg.fileSystemRepresentation, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0) return NABZ_WHY_SPACE;
    NabzFetch *image = [NabzFetch new];
    image->fd = fd;
    image->follow = YES;
    image->limit = release.size; // never more than what was signed
    uint64_t all = release.size;
    __block uint32_t last = 0;
    image->progress = ^(uint64_t got) {
        uint32_t p = (uint32_t)(got * 100 / all);
        if (p != last) percent(last = p);
    };
    why = fetch(file_url(tag, file, @""), image, of_job);
    uint64_t size = 0;
    NSString *sum = why ? nil : sha256_of(fd, &size);
    close(fd);
    if (!why && size != release.size) why = NABZ_WHY_SIZE;
    if (!why && ![sum isEqualToString:release.sha256]) why = NABZ_WHY_HASH;
    if (why) { remove_downloads(); return why; }

    // Only a disk image the release key signed is ever handed to macOS to mount.
    NSString *mount = cache(@"mnt"), *staging = staging_for(own_app()), *next = [staging stringByAppendingPathComponent:@"next"];
    NSString *inside = [mount stringByAppendingPathComponent:[own_name() stringByAppendingString:@".app"]];
    if (!attach(dmg, mount)) why = NABZ_WHY_IMAGE;
    else if (checked(inside, release.version, &why)) {
        NSError *error = nil;
        if (!private_folder(staging) || ![NSFileManager.defaultManager copyItemAtPath:inside toPath:next error:&error]) {
            why = NABZ_WHY_SPACE;
        } else {
            *hash = checked(next, release.version, &why); // the copy, so nothing can change between check and use
        }
    }
    remove_downloads();
    if (of_job != job) why = NABZ_WHY_CANCELLED;
    if (why) remove_staging(own_app());
    return why;
}

// ---- what the app is told ------------------------------------------------------------------------

static nabz_update told;
static uint32_t mode = NABZ_UPDATE_OFF;
static BOOL started, untouched_mode, checking, preparing, installing, wanted, no_more_auto;
static double asked_at = -ASK_GAP_S;
static NSString *found, *found_tag, *found_file, *staged, *staged_hash;
static NSTimer *hourly;
static void (*quit_app)(void); // the tests' own; otherwise as Quit in the menu

static dispatch_queue_t worker(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("local.nabz.update", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)); });
    return queue;
}

static void tell(uint32_t state, uint32_t why) {
    told.state = state;
    told.why = why;
    told.percent = 0;
}

static void tell_of(NSString *version) {
    memset(told.version, 0, sizeof told.version);
    if (version) strlcpy((char *)told.version, version.UTF8String, sizeof told.version);
}

static void tell_failure(uint32_t why) {
    BOOL cannot = why == NABZ_WHY_NOT_APP || why == NABZ_WHY_TRANSLOCATED || why == NABZ_WHY_READONLY || why == NABZ_WHY_PERMISSION
        || why == NABZ_WHY_VOLUME || why == NABZ_WHY_CHANGED || why == NABZ_WHY_NO_KEY || why == NABZ_WHY_UNSIGNED || why == NABZ_WHY_MACOS;
    tell(cannot ? NABZ_UPDATE_CANNOT : why == NABZ_WHY_OFFLINE ? NABZ_UPDATE_OFFLINE : NABZ_UPDATE_FAILED, why);
}

static void drop_staged(void) {
    if (!staged) return;
    staged = staged_hash = nil;
    NSString *app = own_app();
    dispatch_async(worker(), ^{ if (!load(journal_path())) remove_staging(app); });
}

static void drop_found(void) {
    found = found_tag = found_file = nil;
    for (NSString *key in @[ @"updateVersion", @"updateTag", @"updateFile" ]) [kept() removeObjectForKey:key];
    drop_staged();
    tell_of(nil);
}

// What was found before, when it still holds: stored values are checked like the answer they came from.
static void recall_found(void) {
    NSString *version = [kept() stringForKey:@"updateVersion"], *tag = [kept() stringForKey:@"updateTag"], *file = [kept() stringForKey:@"updateFile"];
    uint32_t v[4], t[4], f[4];
    if (!version_of(version, v) || !newer(version, own_version()) || !tag.length) return;
    if (!version_of([tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag, t) || compare_versions(t, v)) return;
    if (file && (!version_of(file, f) || compare_versions(f, v))) return;
    found = version;
    found_tag = tag;
    found_file = file;
}

static void begin_install(void);
static void prepare(void);

// Something newer is known. What now depends on whether this copy can replace itself, and on the mode.
static void act(void) {
    if (!found || preparing || installing) return;
    tell_of(found);
    if (!wanted && [[kept() stringForKey:@"updateFailed"] isEqualToString:found]) { tell(NABZ_UPDATE_FAILED, NABZ_WHY_DID_NOT_OPEN); return; }
    if (!found_file) { wanted = NO; tell_failure(NABZ_WHY_UNSIGNED); return; }
    uint64_t of_job = job;
    NSString *version = found;
    dispatch_async(worker(), ^{
        uint32_t why = cannot_replace();
        dispatch_async(dispatch_get_main_queue(), ^{
            if (of_job != job || preparing || installing || ![found isEqualToString:version]) return;
            if (why) { wanted = NO; tell_failure(why); return; }
            if ([staged isEqualToString:version]) {
                tell(NABZ_UPDATE_READY, NABZ_WHY_NONE);
                if (wanted) begin_install();
            } else if (wanted || mode == NABZ_UPDATE_AUTO) prepare();
            else tell(NABZ_UPDATE_FOUND, NABZ_WHY_NONE);
        });
    });
}

static void prepare(void) {
    if (!have_lock()) { wanted = NO; tell(NABZ_UPDATE_FAILED, NABZ_WHY_BUSY); return; }
    preparing = YES;
    tell(NABZ_UPDATE_DOWNLOADING, NABZ_WHY_NONE);
    uint64_t of_job = job;
    NSString *version = found, *tag = found_tag, *file = found_file;
    dispatch_async(worker(), ^{
        NSString *hash = nil;
        uint32_t why = obtain(version, tag, file, of_job, ^(uint32_t p) {
            dispatch_async(dispatch_get_main_queue(), ^{ if (of_job == job && preparing) told.percent = p; });
        }, &hash);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (of_job != job) return; // cancelled, and whoever cancelled has said so
            preparing = NO;
            note([NSString stringWithFormat:@"prepared %@, why %u", version, why]);
            if (why) { wanted = NO; tell_failure(why); return; }
            staged = version;
            staged_hash = hash;
            tell(NABZ_UPDATE_READY, NABZ_WHY_NONE);
            if (wanted) begin_install();
        });
    });
}

static void answered(uint32_t why, NSData *answer) {
    NSString *version, *tag, *file;
    if (!why && !newest_in(answer, &version, &tag, &file)) why = NABZ_WHY_SERVER;
    if (why) { // what was found before stands
        wanted = NO;
        tell_failure(why);
        return;
    }
    if (!version || !newer(version, own_version())) { // none, or it was withdrawn
        wanted = NO;
        drop_found();
        tell(NABZ_UPDATE_CURRENT, NABZ_WHY_NONE);
        return;
    }
    if (![staged isEqualToString:version]) drop_staged();
    found = version;
    found_tag = tag;
    found_file = file;
    [kept() setObject:version forKey:@"updateVersion"];
    [kept() setObject:tag forKey:@"updateTag"];
    [kept() setObject:file forKey:@"updateFile"]; // nil removes it
    act();
}

// A day after the last try, whether it worked or not, and across restarts.
static BOOL due(double at) {
    double tried = [kept() doubleForKey:@"updateTried"];
    if (tried > at) { // the clock was set back: wait a day from here
        [kept() setDouble:at forKey:@"updateTried"];
        return NO;
    }
    return !(at - tried < DAY_S);
}

static void ask(BOOL by_person) {
    if (checking || preparing || installing) return;
    if (by_person) {
        if (uptime() - asked_at < ASK_GAP_S) return;
        asked_at = uptime();
    } else if (mode == NABZ_UPDATE_OFF || !due(wall())) return;
    uint32_t v[4];
    if (!version_of(own_version(), v)) { // a bare binary has nothing to compare with
        if (by_person) tell(NABZ_UPDATE_CANNOT, NABZ_WHY_NOT_APP);
        return;
    }
    checking = YES;
    [kept() setDouble:wall() forKey:@"updateTried"]; // noted before anything can fail
    BOOL silent = !by_person && staged; // the daily look does not hide that one is ready
    if (!silent) tell(NABZ_UPDATE_CHECKING, NABZ_WHY_NONE);
    uint64_t of_job = job;
    NSString *address = api_url;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NabzFetch *list = [NabzFetch new];
        list->fd = -1;
        list->limit = ANSWER_MAX;
        list->data = [NSMutableData new];
        uint32_t why = fetch(address, list, of_job);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (of_job != job) return;
            checking = NO;
            if (why && silent) return;
            answered(why, list->data);
        });
    });
}

static void begin_install(void) {
    if (installing || preparing || !staged) return;
    if (!have_lock()) { wanted = NO; tell(NABZ_UPDATE_FAILED, NABZ_WHY_BUSY); return; }
    installing = YES;
    wanted = NO;
    tell(NABZ_UPDATE_INSTALLING, NABZ_WHY_NONE);
    BOOL closed = (nabz_window_state() & NABZ_CLOSED) != 0, login = nabz_login() == NABZ_LOGIN_ON;
    NSString *app = own_app(), *from = own_version(), *to = staged, *hash = staged_hash, *program = exe_in(app);
    dispatch_async(worker(), ^{
        uint32_t why = cannot_replace(), bundle_why = 0;
        if (!why && load(journal_path())) why = NABZ_WHY_BUSY;
        // Quitting one of two copies of the same app would leave the other running the old code.
        if (!why && running(program, NULL, 0)) why = NABZ_WHY_BUSY;
        NSString *next = [staging_for(app) stringByAppendingPathComponent:@"next"];
        if (!why && ![checked(next, to, &bundle_why) isEqualToString:hash]) why = bundle_why ?: NABZ_WHY_BUNDLE;
        NSData *own_seal = why ? nil : sealed(app);
        if (!why && !own_seal) why = NABZ_WHY_CHANGED;
        uint8_t random[16];
        arc4random_buf(random, sizeof random);
        if (!why && !save(journal_path(), @{ @"app": app, @"from": from, @"to": to, @"token": hex_of([NSData dataWithBytes:random length:16]),
                @"closed": @(closed), @"login": @(login), @"when": @(wall()) })) why = NABZ_WHY_SPACE;
        dispatch_async(dispatch_get_main_queue(), ^{
            pid_t child = why ? 0 : spawn_helper(program, @"install", hex_of(own_seal), hash);
            if (!child) {
                installing = NO;
                if (!why) unlink(journal_path().fileSystemRepresentation);
                if (why && why != NABZ_WHY_BUSY) drop_staged();
                tell_failure(why ?: NABZ_WHY_SWAP);
                return;
            }
            // Still here when the helper has ended: we were not quit, and it has left everything as it was.
            dispatch_source_t ended = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)child, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
            dispatch_source_set_event_handler(ended, ^{
                waitpid(child, NULL, WNOHANG);
                dispatch_source_cancel(ended);
                installing = NO;
                no_more_auto = YES;
                staged = staged_hash = nil;
                tell(NABZ_UPDATE_FAILED, NABZ_WHY_STAYED);
            });
            dispatch_resume(ended);
            if (quit_app) quit_app();
            else dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
        });
    });
}

// ---- the contract --------------------------------------------------------------------------------

// A missing choice is automatic, except for whoever answered 0.2's question: "news" 1 was Tell me, 0 was no.
static uint32_t chosen_mode(BOOL *untouched) {
    id set = [kept() objectForKey:@"updates"], old = [kept() objectForKey:@"news"];
    *untouched = NO;
    if ([set isKindOfClass:NSNumber.class] && [set intValue] >= NABZ_UPDATE_OFF && [set intValue] <= NABZ_UPDATE_AUTO) return (uint32_t)[set intValue];
    if (!old) { *untouched = YES; return NABZ_UPDATE_AUTO; }
    return [old isKindOfClass:NSNumber.class] && [old intValue] == 1 ? NABZ_UPDATE_TELL : NABZ_UPDATE_OFF;
}

static void every_hour(BOOL on) {
    if (!on) {
        [hourly invalidate];
        hourly = nil;
    } else if (!hourly) { // looks once an hour whether a day has passed
        hourly = [NSTimer scheduledTimerWithTimeInterval:3600 repeats:YES block:^(NSTimer *t) { (void)t; ask(NO); }];
        hourly.tolerance = 600;
    }
}

// What an earlier run left behind. Only by whoever holds the lock, so never under a helper's feet.
static void tidy(void) {
    if (!have_lock()) return;
    NSString *app = own_app();
    BOOL bundled = [app hasSuffix:@".app"];
    dispatch_async(worker(), ^{
        remove_downloads();
        NSDictionary *journal = load(journal_path());
        NSString *other = text_in(journal, @"app");
        // Another copy's unfinished update stays for it, unless that copy is gone or a week has passed.
        if (journal && !same_path(other, app) && (!there(other) || wall() - [journal[@"when"] doubleValue] > 7 * DAY_S)) forget(journal);
        if (!load(journal_path()) && bundled) remove_staging(app);
    });
}

void nabz_update_start(void) {
    if (started) return;
    started = YES;
    mode = chosen_mode(&untouched_mode);
    if (login_again) nabz_set_login(1); // macOS keeps the item; this tells it about the new copy
    tidy();
    if (mode == NABZ_UPDATE_OFF) return;
    every_hour(YES);
    recall_found();
    ask(NO);
    if (!checking) act();
}

void nabz_update_state(nabz_update *out) {
    @autoreleasepool {
        *out = told;
        out->mode = mode;
        out->flags = 0;
        if (untouched_mode && mode == NABZ_UPDATE_AUTO && ![kept() boolForKey:@"updatesTold"]) out->flags |= NABZ_UPDATE_INTRODUCE;
        if (found && [[kept() stringForKey:@"updateDismissed"] isEqualToString:found]) out->flags |= NABZ_UPDATE_DISMISSED;
    }
}

void nabz_update_introduced(void) {
    @autoreleasepool { [kept() setBool:YES forKey:@"updatesTold"]; }
}

void nabz_update_cancel(void) {
    if (!checking && !preparing) return;
    @synchronized (NabzFetch.class) {
        job++;
        [open_session invalidateAndCancel];
    }
    checking = preparing = wanted = NO;
    tell(found ? NABZ_UPDATE_FOUND : NABZ_UPDATE_IDLE, NABZ_WHY_NONE);
}

void nabz_update_set_mode(uint32_t to) {
    @autoreleasepool {
        if (to > NABZ_UPDATE_AUTO) return;
        [kept() setInteger:(NSInteger)to forKey:@"updates"];
        [kept() setBool:YES forKey:@"updatesTold"];
        uint32_t was = mode;
        mode = to;
        if (!started || was == to) return;
        if (to == NABZ_UPDATE_OFF) {
            nabz_update_cancel();
            wanted = NO;
            every_hour(NO);
            if (!installing) {
                drop_found();
                tell(NABZ_UPDATE_IDLE, NABZ_WHY_NONE);
            }
            return;
        }
        every_hour(YES);
        if (to == NABZ_UPDATE_TELL && preparing && !wanted) nabz_update_cancel();
        else if (was == NABZ_UPDATE_OFF) ask(YES); // they just asked to be told
        else act();
    }
}

void nabz_update_check(void) {
    @autoreleasepool { ask(YES); }
}

void nabz_update_install(void) {
    @autoreleasepool {
        if (installing) return;
        wanted = YES;
        if (preparing || checking) return; // it goes on to install
        if (staged) begin_install();
        else if (found) act();
        else ask(YES);
    }
}

void nabz_update_quiet(void) {
    @autoreleasepool {
        if (mode != NABZ_UPDATE_AUTO || !staged || checking || preparing || installing || no_more_auto || NSApp.isActive) return;
        // Whatever goes wrong unforeseen must not become Nabz restarting over and over.
        NSString *version = staged;
        NSInteger tries = [[kept() stringForKey:@"updateTriedVersion"] isEqualToString:version] ? [kept() integerForKey:@"updateTries"] : 0;
        if (tries >= TRIES || [[kept() stringForKey:@"updateFailed"] isEqualToString:version]) return;
        [kept() setObject:version forKey:@"updateTriedVersion"];
        [kept() setInteger:tries + 1 forKey:@"updateTries"];
        begin_install();
    }
}

uint32_t nabz_update_happened(uint8_t *out, size_t cap) {
    @autoreleasepool {
        uint32_t what = happened;
        const char *version = happened_version.UTF8String;
        if (!what || !version || strlen(version) >= cap) return NABZ_HAPPENED_NOTHING;
        memset(out, 0, cap);
        memcpy(out, version, strlen(version));
        happened = NABZ_HAPPENED_NOTHING;
        return what;
    }
}

uint32_t nabz_update_relaunch(void) { return relaunch; }

void nabz_update_page(void) {
    @autoreleasepool { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:RELEASES_PAGE]]; } // never an address from the answer
}

void nabz_update_dismiss(void) {
    @autoreleasepool { if (found) [kept() setObject:found forKey:@"updateDismissed"]; }
}
