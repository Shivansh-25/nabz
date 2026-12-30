// The sampler behind nabz.h. Strictly read-only: it never signals, changes or writes to any process.
// (The one exception to "never signals" is its own ps or nettop child, if that overruns.)
#define __STDC_WANT_LIB_EXT1__ 1 // memset_s
#include "nabz.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_types.h>
#include <net/route.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_CPUS 256
#define PS_EVERY_NS 4000000000ull
#define PS_DEADLINE_NS 1000000000ull
#define NET_EVERY_NS 900000000ull
#define NET_IDLE_NS 9500000000ull // enough to have an average ready when somebody looks
#define NET_DEADLINE_NS 1000000000ull

// Variables, not constants, so the tests need not wait.
static uint64_t look_every_ns = 10000000000ull; // ports and working folder of one process
static uint64_t look_new_ns = 1500000000ull;    // a new process gets this long to start listening
static uint64_t awake_every_ns = 4500000000ull;
static double awake_age_s = 10;                 // shorter holds are passing work, not worth a word

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static uint64_t ticks_to_ns(uint64_t ticks, uint32_t numer, uint32_t denom) {
    return ticks / denom * numer + ticks % denom * numer / denom; // no intermediate overflow
}

// ---- text ----------------------------------------------------------------------------------------

// Length of the well-formed UTF-8 sequence at s, or 0. Rejects overlongs, surrogates and > U+10FFFF.
static size_t utf8_len(const uint8_t *s, size_t n) {
    uint8_t c = s[0], lo = 0x80, hi = 0xBF;
    size_t len;
    if (c < 0x80) return 1;
    if (c >= 0xC2 && c <= 0xDF) len = 2;
    else if (c >= 0xE0 && c <= 0xEF) { len = 3; if (c == 0xE0) lo = 0xA0; if (c == 0xED) hi = 0x9F; }
    else if (c >= 0xF0 && c <= 0xF4) { len = 4; if (c == 0xF0) lo = 0x90; if (c == 0xF4) hi = 0x8F; }
    else return 0;
    if (n < len || s[1] < lo || s[1] > hi) return 0;
    for (size_t i = 2; i < len; i++)
        if ((s[i] & 0xC0) != 0x80) return 0;
    return len;
}

// Appends src to dst[used..cap) as clean UTF-8: controls dropped, bad bytes become '?'. Whole characters only.
// Returns the new length; *cut is set when something did not fit.
static size_t clean_append(uint8_t *dst, size_t used, size_t cap, const char *src, size_t len, bool *cut) {
    const uint8_t *s = (const uint8_t *)src;
    for (size_t i = 0; i < len;) {
        size_t n = utf8_len(s + i, len - i);
        const uint8_t *from = s + i;
        if (n == 0) { from = (const uint8_t *)"?"; n = 1; i += 1; }
        else {
            i += n;
            bool control = (n == 1 && (from[0] < 0x20 || from[0] == 0x7F)) || (n == 2 && from[0] == 0xC2 && from[1] < 0xA0)
                || (n == 3 && from[0] == 0xE2 && from[1] == 0x80 && (from[2] == 0xA8 || from[2] == 0xA9));
            if (control) continue;
        }
        if (used + n > cap) { if (cut) *cut = true; break; }
        memcpy(dst + used, from, n);
        used += n;
    }
    return used;
}

// ---- argv ----------------------------------------------------------------------------------------

typedef struct { const char *p, *end; int left; bool saw_empty; } argv_iter;

static size_t argmax(void) {
    int mib[2] = {CTL_KERN, KERN_ARGMAX}, v = 0;
    size_t n = sizeof v;
    return sysctl(mib, 2, &v, &n, NULL, 0) == 0 && v > 0 ? (size_t)v : 1u << 20;
}

// KERN_PROCARGS2 layout: int argc, exec path, NULs up to pointer alignment, argc strings, then the ENVIRONMENT.
// argv[0] is located by alignment rather than by skipping NULs, so an empty argv[0] cannot shift the count into
// the environment. Anything unexpected yields no arguments at all.
static bool argv_open(const char *buf, size_t len, argv_iter *it) {
    int argc;
    if (len <= sizeof argc) return false;
    memcpy(&argc, buf, sizeof argc);
    size_t path = strnlen(buf + sizeof argc, len - sizeof argc);
    size_t start = sizeof argc + ((path + 1 + 7) & ~(size_t)7);
    if (argc <= 0 || start >= len) return false;
    for (size_t i = sizeof argc + path; i < start; i++)
        if (buf[i] != 0) return false;
    *it = (argv_iter){buf + start, buf + len, argc, false};
    return true;
}

static bool looks_like_env(const char *s, size_t n) {
    size_t i = 0;
    while (i < n && ((s[i] >= 'A' && s[i] <= 'Z') || s[i] == '_' || (i && s[i] >= '0' && s[i] <= '9'))) i++;
    return i > 0 && i < n && s[i] == '=';
}

static bool argv_next(argv_iter *it, const char **arg, size_t *n) {
    if (it->left <= 0 || it->p >= it->end) return false;
    *arg = it->p;
    *n = strnlen(it->p, (size_t)(it->end - it->p));
    // A process that retitled itself leaves empty strings behind, and argc may then reach past its argv.
    if (it->saw_empty && looks_like_env(*arg, *n)) { it->left = 0; return false; }
    if (*n == 0) it->saw_empty = true;
    it->p += *n + 1;
    it->left--;
    return true;
}

// Bytes read into buf, or 0.
static size_t read_procargs(pid_t pid, char *buf, size_t cap) {
    int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid};
    size_t n = cap;
    return sysctl(mib, 3, buf, &n, NULL, 0) == 0 ? n : 0;
}

static bool arg_is(const char *a, size_t n, const char *lit) { return n == strlen(lit) && memcmp(a, lit, n) == 0; }

static uint32_t role_from_args(argv_iter it) {
    static const char type_key[] = "--type=", sub_key[] = "--utility-sub-type=";
    char type[32] = "", sub[128] = "";
    bool extension = false;
    const char *a;
    size_t n;
    while (argv_next(&it, &a, &n)) {
        if (n > 7 && memcmp(a, type_key, 7) == 0) strlcpy(type, a + 7, sizeof type);
        else if (n > 19 && memcmp(a, sub_key, 19) == 0) strlcpy(sub, a + 19, sizeof sub);
        else if (arg_is(a, n, "--extension-process")) extension = true;
    }
    if (!strcmp(type, "renderer")) return extension ? NABZ_ROLE_EXTENSION : NABZ_ROLE_TAB;
    if (!strcmp(type, "gpu-process")) return NABZ_ROLE_GPU;
    if (!strcmp(type, "crashpad-handler")) return NABZ_ROLE_CRASH;
    if (!strcmp(type, "utility")) {
        if (strstr(sub, "network")) return NABZ_ROLE_NETWORK;
        if (strstr(sub, "storage")) return NABZ_ROLE_STORAGE;
        if (strstr(sub, "audio")) return NABZ_ROLE_AUDIO;
        if (strstr(sub, "video")) return NABZ_ROLE_VIDEO;
        return NABZ_ROLE_UTILITY;
    }
    return NABZ_ROLE_NONE;
}

// ---- what a runtime runs -------------------------------------------------------------------------
// Text from the kernel only. The folder and the script are never opened or listed: macOS might then
// ask for access to Documents.

enum { RUN_NONE, RUN_NODE, RUN_BUN, RUN_DENO, RUN_PYTHON, RUN_RUBY, RUN_JAVA, RUN_PHP, RUN_PERL };
enum { SCRIPT_NONE, SCRIPT_PATH, SCRIPT_NAME }; // NAME: a module, class or task, so no folder to look at

// exe is the program's file name. "python3.12" and "perl5.34" count, "php-fpm" does not.
static int runtime_of(const char *exe) {
    static const struct { const char *name; int kind; } known[] = {
        {"node", RUN_NODE}, {"nodejs", RUN_NODE}, {"bun", RUN_BUN}, {"deno", RUN_DENO}, {"python", RUN_PYTHON},
        {"Python", RUN_PYTHON}, {"pypy", RUN_PYTHON}, {"ruby", RUN_RUBY}, {"java", RUN_JAVA}, {"php", RUN_PHP}, {"perl", RUN_PERL},
    };
    for (size_t i = 0; i < sizeof known / sizeof *known; i++) {
        size_t n = strlen(known[i].name);
        if (strncmp(exe, known[i].name, n) != 0) continue;
        const char *rest = exe + n;
        rest += strspn(rest, "0123456789.");
        if (!*rest || (known[i].kind == RUN_PYTHON && !strcmp(rest, "t"))) return known[i].kind;
    }
    return RUN_NONE;
}

// Whether word is one of the space-separated words.
static bool one_of(const char *words, const char *word) {
    size_t n = strlen(word);
    for (const char *w = words; n && *w; w += strcspn(w, " "), w += strspn(w, " "))
        if (strcspn(w, " ") == n && !memcmp(w, word, n)) return true;
    return false;
}

// The script, jar, module or class in the arguments, into out. An empty argument ends the search: it is the
// mark of a process that rewrote its arguments, and what follows may be its environment.
static int script_of(int kind, argv_iter it, char *out, size_t cap) {
    const char *a;
    size_t n;
    bool sub_done = false, module_next = false;
    if (!argv_next(&it, &a, &n) || !n) return SCRIPT_NONE; // argv[0]
    while (argv_next(&it, &a, &n)) {
        if (!n || n >= cap || a + n >= it.end) break; // too long, or cut off with no NUL
        int sort = module_next ? SCRIPT_NAME : SCRIPT_PATH;
        if (!module_next && a[0] == '-') {
            if (n == 1) break; // the script comes from stdin
            if (!strcmp(a, "--")) continue;
            const char *takes = "";
            if (kind == RUN_PYTHON && a[1] != '-') { // letters may be bundled: -Im pkg
                size_t i = 1;
                while (i < n && !strchr("cmWX", a[i])) i++;
                if (i == n) continue;
                if (a[i] == 'c') break;
                if (a[i] == 'm') {
                    if (i + 1 < n) { strlcpy(out, a + i + 1, cap); return SCRIPT_NAME; }
                    module_next = true;
                } else if (i + 1 == n && !argv_next(&it, &a, &n)) break;
                continue;
            }
            if ((kind == RUN_RUBY || kind == RUN_PERL) && a[1] != '-') {
                const char *valued = kind == RUN_RUBY ? "IrCE" : "IMm";
                if (strchr(valued, a[1])) { if (n == 2 && !argv_next(&it, &a, &n)) break; continue; }
                if (!strchr("WKFTix0lC", a[1]) && strpbrk(a + 1, kind == RUN_RUBY ? "e" : "eE")) break; // code, not a file
                continue;
            }
            switch (kind) {
            case RUN_PYTHON: takes = "--check-hash-based-pycs"; break;
            case RUN_NODE:
                if (one_of("-e -p -pe --eval --print", a)) return SCRIPT_NONE;
                if (!strcmp(a, "--run")) { module_next = true; continue; }
                takes = "-r --require --import --loader --experimental-loader -C --conditions --env-file --env-file-if-exists "
                        "--title --input-type --inspect-port --debug-port";
                break;
            case RUN_BUN:
                if (one_of("-e -p --eval --print", a)) return SCRIPT_NONE;
                takes = "-r --preload --require --import --cwd -c --config --env-file --port -d --define";
                break;
            case RUN_DENO: takes = "-c --config --import-map --lock --cert --location --seed --env-file -L --log-level --port --host"; break;
            case RUN_JAVA:
                if (!strcmp(a, "-jar")) continue; // the jar is the next plain argument
                if (!strcmp(a, "-m") || !strcmp(a, "--module")) { module_next = true; continue; }
                takes = "-cp -classpath --class-path -p --module-path --upgrade-module-path --add-opens --add-exports --add-modules --add-reads";
                break;
            case RUN_PHP:
                if (one_of("-r -R -B -E", a)) return SCRIPT_NONE;
                takes = "-d -c -t -z -S";
                break;
            }
            if (one_of(takes, a) && !argv_next(&it, &a, &n)) break;
            continue;
        }
        if (kind == RUN_JAVA && a[0] == '@') continue; // a file of more arguments
        if (kind == RUN_BUN || kind == RUN_DENO) {
            if (!sub_done && one_of(kind == RUN_BUN ? "run x" : "run serve test task watch", a)) { sub_done = true; continue; }
            if (!sub_done && one_of("add build cache check compile create eval exec fmt info init install link lint outdated patch "
                                    "pm publish remove repl test uninstall unlink update upgrade why", a)) break;
        }
        if (kind == RUN_JAVA && !(n > 4 && !strcmp(a + n - 4, ".jar"))) { // a class: keep its last part
            const char *dot = strrchr(a, '.'), *slash = strrchr(a, '/');
            if (slash) a = slash + 1; // module/class
            if (dot && dot >= a) a = dot + 1;
            sort = SCRIPT_NAME;
        }
        strlcpy(out, a, cap);
        return *out ? sort : SCRIPT_NONE;
    }
    return SCRIPT_NONE;
}

// dir joined with path, "." and ".." resolved as text. False when it does not fit or there is no start.
static bool join_path(const char *dir, const char *path, char *out, size_t cap) {
    size_t used = 0;
    if (path[0] != '/' && dir[0] != '/') return false;
    const char *parts[2] = {path[0] == '/' ? "" : dir, path};
    for (int i = 0; i < 2; i++)
        for (const char *s = parts[i]; *s;) {
            s += strspn(s, "/");
            size_t n = strcspn(s, "/");
            if (n == 2 && s[0] == '.' && s[1] == '.') { while (used && out[--used] != '/') {} }
            else if (n && !(n == 1 && s[0] == '.')) {
                if (used + n + 2 > cap) return false;
                out[used++] = '/';
                memcpy(out + used, s, n);
                used += n;
            }
            s += n;
        }
    if (!used) out[used++] = '/';
    out[used] = 0;
    return true;
}

// "my-shop", or "my-shop/api" when the last part alone says little. 0 for a folder that says nothing.
static size_t folder_label(const char *dir, const char *home, uint8_t out[64]) {
    char path[PATH_MAX];
    if (dir[0] != '/' || !join_path("", dir, path, sizeof path) || !strcmp(path, "/") || !strcmp(path, home)) return 0;
    char first[16] = "";
    size_t n = strcspn(path + 1, "/");
    if (n < sizeof first) memcpy(first, path + 1, n);
    if (one_of("tmp private var usr opt System Library", first)) return 0;
    for (const char *s = path; (s = strstr(s, "/node_modules")); s++)
        if (s[13] == '/' || !s[13]) return 0;
    char *slash = strrchr(path, '/'), *leaf = slash + 1, *from = leaf;
    if (leaf[0] == '.') return 0;
    if (slash != path && one_of("src app apps api server web client backend frontend packages scripts public cmd pkg lib dist build bin "
                                "target out www", leaf)) {
        *slash = 0;
        if (strcmp(path, home)) from = strrchr(path, '/') + 1;
        *slash = '/';
    }
    if (strlen(from) > 64) from = leaf; // the last part matters most
    return clean_append(out, 0, 64, from, strlen(from), NULL);
}

// Used when the working folder says nothing: the script's name, or for "index.js" and the like its folder.
static size_t script_label(int sort, const char *script, const char *dir, const char *home, uint8_t out[64]) {
    if (sort == SCRIPT_NONE) return 0;
    const char *end = script + strlen(script);
    if (sort == SCRIPT_PATH && strstr(script, "://")) end = script + strcspn(script, "?#"); // never the query of a URL
    while (end > script && end[-1] == '/') end--;
    const char *base = end;
    while (base > script && base[-1] != '/') base--;
    size_t n = (size_t)(end - base);
    if (sort == SCRIPT_PATH) {
        const char *dot = NULL;
        for (const char *c = base; c < end; c++)
            if (*c == '.') dot = c;
        char stem[16] = "";
        if (dot && (size_t)(dot - base) < sizeof stem) memcpy(stem, base, (size_t)(dot - base));
        bool itself = (n == 1 && base[0] == '.') || (n == 2 && !memcmp(base, "..", 2)); // "node ." runs a folder
        if (itself || one_of("index main server app __main__ manage cli", stem)) {
            char full[PATH_MAX];
            if (strstr(script, "://") || !join_path(dir, script, full, sizeof full)) return 0;
            if (!itself) *strrchr(full, '/') = 0;
            return folder_label(full, home, out);
        }
    }
    return clean_append(out, 0, 64, base, n, NULL);
}

static void working_folder(uint32_t pid, char out[PATH_MAX]) {
    struct proc_vnodepathinfo v;
    out[0] = 0;
    if (proc_pidinfo((int)pid, PROC_PIDVNODEPATHINFO, 0, &v, sizeof v) == sizeof v)
        strlcpy(out, v.pvi_cdir.vip_path, PATH_MAX);
}

static const char *home_folder(void) {
    static char home[PATH_MAX]; // sampling thread only
    if (!home[0]) {
        struct passwd *pw = getpwuid(getuid());
        strlcpy(home, pw && pw->pw_dir ? pw->pw_dir : "/", sizeof home);
    }
    return home;
}

// ---- identity of a process (computed once) -------------------------------------------------------

typedef struct {
    uint32_t pid, resp;
    uint64_t start_us;
    char comm[MAXCOMLEN + 1];
    uint32_t role, flags, name_len;
    uint8_t name[64];
    uint64_t coarse_ns, coarse_mem, coarse_at; // last ps figures; coarse_at == 0 when none
    uint64_t net_in, net_out, net_was_in, net_was_out;
    bool net_seen;
    // What it listens on and runs; the person's own processes only.
    bool looked;
    uint64_t look_at, looked_cpu; // the last look (before the first: not before then), and the CPU time there
    uint16_t ports[8];
    uint32_t port_count, ports_any;
    uint8_t runtime, label_len, script_len;
    uint8_t label[64], script[64]; // script: the label to fall back on when the folder says nothing
} entry;

// The folder's name, else the script's.
static void relabel(entry *e) {
    char dir[PATH_MAX];
    working_folder(e->pid, dir);
    e->label_len = (uint8_t)folder_label(dir, home_folder(), e->label);
    if (!e->label_len) { memcpy(e->label, e->script, e->script_len); e->label_len = e->script_len; }
}

// Whether Info.plist names a different executable than exe. Unreadable or silent plists say no.
static bool other_main_executable(const char *bundle, size_t bundle_len, const char *exe) {
    char plist[PROC_PIDPATHINFO_MAXSIZE + 32];
    int len = snprintf(plist, sizeof plist, "%.*s/Contents/Info.plist", (int)bundle_len, bundle);
    int fd = open(plist, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0 || len <= 0) { if (fd >= 0) close(fd); return false; }
    static const size_t cap = 256 * 1024;
    uint8_t *bytes = malloc(cap);
    ssize_t n = bytes ? read(fd, bytes, cap) : -1;
    close(fd);
    bool other = false;
    if (n > 0) {
        CFDataRef data = CFDataCreate(NULL, bytes, n);
        CFPropertyListRef obj = data ? CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL) : NULL;
        if (obj && CFGetTypeID(obj) == CFDictionaryGetTypeID()) {
            CFTypeRef v = CFDictionaryGetValue(obj, CFSTR("CFBundleExecutable"));
            char declared[1024];
            if (v && CFGetTypeID(v) == CFStringGetTypeID() && CFStringGetCString(v, declared, sizeof declared, kCFStringEncodingUTF8))
                other = strcmp(declared, exe) != 0;
        }
        if (obj) CFRelease(obj);
        if (data) CFRelease(data);
    }
    free(bytes);
    return other;
}

// Display name and APP flag from an executable path; comm when there is no path.
static void name_from_path(const char *path, const char *comm, entry *e) {
    const char *slash = strrchr(path, '/');
    const char *exe = slash ? slash + 1 : path;
    const char *name = exe;
    size_t len = strlen(exe);
    static const char mid[] = ".app/Contents/MacOS";
    size_t dir = slash ? (size_t)(slash - path) : 0, m = sizeof mid - 1;
    if (dir > m && memcmp(path + dir - m, mid, m) == 0) {
        size_t stem_end = dir - m, stem = stem_end;
        while (stem > 0 && path[stem - 1] != '/') stem--;
        size_t stem_len = stem_end - stem;
        bool named_alike = stem_len == strlen(exe) && memcmp(path + stem, exe, stem_len) == 0;
        if (stem_len && (named_alike || !other_main_executable(path, stem_end + 4, exe))) {
            name = path + stem;
            len = stem_len;
            const char *outer = strstr(path, ".app/");
            if (outer == path + stem_end) e->flags |= NABZ_APP; // no enclosing bundle
        }
    }
    e->name_len = (uint32_t)clean_append(e->name, 0, sizeof e->name, name, len, NULL);
    if (e->name_len == 0) e->name_len = (uint32_t)clean_append(e->name, 0, sizeof e->name, comm, strlen(comm), NULL);
}

static void identify(entry *e, uint32_t uid) {
    static int (*responsible)(pid_t);
    static bool looked;
    static char *args;
    static size_t args_cap;
    if (!looked) {
        responsible = (int (*)(pid_t))dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
        looked = true;
    }
    int r = responsible ? responsible((pid_t)e->pid) : 0;
    e->resp = r > 0 ? (uint32_t)r : 0;

    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath((int)e->pid, path, sizeof path) <= 0) path[0] = 0;
    name_from_path(path, e->comm, e);

    uid_t me = getuid();
    if (e->pid && (me == 0 || uid == me)) {
        if (!args) { args_cap = argmax(); args = malloc(args_cap); }
        size_t n = args ? read_procargs((pid_t)e->pid, args, args_cap) : 0;
        argv_iter it;
        const char *slash = strrchr(path, '/');
        if (uid == me) e->runtime = (uint8_t)runtime_of(slash ? slash + 1 : e->comm);
        if (n && argv_open(args, n, &it)) {
            e->role = role_from_args(it);
            char script[PATH_MAX], dir[PATH_MAX];
            int sort = e->runtime ? script_of(e->runtime, it, script, sizeof script) : SCRIPT_NONE;
            if (sort) { // resolved now, while the folder is still the one it started in
                working_folder(e->pid, dir);
                e->script_len = (uint8_t)script_label(sort, script, dir, home_folder(), e->script);
                memset_s(script, sizeof script, 0, sizeof script);
            }
        }
        if (n) memset_s(args, args_cap, 0, n); // it held the environment
        if (e->runtime) relabel(e);
    }
    if (e->role == NABZ_ROLE_NONE) {
        const char *slash = strrchr(path, '/');
        if (strstr(slash ? slash + 1 : e->comm, "crashpad_handler")) e->role = NABZ_ROLE_CRASH;
        else if (strstr(path, ".xpc/")) e->role = NABZ_ROLE_XPC;
    }
}

// ---- ps, for other users' processes --------------------------------------------------------------

// "M:SS.cc", "H:MM:SS" or "D-HH:MM:SS" (fraction allowed on the last field) to nanoseconds.
static bool parse_ps_time(const char *s, const char *end, uint64_t *ns) {
    uint64_t days = 0, field[3] = {0}, frac = 0, scale = 100000000;
    int fields = 0;
    bool have_days = false;
    for (;;) {
        uint64_t v = 0;
        int digits = 0;
        for (; s < end && *s >= '0' && *s <= '9'; s++, digits++) v = v * 10 + (uint64_t)(*s - '0');
        if (digits == 0 || digits > 10) return false;
        if (s < end && *s == '-' && !have_days && fields == 0) { days = v; have_days = true; s++; continue; }
        if (fields == 3) return false;
        field[fields++] = v;
        if (s < end && *s == ':') { s++; continue; }
        break;
    }
    if (s < end && *s == '.') {
        s++;
        if (s == end) return false;
        for (; s < end && *s >= '0' && *s <= '9'; s++, scale /= 10) frac += (uint64_t)(*s - '0') * scale;
    }
    if (s != end || fields < 2) return false;
    uint64_t secs = days * 86400 + (fields == 3 ? field[0] * 3600 + field[1] * 60 + field[2] : field[0] * 60 + field[1]);
    *ns = secs * 1000000000ull + frac;
    return true;
}

static bool parse_ps_line(const char *s, const char *end, uint32_t *pid, uint64_t *rss_kb, uint64_t *cpu_ns) {
    uint64_t v[2];
    for (int i = 0; i < 2; i++) {
        while (s < end && *s == ' ') s++;
        const char *from = s;
        for (v[i] = 0; s < end && *s >= '0' && *s <= '9'; s++) v[i] = v[i] * 10 + (uint64_t)(*s - '0');
        if (s == from || s == end || *s != ' ') return false;
    }
    while (s < end && *s == ' ') s++;
    while (end > s && end[-1] == ' ') end--;
    if (v[0] > UINT32_MAX || !parse_ps_time(s, end, cpu_ns)) return false;
    *pid = (uint32_t)v[0];
    *rss_kb = v[1];
    return true;
}

// Runs argv[0] with a clean environment and collects stdout into *buf. Never blocks past deadline_ns (plus the
// reaping of a killed child). Returns the byte count, or -1 unless the child finished cleanly in time.
static ssize_t capture(char *const argv[], uint64_t deadline_ns, char **buf, size_t *cap) {
    int fds[2];
    if (pipe(fds) != 0) return -1;
    fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    fcntl(fds[1], F_SETFD, FD_CLOEXEC);
    fcntl(fds[0], F_SETFL, O_NONBLOCK);

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attr);
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&actions, fds[1], 1);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    posix_spawnattr_setsigmask(&attr, &none);
    posix_spawnattr_setsigdefault(&attr, &all);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    char *const env[] = {"LC_ALL=C", NULL};
    pid_t child = 0;
    int err = posix_spawn(&child, argv[0], &actions, &attr, argv, env);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    close(fds[1]);
    if (err != 0) { close(fds[0]); return -1; }

    uint64_t end = now_ns() + deadline_ns;
    size_t used = 0;
    bool eof = false;
    for (;;) {
        uint64_t t = now_ns();
        if (t >= end) break;
        struct pollfd p = {fds[0], POLLIN, 0};
        int ready = poll(&p, 1, (int)((end - t) / 1000000) + 1);
        if (ready < 0 && errno != EINTR) break;
        if (ready <= 0) continue;
        if (*cap - used < 4096) {
            size_t next = *cap ? *cap * 2 : 65536;
            char *grown = next <= (16u << 20) ? realloc(*buf, next) : NULL;
            if (!grown) break;
            *buf = grown;
            *cap = next;
        }
        ssize_t n = read(fds[0], *buf + used, *cap - used);
        if (n > 0) used += (size_t)n;
        else if (n == 0) { eof = true; break; }
        else if (errno != EAGAIN && errno != EINTR) break;
    }
    close(fds[0]);

    int status = 0;
    pid_t got;
    for (;;) {
        got = waitpid(child, &status, WNOHANG);
        if (got != 0 && !(got < 0 && errno == EINTR)) break;
        if (!eof || now_ns() >= end) {
            kill(child, SIGKILL); // our own child, not yet reaped, so the pid cannot have been reused
            while ((got = waitpid(child, &status, 0)) < 0 && errno == EINTR) {}
            return -1;
        }
        usleep(500);
    }
    return got == child && eof && WIFEXITED(status) && WEXITSTATUS(status) == 0 ? (ssize_t)used : -1;
}

static int by_pid(const void *key, const void *item) {
    uint32_t a = *(const uint32_t *)key, b = ((const entry *)item)->pid;
    return a < b ? -1 : a > b;
}

static uint64_t ps_last_ns;

// entries must be sorted by pid.
static void refresh_coarse(entry *entries, size_t count) {
    static char *buf;
    static size_t cap;
    uint64_t at = now_ns();
    if (ps_last_ns && at - ps_last_ns < PS_EVERY_NS) return;
    ps_last_ns = at;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t wall_us = (uint64_t)tv.tv_sec * 1000000 + (uint64_t)tv.tv_usec;
    char *const argv[] = {"/bin/ps", "-axo", "pid=,rss=,time=", NULL};
    ssize_t n = capture(argv, PS_DEADLINE_NS, &buf, &cap);
    if (n <= 0) return;
    for (const char *s = buf, *end = buf + n, *nl; s < end && (nl = memchr(s, '\n', (size_t)(end - s))); s = nl + 1) {
        uint32_t pid;
        uint64_t rss, ns;
        if (!parse_ps_line(s, nl, &pid, &rss, &ns)) continue;
        entry *e = bsearch(&pid, entries, count, sizeof *entries, by_pid);
        if (!e || e->start_us >= wall_us) continue;
        e->coarse_ns = ns;
        e->coarse_mem = rss * 1024;
        e->coarse_at = at;
    }
}

static uint64_t net_last_ns, net_read_ns;

// "name.pid,in,out," where the name may hold anything, dots and commas included. Reads from the right.
static bool parse_net_line(const char *s, const char *end, uint32_t *pid, uint64_t *in, uint64_t *out) {
    uint64_t v[3];
    if (end > s && end[-1] == ',') end--;
    for (int i = 2; i >= 0; i--) {
        const char *to = end;
        while (end > s && end[-1] >= '0' && end[-1] <= '9') end--;
        if (end == to || to - end > 19 || end == s || end[-1] != (i == 0 ? '.' : ',')) return false;
        v[i] = 0;
        for (const char *c = end; c < to; c++) v[i] = v[i] * 10 + (uint64_t)(*c - '0');
        end--;
    }
    if (v[0] > INT32_MAX) return false;
    *pid = (uint32_t)v[0];
    *in = v[1];
    *out = v[2];
    return true;
}

// nettop reports the connections that are open now, so a process's figure drops when one closes.
// Only growth is added up. What the first look finds was sent before Nabz was watching.
static uint64_t grown_by(uint64_t now, uint64_t was) { return now > was ? now - was : 0; }

// entries must be sorted by pid. Totals only: never addresses or host names (-n also keeps it off DNS).
static void refresh_net(entry *entries, size_t count, uint64_t every_ns) {
    static char *buf;
    static size_t cap;
    uint64_t at = now_ns();
    if (net_last_ns && at - net_last_ns < every_ns) return;
    net_last_ns = at;
    char *const argv[] = {"/usr/bin/nettop", "-P", "-L", "1", "-x", "-n", "-t", "external", "-J", "bytes_in,bytes_out", NULL};
    ssize_t n = capture(argv, NET_DEADLINE_NS, &buf, &cap);
    if (n <= 0) return;
    bool first = net_read_ns == 0;
    for (size_t i = 0; i < count; i++) entries[i].net_seen = false;
    for (const char *s = buf, *end = buf + n, *nl; s < end && (nl = memchr(s, '\n', (size_t)(end - s))); s = nl + 1) {
        uint32_t pid;
        uint64_t in, out;
        if (!parse_net_line(s, nl, &pid, &in, &out)) continue;
        entry *e = bsearch(&pid, entries, count, sizeof *entries, by_pid);
        if (!e) continue;
        if (!first) { e->net_in += grown_by(in, e->net_was_in); e->net_out += grown_by(out, e->net_was_out); }
        e->net_was_in = in;
        e->net_was_out = out;
        e->net_seen = true;
    }
    for (size_t i = 0; i < count; i++)
        if (!entries[i].net_seen) entries[i].net_was_in = entries[i].net_was_out = 0;
    net_read_ns = at;
}

// ---- listening ports -----------------------------------------------------------------------------

// Adds a port to the sorted set of those seen. any: bound to all interfaces.
typedef struct { uint16_t port[256]; bool any[256]; size_t count; } port_set;

static void add_port(port_set *s, uint16_t port, bool any) {
    size_t i = 0;
    while (i < s->count && s->port[i] < port) i++;
    if (i < s->count && s->port[i] == port) { s->any[i] |= any; return; } // IPv4 and IPv6 are one port
    if (s->count == 256) return;
    memmove(s->port + i + 1, s->port + i, (s->count - i) * sizeof *s->port);
    memmove(s->any + i + 1, s->any + i, (s->count - i) * sizeof *s->any);
    s->port[i] = port;
    s->any[i] = any;
    s->count++;
}

static void listening(entry *e) {
    static struct proc_fdinfo *fds; // sampling thread only
    static int cap;                 // bytes
    int got;
    for (;;) {
        got = fds ? proc_pidinfo((int)e->pid, PROC_PIDLISTFDS, 0, fds, cap) : 0;
        if (fds && got < cap) break; // a full buffer may have left some out
        int next = cap ? cap * 2 : 64 * 1024;
        struct proc_fdinfo *grown = next <= (8 << 20) ? realloc(fds, (size_t)next) : NULL;
        if (!grown) break;
        fds = grown;
        cap = next;
    }
    port_set set;
    set.count = 0;
    for (int i = 0; fds && i < got / (int)sizeof *fds; i++) {
        struct socket_fdinfo s;
        if (fds[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        if (proc_pidfdinfo((int)e->pid, fds[i].proc_fd, PROC_PIDFDSOCKETINFO, &s, sizeof s) != sizeof s) continue;
        if (s.psi.soi_kind != SOCKINFO_TCP || s.psi.soi_proto.pri_tcp.tcpsi_state != TSI_S_LISTEN) continue;
        const struct in_sockinfo *in = &s.psi.soi_proto.pri_tcp.tcpsi_ini;
        static const struct in6_addr zero;
        bool any = in->insi_vflag & INI_IPV6 ? !memcmp(&in->insi_laddr.ina_6, &zero, sizeof zero)
                                             : in->insi_laddr.ina_46.i46a_addr4.s_addr == 0;
        add_port(&set, ntohs((uint16_t)in->insi_lport), any);
    }
    e->port_count = (uint32_t)set.count;
    e->ports_any = 0;
    memset(e->ports, 0, sizeof e->ports);
    for (size_t i = 0; i < set.count && i < 8; i++) {
        e->ports[i] = set.port[i];
        e->ports_any |= (uint32_t)set.any[i] << i;
    }
}

// Opening a port or changing folder takes CPU time, so a process that used none since the last look is
// as it was. That spares most of them.
static void look(entry *e, uint64_t at, uint64_t cpu_ns) {
    if (at < e->look_at + (e->looked ? look_every_ns : 0) || (e->looked && cpu_ns == e->looked_cpu)) return;
    e->looked = true;
    e->looked_cpu = cpu_ns;
    e->look_at = at;
    listening(e);
    if (e->runtime) relabel(e);
}

// ---- keeps awake ---------------------------------------------------------------------------------

typedef void (*awake_fn)(void *ctx, uint32_t holder, uint32_t held_for, CFDictionaryRef assertion);

static uint32_t pid_in(CFDictionaryRef d, CFStringRef key) {
    CFTypeRef v = CFDictionaryGetValue(d, key);
    int32_t n = 0;
    return v && CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue(v, kCFNumberSInt32Type, &n) && n > 0 ? (uint32_t)n : 0;
}

// Whether this assertion, held by another than Nabz, is why the Mac or its screen stays awake.
static bool counts_as_awake(CFDictionaryRef a, double now) {
    CFTypeRef type = CFDictionaryGetValue(a, CFSTR("AssertionTrueType")), level = CFDictionaryGetValue(a, kIOPMAssertionLevelKey),
              since = CFDictionaryGetValue(a, CFSTR("AssertStartWhen"));
    if (!type) type = CFDictionaryGetValue(a, kIOPMAssertionTypeKey);
    // UserIsActive, background and maintenance types are not on this list.
    if (!type || !(CFEqual(type, kIOPMAssertPreventUserIdleSystemSleep) || CFEqual(type, kIOPMAssertPreventUserIdleDisplaySleep)
                   || CFEqual(type, CFSTR("PreventSystemSleep")) || CFEqual(type, kIOPMAssertionTypeNoIdleSleep)
                   || CFEqual(type, kIOPMAssertionTypeNoDisplaySleep))) return false;
    int on = 1;
    if (level && CFGetTypeID(level) == CFNumberGetTypeID()) CFNumberGetValue(level, kCFNumberIntType, &on);
    return on && since && CFGetTypeID(since) == CFDateGetTypeID() && now - CFDateGetAbsoluteTime(since) >= awake_age_s;
}

// Calls found for each assertion that counts. held_for is 0 when the holder speaks for itself.
static bool awake_walk(awake_fn found, void *ctx) {
    CFDictionaryRef all = NULL;
    if (IOPMCopyAssertionsByProcess(&all) != kIOReturnSuccess) return false;
    if (!all) return true; // none at all
    CFIndex count = CFDictionaryGetCount(all);
    const void **keys = malloc((size_t)count * 2 * sizeof *keys), **lists = keys ? keys + count : NULL;
    if (keys) CFDictionaryGetKeysAndValues(all, keys, lists);
    double now = CFAbsoluteTimeGetCurrent();
    uint32_t self = (uint32_t)getpid();
    for (CFIndex i = 0; keys && i < count; i++) {
        int32_t holder = 0;
        if (CFGetTypeID(keys[i]) != CFNumberGetTypeID() || !CFNumberGetValue(keys[i], kCFNumberSInt32Type, &holder)) continue;
        if (CFGetTypeID(lists[i]) != CFArrayGetTypeID() || holder <= 0 || (uint32_t)holder == self) continue;
        for (CFIndex k = 0; k < CFArrayGetCount(lists[i]); k++) {
            CFDictionaryRef a = CFArrayGetValueAtIndex(lists[i], k);
            if (CFGetTypeID(a) != CFDictionaryGetTypeID() || !counts_as_awake(a, now)) continue;
            uint32_t held_for = pid_in(a, CFSTR("AssertionOnBehalfOfPID"));
            if (held_for == (uint32_t)holder) held_for = 0;
            if (held_for == self) continue;
            // powerd holds "prevent sleep while display is on" all day; only what it holds for another says anything.
            CFTypeRef name = CFDictionaryGetValue(a, CFSTR("Process Name"));
            if (!held_for && name && CFEqual(name, CFSTR("powerd"))) continue;
            found(ctx, (uint32_t)holder, held_for, a);
        }
    }
    free(keys);
    CFRelease(all);
    return true;
}

typedef struct { uint32_t pid[128], holder[128]; size_t count; } awake_list;

static void note_awake(void *ctx, uint32_t holder, uint32_t held_for, CFDictionaryRef a) {
    (void)a;
    awake_list *l = ctx;
    if (l->count == 128) return;
    l->pid[l->count] = held_for ? held_for : holder;
    l->holder[l->count++] = holder;
}

// procs must be sorted by pid.
static void mark_awake(nabz_proc *procs, size_t count) {
    static awake_list list; // sampling thread only
    static uint64_t asked_ns;
    uint64_t at = now_ns();
    if (!asked_ns || at - asked_ns >= awake_every_ns) {
        asked_ns = at;
        list.count = 0;
        awake_walk(note_awake, &list);
    }
    for (size_t i = 0; i < list.count; i++) {
        uint32_t want[2] = {list.pid[i], list.holder[i]};
        for (int k = 0; k < 2; k++) { // the one it is held for, else, if that is gone, the holder
            size_t lo = 0, hi = count;
            while (lo < hi) { size_t mid = (lo + hi) / 2; if (procs[mid].pid < want[k]) lo = mid + 1; else hi = mid; }
            if (lo < count && procs[lo].pid == want[k]) { procs[lo].flags |= NABZ_AWAKE; break; }
        }
    }
}

// ---- processes -----------------------------------------------------------------------------------

typedef struct { uint32_t pid, index; } order;

static int order_cmp(const void *a, const void *b) {
    uint32_t x = ((const order *)a)->pid, y = ((const order *)b)->pid;
    return x < y ? -1 : x > y;
}

static uint64_t start_of(const struct kinfo_proc *k) {
    return (uint64_t)k->kp_proc.p_starttime.tv_sec * 1000000 + (uint64_t)k->kp_proc.p_starttime.tv_usec;
}

// The whole process table, in a buffer kept between calls. Returns the count, or -1.
static ssize_t process_table(const struct kinfo_proc **out) {
    static struct kinfo_proc *buf;
    static size_t cap; // bytes
    int mib[3] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    for (int attempt = 0; attempt < 8; attempt++) {
        if (buf) {
            size_t n = cap;
            if (sysctl(mib, 3, buf, &n, NULL, 0) == 0) { *out = buf; return (ssize_t)(n / sizeof *buf); }
            if (errno != ENOMEM) return -1;
        }
        size_t need = 0;
        if (sysctl(mib, 3, NULL, &need, NULL, 0) != 0) return -1;
        need += need / 4 + 64 * sizeof *buf;
        if (need < cap * 2) need = cap * 2;
        struct kinfo_proc *grown = realloc(buf, need);
        if (!grown) return -1;
        buf = grown;
        cap = need;
    }
    return -1;
}

static int32_t sample_processes(nabz_proc *procs, size_t proc_cap, uint32_t slow) {
    static entry *tables[2];
    static order *sorted;
    static size_t table_cap, previous;
    static int current;
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);

    const struct kinfo_proc *table;
    ssize_t got = process_table(&table);
    if (got < 0) return -1;
    size_t count = (size_t)got;
    if (count > table_cap) {
        size_t next = count + count / 2 + 256;
        for (int i = 0; i < 2; i++) {
            entry *grown = realloc(tables[i], next * sizeof *grown);
            if (!grown) return -1;
            tables[i] = grown;
        }
        order *grown = realloc(sorted, next * sizeof *grown);
        if (!grown) return -1;
        sorted = grown;
        table_cap = next;
    }
    for (size_t i = 0; i < count; i++) sorted[i] = (order){(uint32_t)table[i].kp_proc.p_pid, (uint32_t)i};
    qsort(sorted, count, sizeof *sorted, order_cmp);

    // Merge with the previous sample (also sorted by pid): the dead simply do not get carried over.
    const entry *old = tables[current];
    entry *entries = tables[current ^ 1];
    size_t j = 0;
    for (size_t i = 0; i < count; i++) {
        const struct kinfo_proc *k = &table[sorted[i].index];
        entry *e = &entries[i];
        uint32_t pid = sorted[i].pid;
        uint64_t start = start_of(k);
        while (j < previous && old[j].pid < pid) j++;
        bool same = j < previous && old[j].pid == pid && old[j].start_us == start;
        if (same && strncmp(old[j].comm, k->kp_proc.p_comm, MAXCOMLEN) == 0) { *e = old[j]; continue; }
        *e = (entry){.pid = pid, .start_us = start};
        struct timeval now;
        gettimeofday(&now, NULL);
        if (start + look_new_ns / 1000 > (uint64_t)now.tv_sec * 1000000 + (uint64_t)now.tv_usec) e->look_at = now_ns() + look_new_ns;
        memcpy(e->comm, k->kp_proc.p_comm, MAXCOMLEN);
        if (same) { e->coarse_ns = old[j].coarse_ns; e->coarse_mem = old[j].coarse_mem; e->coarse_at = old[j].coarse_at;
            e->net_in = old[j].net_in; e->net_out = old[j].net_out; e->net_was_in = old[j].net_was_in; e->net_was_out = old[j].net_was_out;
        } // exec
        identify(e, k->kp_eproc.e_ucred.cr_uid);
    }
    current ^= 1;
    previous = count;

    size_t written = count < proc_cap ? count : proc_cap;
    uid_t self = getuid();
    bool unmeasured = false;
    for (size_t i = 0; i < written; i++) {
        const struct kinfo_proc *k = &table[sorted[i].index];
        entry *e = &entries[i];
        nabz_proc *p = &procs[i];
        *p = (nabz_proc){.pid = e->pid, .ppid = (uint32_t)k->kp_eproc.e_ppid, .resp = e->resp,
                          .uid = k->kp_eproc.e_ucred.cr_uid, .start_us = e->start_us,
                          .flags = e->flags, .role = e->role, .name_len = e->name_len};
        memcpy(p->name, e->name, e->name_len);
        if (k->kp_proc.p_stat == SZOMB) { p->flags |= NABZ_ZOMBIE; continue; }
        struct rusage_info_v6 r;
        uint64_t at = now_ns();
        if (proc_pid_rusage((int)e->pid, RUSAGE_INFO_V6, (rusage_info_t *)&r) != 0) { unmeasured = true; continue; }
        p->flags |= NABZ_MEASURED;
        p->cpu_ns = ticks_to_ns(r.ri_user_time + r.ri_system_time, tb.numer, tb.denom);
        p->cpu_at_ns = at;
        p->mem = r.ri_phys_footprint;
        p->flags |= NABZ_DISK;
        p->disk_read = r.ri_diskio_bytesread;
        p->disk_write = r.ri_diskio_byteswritten;
        p->energy_nj = r.ri_energy_nj;
        p->wakeups = r.ri_interrupt_wkups; // ri_pkg_idle_wkups counts some of these a second time
        if (p->uid == self) {
            look(e, at, p->cpu_ns);
            p->port_count = e->port_count;
            p->ports_any = e->ports_any;
            memcpy(p->ports, e->ports, sizeof p->ports);
            p->label_len = e->label_len;
            memcpy(p->label, e->label, e->label_len);
        }
        struct proc_taskinfo ti;
        if (proc_pidinfo((int)e->pid, PROC_PIDTASKINFO, 0, &ti, sizeof ti) == sizeof ti)
            p->threads = (uint32_t)ti.pti_threadnum;
    }

    if (slow && unmeasured) refresh_coarse(entries, count);
    if (slow) refresh_net(entries, count, slow > 1 ? NET_EVERY_NS : NET_IDLE_NS);
    for (size_t i = 0; i < written; i++) {
        nabz_proc *p = &procs[i];
        const entry *e = &entries[i];
        if (net_read_ns) { p->flags |= NABZ_NET; p->net_in = e->net_in; p->net_out = e->net_out; }
        if ((p->flags & (NABZ_MEASURED | NABZ_ZOMBIE)) || !e->coarse_at) continue;
        p->flags |= NABZ_MEASURED | NABZ_COARSE;
        p->cpu_ns = e->coarse_ns;
        p->cpu_at_ns = e->coarse_at;
        p->mem = e->coarse_mem;
    }
    mark_awake(procs, written);
    return (int32_t)written;
}

// ---- cores ---------------------------------------------------------------------------------------

typedef struct { uint32_t level; uint8_t kind[12]; } core_map;

// cluster-type letters, fastest first. M1-M4 use P/E; M5 Pro has P ("Super") and M ("Performance").
static int cluster_rank(char type) {
    const char *order_ = "SPME", *p = type ? strchr(order_, type) : NULL;
    return p ? (int)(p - order_) : -1;
}

// type[i] is the cluster-type of logical cpu i. hw.perflevel0 is the fastest level, so the cluster types present,
// taken fastest first, are the levels in order. Every count must agree, or nothing is labelled.
static bool map_levels(const char *type, size_t ncpu, const uint32_t *level_cpus, uint32_t nlevels, uint32_t *level) {
    size_t of_rank[4] = {0};
    for (size_t i = 0; i < ncpu; i++) {
        int r = cluster_rank(type[i]);
        if (r < 0) return false;
        of_rank[r]++;
    }
    uint32_t level_of_rank[4] = {0}, next = 0;
    for (int r = 0; r < 4; r++) {
        if (!of_rank[r]) continue;
        if (next >= nlevels || of_rank[r] != level_cpus[next]) return false;
        level_of_rank[r] = next++;
    }
    if (next != nlevels) return false;
    for (size_t i = 0; i < ncpu; i++) level[i] = level_of_rank[cluster_rank(type[i])];
    return true;
}

static bool property_u32(io_registry_entry_t node, CFStringRef key, uint32_t *out) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(node, key, NULL, 0);
    bool ok = false;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) ok = CFNumberGetValue(v, kCFNumberSInt32Type, out);
    else if (v && CFGetTypeID(v) == CFDataGetTypeID() && CFDataGetLength(v) >= 4) {
        memcpy(out, CFDataGetBytePtr(v), 4);
        ok = true;
    }
    if (v) CFRelease(v);
    return ok;
}

static char property_letter(io_registry_entry_t node, CFStringRef key) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(node, key, NULL, 0);
    char c = 0;
    if (v && CFGetTypeID(v) == CFDataGetTypeID() && CFDataGetLength(v) >= 1) c = (char)CFDataGetBytePtr(v)[0];
    if (v) CFRelease(v);
    return c;
}

static void build_core_map(core_map *map, size_t ncpu) {
    memset(map, 0, MAX_CPUS * sizeof *map);
    uint32_t nlevels = 0, level_cpus[4] = {0}, level[MAX_CPUS];
    size_t n = sizeof nlevels;
    if (sysctlbyname("hw.nperflevels", &nlevels, &n, NULL, 0) != 0 || nlevels < 2 || nlevels > 4 || ncpu > MAX_CPUS) return;
    for (uint32_t l = 0; l < nlevels; l++) {
        char key[64];
        snprintf(key, sizeof key, "hw.perflevel%u.logicalcpu", l);
        n = sizeof level_cpus[l];
        if (sysctlbyname(key, &level_cpus[l], &n, NULL, 0) != 0) return;
    }
    char type[MAX_CPUS] = {0};
    io_registry_entry_t cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus");
    if (!cpus) return;
    io_iterator_t it = 0;
    if (IORegistryEntryGetChildIterator(cpus, "IODeviceTree", &it) == KERN_SUCCESS) {
        for (io_registry_entry_t node; (node = IOIteratorNext(it)); IOObjectRelease(node)) {
            uint32_t id;
            if (property_u32(node, CFSTR("logical-cpu-id"), &id) && id < ncpu)
                type[id] = property_letter(node, CFSTR("cluster-type"));
        }
        IOObjectRelease(it);
    }
    IOObjectRelease(cpus);
    if (!map_levels(type, ncpu, level_cpus, nlevels, level)) return; // also catches a cpu nobody described
    for (size_t i = 0; i < ncpu; i++) {
        map[i].level = level[i];
        char key[64], name[64] = "";
        snprintf(key, sizeof key, "hw.perflevel%u.name", level[i]);
        n = sizeof name - 1;
        if (sysctlbyname(key, name, &n, NULL, 0) == 0) strncpy((char *)map[i].kind, name, sizeof map[i].kind - 1);
    }
}

// Adds what a wrapping 32-bit counter advanced by since the last reading. Starting from zero, the first call adds cur.
static void widen(uint64_t *sum, uint32_t *previous, uint32_t cur) {
    *sum += (uint32_t)(cur - *previous);
    *previous = cur;
}

static mach_port_t host_port(void) {
    static mach_port_t host; // each mach_host_self() call adds a port reference, so ask once
    if (!host) host = mach_host_self();
    return host;
}

static uint32_t sample_cores(nabz_core *cores, size_t cap) {
    static core_map map[MAX_CPUS];
    static size_t mapped;
    static uint32_t previous[MAX_CPUS][CPU_STATE_MAX];
    static uint64_t sum[MAX_CPUS][CPU_STATE_MAX];
    natural_t ncpu = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t len = 0;
    if (host_processor_info(host_port(), PROCESSOR_CPU_LOAD_INFO, &ncpu, &info, &len) != KERN_SUCCESS) return 0;
    size_t n = ncpu < MAX_CPUS ? ncpu : MAX_CPUS;
    if (mapped != n) { build_core_map(map, n); mapped = n; }
    const processor_cpu_load_info_data_t *load = (const processor_cpu_load_info_data_t *)info;
    if (n > cap) n = cap;
    for (size_t i = 0; i < n; i++) {
        for (int s = 0; s < CPU_STATE_MAX; s++) widen(&sum[i][s], &previous[i][s], load[i].cpu_ticks[s]);
        uint64_t busy = sum[i][CPU_STATE_USER] + sum[i][CPU_STATE_SYSTEM] + sum[i][CPU_STATE_NICE];
        cores[i] = (nabz_core){.busy = busy, .total = busy + sum[i][CPU_STATE_IDLE], .level = map[i].level};
        memcpy(cores[i].kind, map[i].kind, sizeof cores[i].kind);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, len * sizeof(integer_t));
    return (uint32_t)n;
}

// ---- system --------------------------------------------------------------------------------------

static uint64_t minus(uint64_t a, uint64_t b) { return a > b ? a - b : 0; }

static bool sample_memory(nabz_system *sys) {
    size_t n = sizeof sys->mem_total;
    if (sysctlbyname("hw.memsize", &sys->mem_total, &n, NULL, 0) != 0) return false;
    vm_statistics64_data_t vm;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(host_port(), HOST_VM_INFO64, (host_info64_t)&vm, &count) != KERN_SUCCESS) return false;
    uint64_t page = vm_kernel_page_size;
    sys->mem_app = minus(vm.internal_page_count, vm.purgeable_count) * page;
    sys->mem_wired = (uint64_t)vm.wire_count * page;
    sys->mem_compressed = (uint64_t)vm.compressor_page_count * page;
    sys->mem_cached = ((uint64_t)vm.external_page_count + vm.purgeable_count) * page;
    sys->mem_free = minus(sys->mem_total, sys->mem_app + sys->mem_wired + sys->mem_compressed + sys->mem_cached);
    return true;
}

// Adds up counters that come and go (drives, network ports). A newcomer only sets its starting point.
typedef struct { uint64_t id, in, out; bool seen; } counter;
typedef struct { counter all[64]; size_t count; uint64_t in, out; } counters;

static void count_up(counters *c, uint64_t id, uint64_t in, uint64_t out, bool narrow) {
    counter *slot = NULL;
    for (size_t i = 0; i < c->count; i++) if (c->all[i].id == id) slot = &c->all[i];
    if (!slot) {
        if (c->count == sizeof c->all / sizeof *c->all) return;
        slot = &c->all[c->count++];
        *slot = (counter){.id = id, .in = in, .out = out};
    }
    uint64_t before[2] = {slot->in, slot->out}, now[2] = {in, out}, add[2];
    for (int i = 0; i < 2; i++) {
        add[i] = grown_by(now[i], before[i]);
        // macOS may cut network counters to 32 bits. A small step past the end is a wrap; anything else is a reset.
        if (narrow && now[i] < before[i] && before[i] <= UINT32_MAX) {
            uint64_t wrapped = now[i] + (1ull << 32) - before[i];
            if (wrapped < (1ull << 31)) add[i] = wrapped;
        }
    }
    c->in += add[0];
    c->out += add[1];
    slot->in = in;
    slot->out = out;
    slot->seen = true;
}

static void forget_gone(counters *c) {
    size_t kept = 0;
    for (size_t i = 0; i < c->count; i++)
        if (c->all[i].seen) { c->all[kept] = c->all[i]; c->all[kept++].seen = false; }
    c->count = kept;
}

static void sample_ports(nabz_system *sys) {
    static counters ports;
    static char *buf;
    static size_t cap;
    int mib[6] = {CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0};
    size_t n = cap;
    if (!buf || sysctl(mib, 6, buf, &n, NULL, 0) != 0) {
        if (sysctl(mib, 6, NULL, &n, NULL, 0) != 0) return;
        char *grown = realloc(buf, n + 4096);
        if (!grown) return;
        buf = grown;
        n = cap = n + 4096;
        if (sysctl(mib, 6, buf, &n, NULL, 0) != 0) return;
    }
    for (size_t at = 0; at + sizeof(struct if_msghdr) <= n;) {
        struct if_msghdr head;
        memcpy(&head, buf + at, sizeof head);
        if (head.ifm_msglen == 0) break;
        if (head.ifm_type == RTM_IFINFO2 && at + sizeof(struct if_msghdr2) <= n) {
            struct if_msghdr2 m;
            memcpy(&m, buf + at, sizeof m);
            // The name follows the message, which saves asking the kernel for each one.
            struct sockaddr_dl dl = {0};
            size_t room = head.ifm_msglen > sizeof m ? head.ifm_msglen - sizeof m : 0;
            if (at + sizeof m + room > n) break;
            memcpy(&dl, buf + at + sizeof m, room < sizeof dl ? room : sizeof dl);
            char name[IF_NAMESIZE] = "";
            if (dl.sdl_family == AF_LINK && dl.sdl_nlen <= sizeof dl.sdl_data) memcpy(name, dl.sdl_data, dl.sdl_nlen < sizeof name ? dl.sdl_nlen : sizeof name - 1);
            // en: Wi-Fi, Ethernet, tethering. pdp_ip: cellular. Everything else runs on top of these or stays inside.
            if (!strncmp(name, "en", 2) || !strncmp(name, "pdp_ip", 6))
                count_up(&ports, m.ifm_index, m.ifm_data.ifi_ibytes, m.ifm_data.ifi_obytes, true);
        }
        at += head.ifm_msglen;
    }
    forget_gone(&ports);
    sys->net_in = ports.in;
    sys->net_out = ports.out;
}

static bool is_virtual(io_registry_entry_t driver) {
    CFTypeRef found = IORegistryEntrySearchCFProperty(driver, kIOServicePlane, CFSTR("Protocol Characteristics"), kCFAllocatorDefault,
                                                      kIORegistryIterateRecursively | kIORegistryIterateParents);
    bool yes = false;
    if (found && CFGetTypeID(found) == CFDictionaryGetTypeID()) {
        CFTypeRef kind = CFDictionaryGetValue(found, CFSTR("Physical Interconnect"));
        yes = kind && CFEqual(kind, CFSTR("Virtual Interface"));
    }
    if (found) CFRelease(found);
    return yes;
}

static uint64_t number_in(CFDictionaryRef d, CFStringRef key) {
    CFTypeRef v = CFDictionaryGetValue(d, key);
    int64_t n = 0;
    return v && CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue(v, kCFNumberSInt64Type, &n) && n > 0 ? (uint64_t)n : 0;
}

static void sample_drives(nabz_system *sys) {
    static counters drives;
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &it) != KERN_SUCCESS) return;
    for (io_registry_entry_t node; (node = IOIteratorNext(it)); IOObjectRelease(node)) {
        uint64_t id = 0;
        if (is_virtual(node) || IORegistryEntryGetRegistryEntryID(node, &id) != KERN_SUCCESS) continue;
        CFTypeRef stats = IORegistryEntryCreateCFProperty(node, CFSTR("Statistics"), kCFAllocatorDefault, 0);
        if (stats && CFGetTypeID(stats) == CFDictionaryGetTypeID())
            count_up(&drives, id, number_in(stats, CFSTR("Bytes (Read)")), number_in(stats, CFSTR("Bytes (Write)")), false);
        if (stats) CFRelease(stats);
    }
    IOObjectRelease(it);
    forget_gone(&drives);
    sys->disk_read = drives.in;
    sys->disk_write = drives.out;
}

// Signed values arrive as unsigned in the registry, so read the bits and let the sign fall out.
static int64_t signed_property(io_registry_entry_t node, CFStringRef key) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(node, key, kCFAllocatorDefault, 0);
    int64_t n = 0;
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberSInt64Type, &n);
    if (v) CFRelease(v);
    return n;
}

static void sample_battery(nabz_system *sys) {
    sys->minutes = -1;
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    CFArrayRef list = info ? IOPSCopyPowerSourcesList(info) : NULL;
    for (CFIndex i = 0; list && i < CFArrayGetCount(list); i++) {
        CFDictionaryRef d = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
        CFTypeRef type = d ? CFDictionaryGetValue(d, CFSTR(kIOPSTypeKey)) : NULL;
        if (!type || !CFEqual(type, CFSTR(kIOPSInternalBatteryType))) continue; // a UPS is not the Mac's battery
        CFTypeRef state = CFDictionaryGetValue(d, CFSTR(kIOPSPowerSourceStateKey));
        bool charging = CFDictionaryGetValue(d, CFSTR(kIOPSIsChargingKey)) == kCFBooleanTrue;
        bool plugged = state && CFEqual(state, CFSTR(kIOPSACPowerValue));
        sys->battery = !plugged ? 1 : charging ? 3 : 2;
        uint64_t max = number_in(d, CFSTR(kIOPSMaxCapacityKey));
        sys->charge = max ? (uint32_t)(number_in(d, CFSTR(kIOPSCurrentCapacityKey)) * 100 / max) : 0;
        if (sys->charge > 100) sys->charge = 100;
        uint64_t left = number_in(d, charging ? CFSTR(kIOPSTimeToFullChargeKey) : CFSTR(kIOPSTimeToEmptyKey));
        if (sys->battery != 2 && left > 0 && left < 6000) sys->minutes = (int32_t)left;
        break;
    }
    if (list) CFRelease(list);
    if (info) CFRelease(info);
    if (!sys->battery) return;
    static io_service_t node;
    if (!node) node = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"));
    if (!node) return;
    double milliwatts = (double)signed_property(node, CFSTR("Voltage")) * (double)signed_property(node, CFSTR("InstantAmperage")) / 1000.0;
    if (milliwatts > -500000 && milliwatts < 500000) sys->watts = (float)(-milliwatts / 1000.0);
    int64_t cycles = signed_property(node, CFSTR("CycleCount"));
    if (cycles > 0 && cycles < 100000) sys->cycles = (uint32_t)cycles;
}

// Finder counts space macOS would clear on demand as free. Asking for that is slow, so it is asked once a minute.
static void sample_space(nabz_system *sys) {
    static uint64_t asked_ns, free_bytes, total_bytes;
    if (!asked_ns || sys->at_ns - asked_ns > 60000000000ull) {
        asked_ns = sys->at_ns;
        struct statfs fs;
        const char *path = "/System/Volumes/Data";
        if (statfs(path, &fs) != 0) { path = "/"; if (statfs(path, &fs) != 0) return; }
        free_bytes = (uint64_t)fs.f_bavail * fs.f_bsize;
        total_bytes = (uint64_t)fs.f_blocks * fs.f_bsize;
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(kCFAllocatorDefault, (const uint8_t *)path, (CFIndex)strlen(path), true);
        CFTypeRef v = NULL;
        int64_t n = 0;
        if (url && CFURLCopyResourcePropertyForKey(url, kCFURLVolumeAvailableCapacityForImportantUsageKey, &v, NULL) && v) {
            if (CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue(v, kCFNumberSInt64Type, &n) && n > 0) free_bytes = (uint64_t)n;
            CFRelease(v);
        }
        if (url) CFRelease(url);
    }
    sys->disk_free = free_bytes;
    sys->disk_total = total_bytes;
}

int32_t nabz_sample(nabz_system *sys, nabz_core *cores, size_t core_cap, nabz_proc *procs, size_t proc_cap, uint32_t slow) {
    *sys = (nabz_system){.at_ns = now_ns()};
    if (!sample_memory(sys)) return -1;
    struct xsw_usage swap;
    size_t n = sizeof swap;
    if (sysctlbyname("vm.swapusage", &swap, &n, NULL, 0) == 0) { sys->swap_used = swap.xsu_used; sys->swap_total = swap.xsu_total; }
    int level = 0;
    n = sizeof level;
    if (sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &n, NULL, 0) == 0 && level > 0) sys->pressure = (uint32_t)level;
    n = sizeof level;
    if (sysctlbyname("kern.memorystatus_level", &level, &n, NULL, 0) == 0 && level > 0 && level <= 100) sys->available = (uint32_t)level;
    sample_ports(sys);
    sample_drives(sys);
    sample_battery(sys);
    sample_space(sys);
    double load[3];
    if (getloadavg(load, 3) == 3) { sys->load1 = (float)load[0]; sys->load5 = (float)load[1]; sys->load15 = (float)load[2]; }
    sys->cores = sample_cores(cores, core_cap);
    int32_t count = sample_processes(procs, proc_cap, slow);
    sys->net_at_ns = net_read_ns;
    return count;
}

// ---- detail (any thread: locals only) ------------------------------------------------------------

static bool still_is(uint32_t pid, uint64_t start_us) {
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)pid};
    struct kinfo_proc k;
    size_t n = sizeof k;
    return sysctl(mib, 4, &k, &n, NULL, 0) == 0 && n == sizeof k && (uint32_t)k.kp_proc.p_pid == pid && start_of(&k) == start_us;
}

int32_t nabz_detail(uint32_t pid, uint64_t start_us, uint8_t *out, size_t cap) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (cap == 0 || pid == 0 || pid > INT32_MAX || !still_is(pid, start_us)) return 0;
    if (proc_pidpath((int)pid, path, sizeof path) <= 0) return 0;
    if (cap > INT32_MAX) cap = INT32_MAX;
    bool cut = false;
    size_t used = clean_append(out, 0, cap, path, strlen(path), &cut);
    if (used < cap) out[used++] = 0;

    size_t size = argmax();
    char *buf = cut ? NULL : malloc(size);
    if (buf) {
        size_t n = read_procargs((pid_t)pid, buf, size);
        argv_iter it;
        if (n && argv_open(buf, n, &it)) {
            const char *a;
            size_t len;
            for (bool first = true; !cut && argv_next(&it, &a, &len); first = false) {
                if (!first) {
                    if (used >= cap) break;
                    out[used++] = ' ';
                }
                used = clean_append(out, used, cap, a, len, &cut);
            }
        }
        if (n) memset_s(buf, size, 0, n); // it held the environment
        free(buf);
    }
    return still_is(pid, start_us) ? (int32_t)used : 0; // the pid may have been reused while we read
}

typedef struct { uint32_t pid; bool own; double since; CFStringRef name; } reason;

static void pick_reason(void *ctx, uint32_t holder, uint32_t held_for, CFDictionaryRef a) {
    reason *r = ctx;
    if (held_for != r->pid && holder != r->pid) return;
    if (held_for && held_for != r->pid) { // the holder answers only when the other one is gone
        int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)held_for};
        struct kinfo_proc k;
        size_t n = sizeof k;
        if (sysctl(mib, 4, &k, &n, NULL, 0) != 0 || n == sizeof k) return;
    }
    CFTypeRef name = CFDictionaryGetValue(a, kIOPMAssertionNameKey);
    if (!name || CFGetTypeID(name) != CFStringGetTypeID()) return;
    // Its own words before those held in its name, then the newest.
    bool own = !held_for;
    double since = CFDateGetAbsoluteTime(CFDictionaryGetValue(a, CFSTR("AssertStartWhen")));
    if (r->name && (r->own > own || (r->own == own && r->since >= since))) return;
    if (r->name) CFRelease(r->name);
    *r = (reason){r->pid, own, since, CFRetain(name)};
}

// Any thread: locals only.
int32_t nabz_awake_reason(uint32_t pid, uint8_t *out, size_t cap) {
    reason r = {.pid = pid};
    if (!pid || !cap || pid == (uint32_t)getpid() || !awake_walk(pick_reason, &r) || !r.name) return 0;
    UInt8 text[512];
    CFIndex len = 0; // stops at a whole character when the name is longer
    CFStringGetBytes(r.name, CFRangeMake(0, CFStringGetLength(r.name)), kCFStringEncodingUTF8, '?', false, text, sizeof text, &len);
    CFRelease(r.name);
    return (int32_t)clean_append(out, 0, cap < INT32_MAX ? cap : INT32_MAX, (const char *)text, (size_t)len, NULL);
}
