// Standalone test of sampler.c:
//   clang -std=c23 -Wall -Wextra -O2 native/sampler_test.c -framework IOKit -framework CoreFoundation -o sampler_test
// Optional: --cores (which cpu indices background and interactive threads land on), --dump (readings to compare
// with top and ps). It starts only its own children, which exit by themselves; it signals nothing. One of them
// holds a power assertion for a moment, and the test itself listens on two ports of this Mac.
#include "sampler.c" // first: sampler.c sets a feature macro, and the statics are under test

#include <assert.h>
#include <copyfile.h>
#include <mach-o/dyld.h>
#include <netinet/in.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>

#ifdef NDEBUG
#error "the tests are asserts"
#endif
#if defined(__has_feature)
#if __has_feature(address_sanitizer)
#define ASAN 1
#endif
#endif

#define CAP 8192
static nabz_proc procs[CAP];
static nabz_core cores[MAX_CPUS];
static nabz_system sys;

static int32_t sample(uint32_t slow) {
    int32_t n = nabz_sample(&sys, cores, MAX_CPUS, procs, CAP, slow);
    assert(n > 0);
    return n;
}

static const nabz_proc *find(int32_t n, uint32_t pid) {
    for (int32_t i = 0; i < n; i++)
        if (procs[i].pid == pid) return &procs[i];
    return NULL;
}

static bool contains(const uint8_t *hay, size_t n, const char *needle) { return memmem(hay, n, needle, strlen(needle)) != NULL; }

// ---- pure functions ------------------------------------------------------------------------------

static void test_time(void) {
    struct { const char *s; uint64_t ns; } good[] = {
        {"0:00.01", 10000000ull},          {"1:02.50", 62500000000ull},
        {"976:54.69", 58614690000000ull},  {"1:02:03", 3723000000000ull},
        {"2-03:04:05", 183845000000000ull}, {"0:00", 0},
    };
    const char *bad[] = {"", "5", "1:", ":1", "1:2.", "1:2:3:4", "1-2", "a:00", "1:00x", "-1:00", "1-2-03:04", "99999999999:00"};
    uint64_t ns;
    for (size_t i = 0; i < sizeof good / sizeof *good; i++) {
        assert(parse_ps_time(good[i].s, good[i].s + strlen(good[i].s), &ns));
        assert(ns == good[i].ns);
    }
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) assert(!parse_ps_time(bad[i], bad[i] + strlen(bad[i]), &ns));
    uint32_t pid;
    uint64_t rss;
    const char *line = "    1  24112  39:18.41 ";
    assert(parse_ps_line(line, line + strlen(line), &pid, &rss, &ns));
    assert(pid == 1 && rss == 24112 && ns == 2358410000000ull);
    for (size_t len = 0; len < 14; len++) assert(!parse_ps_line(line, line + len, &pid, &rss, &ns));
}

static void test_counters(void) {
    uint32_t pid;
    uint64_t in, out;
    const char *odd = "Some, App 2.0.417,6292,38657,";
    assert(parse_net_line(odd, odd + strlen(odd), &pid, &in, &out) && pid == 417 && in == 6292 && out == 38657);
    const char *bad[] = {"", ",bytes_in,bytes_out,", "a,1,2,", "a.1,2,", "a.99999999999,1,2,", "1,2,3", "a.1,-2,3,", "a.1,2,99999999999999999999,"};
    for (size_t i = 0; i < sizeof bad / sizeof *bad; i++) assert(!parse_net_line(bad[i], bad[i] + strlen(bad[i]), &pid, &in, &out));

    counters c = {0};
    count_up(&c, 7, 4294967000u, 50, true);
    assert(c.in == 0 && c.out == 0);             // the first look is only a starting point
    count_up(&c, 7, 104, 60, true);
    assert(c.in == 400 && c.out == 10);          // wrapped at 32 bits
    count_up(&c, 7, 1u << 31, 5, true);
    assert(c.in == 400 + (1ull << 31) - 104 && c.out == 10); // went back a long way: a reset adds nothing
    uint64_t was = c.in;
    count_up(&c, 7, 10, 5, false);
    assert(c.in == was);
    forget_gone(&c);
    assert(c.count == 1);
    forget_gone(&c);
    assert(c.count == 0 && c.in == was);         // unplugged: the sum stays
}

static size_t clean(const char *in, size_t len, uint8_t *out, size_t cap) {
    bool cut = false;
    return clean_append(out, 0, cap, in, len, &cut);
}

static void test_text(void) {
    uint8_t out[64];
    assert(clean("a\x01" "b\n\x7f\xc2\x85\xe2\x80\xa8" "c", 11, out, 64) == 3 && !memcmp(out, "abc", 3));
    assert(clean("a\0b", 3, out, 64) == 2 && !memcmp(out, "ab", 2));
    assert(clean("\xc0\xaf", 2, out, 64) == 2 && !memcmp(out, "??", 2));         // overlong
    assert(clean("\xed\xa0\x80", 3, out, 64) == 3 && !memcmp(out, "???", 3));    // surrogate
    assert(clean("\xf4\x90\x80\x80", 4, out, 64) == 4);                          // past U+10FFFF
    assert(clean("x\xe2\x82", 3, out, 64) == 3 && !memcmp(out, "x??", 3));       // truncated input
    assert(clean("ab\xe2\x82\xac" "c", 6, out, 4) == 2);                         // no split, nothing after it
    assert(clean("ab\xe2\x82\xac", 5, out, 5) == 5);
    assert(clean("\xf0\x9f\x98\x80", 4, out, 3) == 0);
    assert(clean("abc", 3, out, 0) == 0);
}

static void test_numbers(void) {
    uint64_t sum = 0;
    uint32_t prev = 0;
    widen(&sum, &prev, 0xFFFFFFF0u);
    assert(sum == 0xFFFFFFF0u);
    widen(&sum, &prev, 0x10);
    assert(sum == 0x100000010ull && prev == 0x10);
    widen(&sum, &prev, 0x10);
    assert(sum == 0x100000010ull);
    assert(ticks_to_ns(24000000, 125, 3) == 1000000000ull);
    assert(ticks_to_ns(1ull << 58, 125, 3) == (1ull << 58) / 3 * 125 + (1ull << 58) % 3 * 125 / 3);
}

static void test_levels(void) {
    uint32_t level[16];
    assert(map_levels("MMMMMMMMMMPPPPP", 15, (uint32_t[]){5, 10}, 2, level) && level[0] == 1 && level[14] == 0);
    assert(map_levels("EEEEPPPP", 8, (uint32_t[]){4, 4}, 2, level) && level[0] == 1 && level[7] == 0); // M1
    assert(map_levels("EEPPPPPPPP", 10, (uint32_t[]){8, 2}, 2, level) && level[0] == 1 && level[2] == 0);
    assert(!map_levels("EEEEPPPP", 8, (uint32_t[]){6, 2}, 2, level));
    assert(!map_levels("PPPPPPPP", 8, (uint32_t[]){4, 4}, 2, level));
    assert(!map_levels("EEEEPPPQ", 8, (uint32_t[]){4, 4}, 2, level));
    assert(!map_levels((char[8]){'E', 'E', 'E', 'E', 'P', 'P', 'P'}, 8, (uint32_t[]){4, 4}, 2, level)); // one unknown
}

static entry named(const char *path, const char *comm) {
    entry e = {0};
    name_from_path(path, comm, &e);
    return e;
}

static void expect_name(const char *path, const char *comm, const char *name, uint32_t flags) {
    entry e = named(path, comm);
    assert(e.name_len == strlen(name) && !memcmp(e.name, name, e.name_len));
    assert(e.flags == flags);
}

static void test_names(void) {
    expect_name("/Applications/Safari.app/Contents/MacOS/Safari", "Safari", "Safari", NABZ_APP);
    expect_name("/A/X.app/Contents/Frameworks/X Helper (GPU).app/Contents/MacOS/X Helper (GPU)", "X Helper (GPU)", "X Helper (GPU)", 0);
    expect_name("/nowhere/Some App.app/Contents/MacOS/Electron", "Electron", "Some App", NABZ_APP);
    expect_name("/A/X.app/Contents/Resources/tool", "tool", "tool", 0);
    expect_name("/usr/libexec/a-very-long-daemon-name", "a-very-long-daem", "a-very-long-daemon-name", 0);
    expect_name("", "kernel_task", "kernel_task", 0);
}

// Builds a KERN_PROCARGS2-shaped buffer.
static size_t procargs(char *buf, const char *path, int argc, const char *const *strings, int total) {
    memcpy(buf, &argc, 4);
    size_t at = 4, len = strlen(path) + 1;
    memcpy(buf + at, path, len);
    memset(buf + at + len, 0, 8);
    at += (len + 7) & ~(size_t)7;
    for (int i = 0; i < total; i++) {
        strcpy(buf + at, strings[i]);
        at += strlen(strings[i]) + 1;
    }
    return at;
}

static uint32_t role_of(int argc, const char *const *strings) {
    char buf[512];
    argv_iter it;
    size_t n = procargs(buf, "/x", argc, strings, argc);
    assert(argv_open(buf, n, &it));
    return role_from_args(it);
}

#define ROLE(...) role_of(sizeof (const char *[]){__VA_ARGS__} / sizeof(char *), (const char *[]){__VA_ARGS__})

static void test_args(void) {
    assert(ROLE("h", "--type=renderer") == NABZ_ROLE_TAB);
    assert(ROLE("h", "--type=renderer", "--extension-process") == NABZ_ROLE_EXTENSION);
    assert(ROLE("h", "--type=gpu-process") == NABZ_ROLE_GPU);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=network.mojom.NetworkService") == NABZ_ROLE_NETWORK);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=storage.mojom.StorageService") == NABZ_ROLE_STORAGE);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=audio.mojom.AudioService") == NABZ_ROLE_AUDIO);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=video_capture.mojom.VideoCaptureService") == NABZ_ROLE_VIDEO);
    assert(ROLE("h", "--type=utility") == NABZ_ROLE_UTILITY);
    assert(ROLE("h", "--type=crashpad-handler") == NABZ_ROLE_CRASH);
    assert(ROLE("h", "-v") == NABZ_ROLE_NONE);

    // The string after argc arguments is the environment and must be invisible.
    char buf[512];
    argv_iter it;
    const char *a;
    size_t len, n = procargs(buf, "/bin/x", 1, (const char *[]){"", "--type=renderer"}, 2);
    assert(argv_open(buf, n, &it) && role_from_args(it) == NABZ_ROLE_NONE);
    // A retitled process: argc reaches past what is left of argv into the environment.
    n = procargs(buf, "/bin/x", 4, (const char *[]){"title", "", "", "SECRET=1"}, 4);
    assert(argv_open(buf, n, &it));
    for (int i = 0; i < 3; i++) assert(argv_next(&it, &a, &len));
    assert(!argv_next(&it, &a, &len));
    assert(!argv_open(buf, 4, &it));
}

static void test_runtimes(void) {
    assert(runtime_of("node") == RUN_NODE && runtime_of("bun") == RUN_BUN && runtime_of("deno") == RUN_DENO);
    assert(runtime_of("python") == RUN_PYTHON && runtime_of("python3") == RUN_PYTHON && runtime_of("python3.12") == RUN_PYTHON);
    assert(runtime_of("Python") == RUN_PYTHON && runtime_of("python3.13t") == RUN_PYTHON && runtime_of("pypy3") == RUN_PYTHON);
    assert(runtime_of("ruby") == RUN_RUBY && runtime_of("java") == RUN_JAVA && runtime_of("php8.3") == RUN_PHP && runtime_of("perl5.34") == RUN_PERL);
    assert(!runtime_of("php-fpm") && !runtime_of("javac") && !runtime_of("nodemon") && !runtime_of("pythonw-x") && !runtime_of("") && !runtime_of("zsh"));
}

static void expect_script(int kind, int argc, const char *const *strings, int sort, const char *want) {
    char buf[1024], out[PATH_MAX] = "";
    argv_iter it;
    size_t n = procargs(buf, "/x", argc, strings, argc);
    assert(argv_open(buf, n, &it));
    int got = script_of(kind, it, out, sizeof out);
    if (got != sort || (sort && strcmp(out, want))) printf("script of %s %s: %d \"%s\"\n", strings[0], argc > 1 ? strings[1] : "", got, out);
    assert(got == sort && (!sort || !strcmp(out, want)));
}

#define SCRIPT(kind, sort, want, ...) expect_script(kind, sizeof (const char *[]){__VA_ARGS__} / sizeof(char *), (const char *[]){__VA_ARGS__}, sort, want)

static void test_scripts(void) {
    SCRIPT(RUN_NODE, SCRIPT_PATH, "x.js", "node", "--inspect", "x.js", "--port", "1");
    SCRIPT(RUN_NODE, SCRIPT_PATH, "x.js", "node", "-r", "dotenv/config", "--max-old-space-size=4096", "--", "x.js");
    SCRIPT(RUN_NODE, SCRIPT_NAME, "dev", "node", "--run", "dev");
    SCRIPT(RUN_NODE, SCRIPT_NONE, "", "node", "-e", "setInterval(()=>{},1)");
    SCRIPT(RUN_NODE, SCRIPT_NONE, "", "node", "--print", "1");
    SCRIPT(RUN_NODE, SCRIPT_NONE, "", "node");
    SCRIPT(RUN_PYTHON, SCRIPT_NAME, "pkg", "python3", "-m", "pkg", "--flag");
    SCRIPT(RUN_PYTHON, SCRIPT_NAME, "http.server", "python3", "-Im", "http.server");
    SCRIPT(RUN_PYTHON, SCRIPT_NAME, "pkg", "python3", "-mpkg");
    SCRIPT(RUN_PYTHON, SCRIPT_NONE, "", "python3", "-c", "print(1)", "x.py");
    SCRIPT(RUN_PYTHON, SCRIPT_NONE, "", "python3", "-uc", "pass");
    SCRIPT(RUN_PYTHON, SCRIPT_NONE, "", "python3", "-");
    SCRIPT(RUN_PYTHON, SCRIPT_PATH, "x.py", "python3", "-u", "-W", "ignore", "-X", "dev", "x.py");
    SCRIPT(RUN_PYTHON, SCRIPT_PATH, "x.py", "python3", "-Wignore", "--check-hash-based-pycs", "never", "x.py");
    SCRIPT(RUN_JAVA, SCRIPT_PATH, "x.jar", "java", "-Xmx2g", "-Da.b=c", "-jar", "x.jar", "serve");
    SCRIPT(RUN_JAVA, SCRIPT_NAME, "Daemon", "java", "-cp", "a.jar:b.jar", "org.example.Daemon", "8");
    SCRIPT(RUN_JAVA, SCRIPT_NAME, "Main", "java", "@args", "-m", "app.mod/com.example.Main");
    SCRIPT(RUN_BUN, SCRIPT_PATH, "server.ts", "bun", "--watch", "run", "server.ts");
    SCRIPT(RUN_BUN, SCRIPT_PATH, "vite", "bun", "x", "vite");
    SCRIPT(RUN_BUN, SCRIPT_NONE, "", "bun", "install");
    SCRIPT(RUN_DENO, SCRIPT_PATH, "x.ts", "deno", "run", "-A", "--config", "deno.json", "x.ts");
    SCRIPT(RUN_DENO, SCRIPT_PATH, "dev", "deno", "task", "dev");
    SCRIPT(RUN_DENO, SCRIPT_NONE, "", "deno", "eval", "1");
    SCRIPT(RUN_RUBY, SCRIPT_PATH, "bin/rails", "ruby", "-I", "lib", "-W0", "bin/rails", "server");
    SCRIPT(RUN_RUBY, SCRIPT_NONE, "", "ruby", "-we", "sleep");
    SCRIPT(RUN_PHP, SCRIPT_PATH, "router.php", "php", "-S", "localhost:8000", "-t", "public", "router.php");
    SCRIPT(RUN_PHP, SCRIPT_NONE, "", "php", "-r", "sleep(1);");
    SCRIPT(RUN_PERL, SCRIPT_PATH, "x.pl", "perl", "-Ilib/here", "-w", "x.pl");
    SCRIPT(RUN_PERL, SCRIPT_NONE, "", "perl", "-we", "sleep");
    // an empty string means rewritten arguments: nothing after it is believed
    SCRIPT(RUN_NODE, SCRIPT_NONE, "", "next-server", "", "", "http_proxy=secret");
    SCRIPT(RUN_NODE, SCRIPT_NONE, "", "", "x.js");
    static char huge[PATH_MAX + 64];
    memset(huge, 'a', sizeof huge - 1);
    char buf[PATH_MAX + 256], out[PATH_MAX];
    argv_iter it;
    assert(argv_open(buf, procargs(buf, "/x", 2, (const char *[]){"node", huge}, 2), &it));
    assert(script_of(RUN_NODE, it, out, sizeof out) == SCRIPT_NONE);
}

static void expect_folder(const char *dir, const char *want) {
    uint8_t out[64];
    size_t n = folder_label(dir, "/Users/me", out);
    if (n != strlen(want) || memcmp(out, want, n)) printf("folder %s: \"%.*s\"\n", dir, (int)n, out);
    assert(n == strlen(want) && !memcmp(out, want, n));
}

static void expect_script_label(int sort, const char *script, const char *dir, const char *want) {
    uint8_t out[64];
    size_t n = script_label(sort, script, dir, "/Users/me", out);
    if (n != strlen(want) || memcmp(out, want, n)) printf("script %s in %s: \"%.*s\"\n", script, dir, (int)n, out);
    assert(n == strlen(want) && !memcmp(out, want, n));
}

static void test_labels(void) {
    expect_folder("/Users/me/code/my-shop", "my-shop");
    expect_folder("/Users/me/code/my-shop/", "my-shop");
    expect_folder("/Users/me/code/my-shop/api", "my-shop/api");
    expect_folder("/Users/me/code/my-shop/src", "my-shop/src");
    expect_folder("/Users/me/src", "src"); // the home folder's name says nothing
    expect_folder("/app", "app");
    expect_folder("/Users/me", "");
    expect_folder("/", "");
    expect_folder("", ""); // a folder that is gone
    expect_folder("relative", "");
    expect_folder("/private/var/folders/x/T/thing", "");
    expect_folder("/tmp", "");
    expect_folder("/usr/local/lib/thing", "");
    expect_folder("/opt/homebrew", "");
    expect_folder("/System/Library/x", "");
    expect_folder("/Library/Application Support/x", "");
    expect_folder("/Users/me/Library/thing", "thing");
    expect_folder("/Users/me/p/node_modules/vite/bin", "");
    expect_folder("/Users/me/p/node_modules", "");
    expect_folder("/Users/me/p/node_modules_old", "node_modules_old");
    expect_folder("/Users/me/.hidden", "");
    expect_folder("/Users/me/.tool/trees/my-shop", "my-shop"); // only the folder's own dot counts
    expect_folder("/Users/me/usr", "usr");
    uint8_t out[64];
    assert(folder_label("/Users/me/bad\xff\x01name", "/Users/me", out) == 8 && !memcmp(out, "bad?name", 8));
    char path[PATH_MAX] = "/Users/me/";
    for (int i = 0; i < 40; i++) strlcat(path, "\xc3\xa9", sizeof path);
    assert(folder_label(path, "/Users/me", out) == 64); // 40 two-byte letters, cut between two
    strlcat(path, "/api", sizeof path);
    assert(folder_label(path, "/Users/me", out) == 3); // too long with its parent: the last part alone

    expect_script_label(SCRIPT_PATH, "/Users/me/tools/sync.py", "/", "sync.py");
    expect_script_label(SCRIPT_PATH, "/Users/me/p/node_modules/.bin/vite", "/Users/me", "vite");
    expect_script_label(SCRIPT_PATH, "/Users/me/code/my-shop/index.js", "/", "my-shop");
    expect_script_label(SCRIPT_PATH, "code/my-shop/src/main.py", "/Users/me", "my-shop/src");
    expect_script_label(SCRIPT_PATH, "./my-shop/../other/server.js", "/Users/me", "other");
    expect_script_label(SCRIPT_PATH, "index.js", "/Users/me", "");      // the folder is home
    expect_script_label(SCRIPT_PATH, "/tmp/x/__main__.py", "/", "");    // the folder counts as none
    expect_script_label(SCRIPT_PATH, "/Users/me/p/node_modules/a/cli.js", "/", "");
    expect_script_label(SCRIPT_PATH, "index", "/", "index");            // no extension: not one of the generic files
    expect_script_label(SCRIPT_PATH, "/Users/me/code/my-shop/", "/", "my-shop");
    expect_script_label(SCRIPT_PATH, ".", "/Users/me/code/my-shop", "my-shop");
    expect_script_label(SCRIPT_PATH, ".", "", "");
    expect_script_label(SCRIPT_PATH, "https://example.com/tool.ts?token=secret", "/", "tool.ts");
    expect_script_label(SCRIPT_PATH, "https://example.com/main.ts?token=secret", "/", "");
    expect_script_label(SCRIPT_NAME, "http.server", "/", "http.server");
    expect_script_label(SCRIPT_NONE, "x", "/", "");
}

static void test_port_set(void) {
    port_set set;
    set.count = 0;
    add_port(&set, 8080, false);
    add_port(&set, 80, true);
    add_port(&set, 8080, true);
    add_port(&set, 80, false);
    assert(set.count == 2 && set.port[0] == 80 && set.port[1] == 8080 && set.any[0] && set.any[1]);
    for (int i = 1000; i > 0; i--) add_port(&set, (uint16_t)i, false);
    assert(set.count == 256);
    for (size_t i = 1; i < set.count; i++) assert(set.port[i] > set.port[i - 1]);
}

static bool counted(CFStringRef type, int level, double age) {
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &level);
    CFDateRef d = CFDateCreate(NULL, 1000 - age);
    const void *keys[] = {CFSTR("AssertType"), kIOPMAssertionLevelKey, CFSTR("AssertStartWhen")}, *values[] = {type, n, d};
    CFDictionaryRef a = CFDictionaryCreate(NULL, keys, values, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    bool yes = counts_as_awake(a, 1000);
    CFRelease(a);
    CFRelease(n);
    CFRelease(d);
    return yes;
}

static void test_assertion_types(void) {
    assert(counted(CFSTR("PreventUserIdleSystemSleep"), 255, 11));
    assert(counted(CFSTR("PreventUserIdleDisplaySleep"), 255, 11));
    assert(counted(CFSTR("PreventSystemSleep"), 255, 11));
    assert(counted(CFSTR("NoIdleSleepAssertion"), 255, 11) && counted(CFSTR("NoDisplaySleepAssertion"), 255, 11));
    assert(!counted(CFSTR("PreventUserIdleSystemSleep"), 0, 11));
    assert(!counted(CFSTR("PreventUserIdleSystemSleep"), 255, 9));
    assert(!counted(CFSTR("UserIsActive"), 255, 11) && !counted(CFSTR("BackgroundTask"), 255, 11));
    assert(!counted(CFSTR("ApplePushServiceTask"), 255, 11) && !counted(CFSTR("NetworkClientActive"), 255, 11));
}

static void test_capture(void) {
    char *buf = NULL;
    size_t cap = 0;
    assert(capture((char *[]){"/bin/echo", "hi", NULL}, PS_DEADLINE_NS, &buf, &cap) == 3 && !memcmp(buf, "hi\n", 3));
    uint64_t t = now_ns();
    assert(capture((char *[]){"/bin/sleep", "5", NULL}, 200000000, &buf, &cap) == -1); // overrun: our child is killed
    assert(now_ns() - t < 900000000);
    assert(capture((char *[]){"/usr/bin/false", NULL}, PS_DEADLINE_NS, &buf, &cap) == -1);
    assert(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD); // nothing left unreaped
    assert(capture((char *[]){"/nonexistent", NULL}, PS_DEADLINE_NS, &buf, &cap) == -1);
    free(buf);
}

// ---- live ----------------------------------------------------------------------------------------

static void test_live(void) {
    assert(sizeof(nabz_proc) == 272 && sizeof(nabz_core) == 32 && sizeof(nabz_system) == 176);
    assert(sizeof(nabz_update) == 56 && offsetof(nabz_update, state) == 0 && offsetof(nabz_update, why) == 4 && offsetof(nabz_update, percent) == 8);
    assert(offsetof(nabz_update, mode) == 12 && offsetof(nabz_update, flags) == 16 && offsetof(nabz_update, pad) == 20 && offsetof(nabz_update, version) == 24);
    int32_t n = sample(1);
    assert(sys.mem_total > 0 && sys.mem_app && sys.mem_wired && sys.mem_cached);
    assert(sys.mem_app + sys.mem_wired + sys.mem_compressed + sys.mem_cached + sys.mem_free == sys.mem_total);
    assert(sys.swap_used <= sys.swap_total && sys.load1 >= 0);
    int ncpu = 0;
    size_t len = sizeof ncpu;
    assert(sysctlbyname("hw.logicalcpu", &ncpu, &len, NULL, 0) == 0);
    assert(sys.cores == (uint32_t)ncpu);
    for (uint32_t i = 0; i < sys.cores; i++) assert(cores[i].total > 0 && cores[i].busy <= cores[i].total);

    const nabz_proc *me = find(n, (uint32_t)getpid());
    assert(me && (me->flags & NABZ_MEASURED) && !(me->flags & (NABZ_COARSE | NABZ_APP)));
    assert(me->ppid == (uint32_t)getppid() && me->uid == getuid() && me->threads >= 1 && me->mem > 0 && me->start_us);
    assert(me->name_len >= 12 && !memcmp(me->name, "sampler_test", 12));
    const nabz_proc *init = find(n, 1);
    assert(init && init->name_len == 7 && !memcmp(init->name, "launchd", 7));
    if (getuid() != 0) {
        assert((init->flags & (NABZ_MEASURED | NABZ_COARSE)) == (NABZ_MEASURED | NABZ_COARSE));
        assert(init->cpu_ns && init->mem && init->cpu_at_ns >= sys.at_ns);
    }
    int measured = 0, coarse = 0, resp = 0, apps = 0, roles = 0;
    for (int32_t i = 0; i < n; i++) {
        const nabz_proc *p = &procs[i];
        assert(p->name_len <= 64 && (i == 0 || p->pid > procs[i - 1].pid));
        for (uint32_t c = 0; c < p->name_len; c++) assert(p->name[c] >= 0x20 && p->name[c] != 0x7F);
        measured += !!(p->flags & NABZ_MEASURED);
        coarse += !!(p->flags & NABZ_COARSE);
        resp += !!p->resp;
        apps += !!(p->flags & NABZ_APP);
        roles += !!p->role;
    }
    printf("procs %d, measured %d (coarse %d), with resp %d, apps %d, with role %d\n", n, measured, coarse, resp, apps, roles);
    // the earlier ps figures are reused until the next run
    uint64_t at = init->cpu_at_ns;
    n = sample(0);
    init = find(n, 1);
    assert(init && (getuid() == 0 || init->cpu_at_ns == at));
    // a small buffer truncates
    assert(nabz_sample(&sys, cores, 2, procs, 3, 0) == 3 && sys.cores == 2);
}

static atomic_bool spinning;
static void *spin(void *qos) {
    if (qos) pthread_set_qos_class_self_np((qos_class_t)(uintptr_t)qos, 0);
    while (atomic_load_explicit(&spinning, memory_order_relaxed)) {}
    return NULL;
}

static void test_cpu(void) {
    pthread_t t;
    atomic_store(&spinning, true);
    assert(pthread_create(&t, NULL, spin, (void *)(uintptr_t)QOS_CLASS_USER_INTERACTIVE) == 0);
    usleep(50000);
    int32_t n = sample(0);
    nabz_proc a = *find(n, (uint32_t)getpid());
    usleep(800000);
    n = sample(0);
    nabz_proc b = *find(n, (uint32_t)getpid());
    atomic_store(&spinning, false);
    pthread_join(t, NULL);
    double pct = 100.0 * (double)(b.cpu_ns - a.cpu_ns) / (double)(b.cpu_at_ns - a.cpu_at_ns);
    printf("spinning thread reads %.1f%% (threads %u)\n", pct, b.threads);
    assert(pct > 80 && pct < 115 && b.threads >= 2);
}

// A child of ours that waits for EOF on stdin and so exits by itself.
typedef struct { pid_t pid; int fd; } child;

static child start_child(const char *path, char *const argv[]) {
    int fds[2], ready[2];
    assert(pipe(fds) == 0 && pipe(ready) == 0);
    fcntl(fds[1], F_SETFD, FD_CLOEXEC); // or a later child would hold an earlier one's input open
    posix_spawn_file_actions_t a;
    posix_spawn_file_actions_init(&a);
    posix_spawn_file_actions_adddup2(&a, fds[0], 0);
    posix_spawn_file_actions_adddup2(&a, ready[1], 1);
    posix_spawn_file_actions_addclose(&a, fds[1]);
    posix_spawn_file_actions_addclose(&a, ready[0]);
    extern char **environ;
    child c = {0, fds[1]};
    assert(posix_spawn(&c.pid, path, &a, NULL, argv, environ) == 0);
    posix_spawn_file_actions_destroy(&a);
    close(fds[0]);
    close(ready[1]);
    char byte;
    assert(read(ready[0], &byte, 1) == 1);
    close(ready[0]);
    return c;
}

static void stop_child(child c) {
    close(c.fd);
    assert(waitpid(c.pid, NULL, 0) == c.pid);
}

static void test_privacy(void) {
    static const char marker[] = "NABZ_SECRET_MARKER";
    assert(setenv(marker, "hunter2-do-not-show", 1) == 0);
    char self[4096], dir[4096], path[8192];
    uint32_t size = sizeof self;
    assert(_NSGetExecutablePath(self, &size) == 0);
    char *slash = strrchr(self, '/');
    assert(slash);
    snprintf(dir, sizeof dir, "%.*s", (int)(slash - self), self);
    char *raw = malloc(argmax());
    assert(raw);
    // every alignment of the exec path, with a normal and an empty argv[0]
    for (int pad = 0; pad < 9; pad++) {
        snprintf(path, sizeof path, "%s/%.*s%s%s", dir, (pad / 2) * 2, "././././", pad % 2 ? "/" : "", slash + 1);
        for (int empty = 0; empty < 2; empty++) {
            child c = start_child(path, (char *[]){empty ? "" : "zero", "--child", "--type=renderer", "--extension-process", "two words", "", "end", NULL});
            int32_t n = sample(0);
            const nabz_proc *p = find(n, (uint32_t)c.pid);
            assert(p && p->role == NABZ_ROLE_EXTENSION);
            size_t got = read_procargs(c.pid, raw, argmax());
            assert(got && contains((uint8_t *)raw, got, marker)); // otherwise this test proves nothing
            uint8_t out[8192];
            int32_t len = nabz_detail(p->pid, p->start_us, out, sizeof out);
            assert(len > 0 && !contains(out, (size_t)len, marker) && !contains(out, (size_t)len, "hunter2"));
            const char *args = (const char *)out + strlen((const char *)out) + 1;
            const char *want = empty ? " --child --type=renderer --extension-process two words  end"
                                     : "zero --child --type=renderer --extension-process two words  end";
            size_t args_len = (size_t)len - (size_t)(args - (const char *)out);
            assert(args_len == strlen(want) && !memcmp(args, want, args_len));
            assert(nabz_detail(p->pid, p->start_us + 1, out, sizeof out) == 0);
            for (size_t cap = 0; cap < (size_t)len + 2; cap++) {
                uint8_t small[8192];
                int32_t m = nabz_detail(p->pid, p->start_us, small, cap);
                assert(m >= 0 && (size_t)m <= cap && !memcmp(small, out, (size_t)m));
            }
            stop_child(c);
        }
    }
    free(raw);
    unsetenv(marker);
}

static int fd_count(void) { return proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, NULL, 0) ? ({
    struct proc_fdinfo f[512];
    proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, f, sizeof f) / (int)sizeof *f;
}) : 0; }

static int port_count(void) {
    mach_port_name_array_t names;
    mach_port_type_array_t types;
    mach_msg_type_number_t n = 0, m = 0;
    assert(mach_port_names(mach_task_self(), &names, &n, &types, &m) == KERN_SUCCESS);
    vm_deallocate(mach_task_self(), (vm_address_t)names, n * sizeof *names);
    vm_deallocate(mach_task_self(), (vm_address_t)types, m * sizeof *types);
    return (int)n;
}

static uint32_t host_refs(void) {
    mach_port_urefs_t refs = 0;
    assert(mach_port_get_refs(mach_task_self(), host_port(), MACH_PORT_RIGHT_SEND, &refs) == KERN_SUCCESS);
    return refs;
}

static uint64_t footprint(void) {
    struct rusage_info_v4 r;
    assert(proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r) == 0);
    return r.ri_phys_footprint;
}

// ---- labels, ports, keeps awake ------------------------------------------------------------------

static int listen_on(int family, bool any, uint16_t *port) {
    int fd = socket(family, SOCK_STREAM, 0), one = 1;
    assert(fd >= 0);
    struct sockaddr_in v4 = {.sin_len = sizeof v4, .sin_family = AF_INET, .sin_port = htons(*port),
                             .sin_addr.s_addr = htonl(any ? INADDR_ANY : INADDR_LOOPBACK)};
    struct sockaddr_in6 v6 = {.sin6_len = sizeof v6, .sin6_family = AF_INET6, .sin6_port = htons(*port),
                              .sin6_addr = any ? in6addr_any : in6addr_loopback};
    struct sockaddr *a = family == AF_INET ? (struct sockaddr *)&v4 : (struct sockaddr *)&v6;
    socklen_t len = family == AF_INET ? sizeof v4 : sizeof v6;
    if (family == AF_INET6) assert(setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, sizeof one) == 0);
    assert(bind(fd, a, len) == 0 && listen(fd, 1) == 0 && getsockname(fd, a, &len) == 0);
    *port = ntohs(family == AF_INET ? v4.sin_port : v6.sin6_port);
    return fd;
}

static nabz_proc myself(void) {
    usleep(10000); // the kernel adds up a thread's CPU time when it stops running, and look() goes by that
    int32_t n = sample(0);
    return *find(n, (uint32_t)getpid());
}

static void test_ports(void) {
    usleep(1600000); // this process was new at its first reading, so its ports waited
    look_every_ns = look_new_ns = 0;
    nabz_proc before = myself();
    uint16_t near = 0, far = 0;
    int a = listen_on(AF_INET, false, &near), b = listen_on(AF_INET6, false, &near);
    int c = listen_on(AF_INET, true, &far), d = listen_on(AF_INET6, true, &far);
    nabz_proc me = myself();
    assert(me.port_count == before.port_count + 2);
    int seen = 0;
    for (uint32_t i = 0; i < me.port_count && i < 8; i++) {
        assert(i == 0 || me.ports[i] > me.ports[i - 1]);
        if (me.ports[i] == near) { seen++; assert(!(me.ports_any >> i & 1)); }
        if (me.ports[i] == far) { seen++; assert(me.ports_any >> i & 1); }
    }
    assert(seen == 2);
    close(a); close(b); close(c); close(d);
    me = myself();
    assert(me.port_count == before.port_count);
    // more than eight: the lowest are kept and all are counted
    int many[12];
    uint16_t ports[12] = {0};
    for (int i = 0; i < 12; i++) many[i] = listen_on(AF_INET, false, &ports[i]);
    me = myself();
    assert(me.port_count == 12);
    uint16_t lowest = 65535;
    for (int i = 0; i < 12; i++) if (ports[i] < lowest) lowest = ports[i];
    assert(me.ports[0] == lowest && me.ports[7]);
    for (int i = 0; i < 12; i++) close(many[i]);
    assert(myself().port_count == 0);
}

// A copy of this program under a runtime's name, started in dir.
static child start_in(const char *program, const char *dir, const char *script) {
    char here[PATH_MAX];
    assert(getcwd(here, sizeof here) && chdir(dir) == 0);
    child c = start_child(program, (char *[]){"node", "--inspect", (char *)script, "--child", NULL});
    assert(chdir(here) == 0);
    return c;
}

static void expect_label(int32_t n, uint32_t pid, const char *want) {
    const nabz_proc *p = find(n, pid);
    assert(p);
    if (p->label_len != strlen(want) || memcmp(p->label, want, p->label_len)) printf("label \"%.*s\", wanted \"%s\"\n", (int)p->label_len, p->label, want);
    assert(p->label_len == strlen(want) && !memcmp(p->label, want, p->label_len));
}

static void test_runtime_label(void) {
    char self[PATH_MAX], tmp[] = "/private/tmp/nabz-test.XXXXXX", node[PATH_MAX], gone[PATH_MAX];
    uint32_t size = sizeof self;
    assert(_NSGetExecutablePath(self, &size) == 0 && mkdtemp(tmp));
    snprintf(node, sizeof node, "%s/node", tmp);
    snprintf(gone, sizeof gone, "%s/gone", tmp);
    assert(copyfile(self, node, NULL, COPYFILE_ALL) == 0 && mkdir(gone, 0700) == 0);
    child shared = start_in(node, "/Users/Shared", "x.js");
    child root = start_in(node, "/", "/Users/Shared/tools/sync.js");
    child generic = start_in(node, "/", "/Users/Shared/my-shop/index.js");
    child deleted = start_in(node, gone, "server.js");
    assert(rmdir(gone) == 0);
    char dir[PATH_MAX];
    working_folder((uint32_t)deleted.pid, dir);
    printf("a deleted working folder reads as %s\n", !*dir ? "empty" : strcmp(dir, gone) ? "another path" : "its old path");
    int32_t n = sample(0);
    expect_label(n, (uint32_t)shared.pid, "Shared");
    expect_label(n, (uint32_t)root.pid, "sync.js");
    expect_label(n, (uint32_t)generic.pid, "my-shop");
    expect_label(n, (uint32_t)deleted.pid, "");
    expect_label(n, (uint32_t)getpid(), ""); // not a runtime
    assert(find(n, (uint32_t)getpid())->wakeups > 0);
    stop_child(shared);
    stop_child(root);
    stop_child(generic);
    stop_child(deleted);
    assert(unlink(node) == 0 && rmdir(tmp) == 0);
}

// Takes an assertion, for another process when pid is not 0. Released when this process ends at the latest.
static IOPMAssertionID hold(const char *name, int pid) {
    CFStringRef text = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8);
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    int on = kIOPMAssertionLevelOn;
    CFNumberRef level = CFNumberCreate(NULL, kCFNumberIntType, &on);
    const void *keys[] = {kIOPMAssertionTypeKey, kIOPMAssertionNameKey, kIOPMAssertionLevelKey, CFSTR("AssertionOnBehalfOfPID")};
    const void *values[] = {kIOPMAssertPreventUserIdleSystemSleep, text, level, number};
    CFDictionaryRef d = CFDictionaryCreate(NULL, keys, values, pid ? 4 : 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    IOPMAssertionID id = 0;
    assert(IOPMAssertionCreateWithProperties(d, &id) == kIOReturnSuccess);
    CFRelease(d);
    CFRelease(level);
    CFRelease(number);
    CFRelease(text);
    return id;
}

// --child --hold pid: holds until told 'r', and exits at the end of input.
static int holding_child(int held_for) {
    IOPMAssertionID id = hold("Nabz test \x01hold", held_for);
    char byte = 0;
    if (write(1, &byte, 1) != 1) return 1;
    while (read(0, &byte, 1) > 0)
        if (byte == 'r' && IOPMAssertionRelease(id) != kIOReturnSuccess) return 1;
    return 0;
}

static bool awake(int32_t n, pid_t pid) {
    const nabz_proc *p = find(n, (uint32_t)pid);
    assert(p);
    return p->flags & NABZ_AWAKE;
}

static void test_awake(void) {
    char self[PATH_MAX];
    uint32_t size = sizeof self;
    assert(_NSGetExecutablePath(self, &size) == 0);
    awake_every_ns = 0;
    child plain = start_child(self, (char *[]){"zero", "--child", NULL});
    child holder = start_child(self, (char *[]){"zero", "--child", "--hold", "0", NULL});
    uint8_t out[64];
    awake_age_s = 3600;
    assert(!awake(sample(0), holder.pid) && nabz_awake_reason((uint32_t)holder.pid, out, sizeof out) == 0);
    awake_age_s = 0;
    int32_t n = sample(0);
    assert(awake(n, holder.pid) && !awake(n, plain.pid));
    assert(nabz_awake_reason((uint32_t)holder.pid, out, sizeof out) == 14 && !memcmp(out, "Nabz test hold", 14));
    assert(nabz_awake_reason((uint32_t)holder.pid, out, 4) == 4 && nabz_awake_reason((uint32_t)plain.pid, out, sizeof out) == 0);
    // released
    assert(write(holder.fd, "r", 1) == 1);
    for (int i = 0; i < 100 && awake(n = sample(0), holder.pid); i++) usleep(20000);
    assert(!awake(n, holder.pid) && nabz_awake_reason((uint32_t)holder.pid, out, sizeof out) == 0);
    stop_child(holder);

    // held for another process: that one is marked, not the holder
    char pid[16];
    snprintf(pid, sizeof pid, "%d", plain.pid);
    holder = start_child(self, (char *[]){"zero", "--child", "--hold", pid, NULL});
    n = sample(0);
    assert(awake(n, plain.pid) && !awake(n, holder.pid));
    assert(nabz_awake_reason((uint32_t)plain.pid, out, sizeof out) == 14);
    assert(nabz_awake_reason((uint32_t)holder.pid, out, sizeof out) == 0);
    stop_child(plain); // the one it is held for is gone: the holder answers
    n = sample(0);
    assert(awake(n, holder.pid) && nabz_awake_reason((uint32_t)holder.pid, out, sizeof out) == 14);
    stop_child(holder);

    // Nabz's own assertions are not shown
    IOPMAssertionID mine = hold("own", 0);
    assert(!awake(sample(0), getpid()) && nabz_awake_reason((uint32_t)getpid(), out, sizeof out) == 0);
    assert(IOPMAssertionRelease(mine) == kIOReturnSuccess);
    awake_age_s = 10;
}

static void test_stability(void) {
    uint64_t mem = 0;
    int fds = 0, ports = 0;
    uint32_t refs = 0;
    look_every_ns = look_new_ns = awake_every_ns = 0; // every reading does everything
    awake_age_s = 0;
    for (int i = 0; i < 300; i++) {
        if (i % 25 == 0) ps_last_ns = 0; // force a ps run
        int32_t n = sample(1);
        const nabz_proc *me = find(n, (uint32_t)getpid());
        uint8_t out[512];
        assert(me && nabz_detail(me->pid, me->start_us, out, sizeof out) > 0);
        nabz_awake_reason(me->pid, out, sizeof out);
        for (int32_t k = 0; k < n; k++)
            if (procs[k].flags & NABZ_AWAKE) nabz_awake_reason(procs[k].pid, out, sizeof out);
        if (i == 50) { mem = footprint(); fds = fd_count(); ports = port_count(); refs = host_refs(); }
    }
    printf("over samples 50..300: footprint %.2f -> %.2f MB, fds %d -> %d, ports %d -> %d, host refs %u -> %u\n",
           (double)mem / 1048576, (double)footprint() / 1048576, fds, fd_count(), ports, port_count(), refs, host_refs());
    assert(fd_count() == fds && host_refs() == refs && port_count() <= ports + 2);
#ifndef ASAN
    assert(footprint() < mem + 1048576);
#endif
}

static void test_cost(void) {
    look_every_ns = 10000000000ull; // as shipped
    look_new_ns = 1500000000ull;
    awake_every_ns = 4500000000ull;
    awake_age_s = 10;
    for (int i = 0; i < 3; i++) sample(0);
    uint64_t t = now_ns();
    for (int i = 0; i < 200; i++) sample(0);
    printf("warm sample, slow=0: %.2f ms mean\n", (double)(now_ns() - t) / 200 / 1e6);
    uint64_t paced = 0;
    for (int i = 0; i < 10; i++) {
        usleep(2000000);
        t = now_ns();
        sample(0);
        paced += now_ns() - t;
    }
    printf("sample 2 s apart, slow=0: %.2f ms mean\n", (double)paced / 10 / 1e6);
    double total = 0;
    for (int i = 0; i < 5; i++) {
        ps_last_ns = 0;
        t = now_ns();
        sample(1);
        total += (double)(now_ns() - t) / 1e6;
    }
    printf("sample that runs ps: %.1f ms mean\n", total / 5);
}

// ---- optional reports ----------------------------------------------------------------------------

static void show_cores(void) {
    struct { const char *what; qos_class_t qos; int threads; } runs[] = {
        {"idle", 0, 0},
        {"10 background threads", QOS_CLASS_BACKGROUND, 10},
        {"5 user-interactive threads", QOS_CLASS_USER_INTERACTIVE, 5},
    };
    for (size_t r = 0; r < 3; r++) {
        pthread_t t[16];
        nabz_core a[MAX_CPUS];
        atomic_store(&spinning, true);
        for (int i = 0; i < runs[r].threads; i++) pthread_create(&t[i], NULL, spin, (void *)(uintptr_t)runs[r].qos);
        usleep(500000);
        sample(0);
        memcpy(a, cores, sizeof a);
        usleep(2000000);
        sample(0);
        atomic_store(&spinning, false);
        for (int i = 0; i < runs[r].threads; i++) pthread_join(t[i], NULL);
        printf("%s:\n", runs[r].what);
        for (uint32_t i = 0; i < sys.cores; i++)
            printf("  cpu%-2u level %u %-12.12s %5.1f%%\n", i, cores[i].level, (const char *)cores[i].kind,
                   100.0 * (double)(cores[i].busy - a[i].busy) / (double)(cores[i].total - a[i].total));
    }
}

static int by_mem(const void *a, const void *b) {
    uint64_t x = ((const nabz_proc *)a)->mem, y = ((const nabz_proc *)b)->mem;
    return x > y ? -1 : x < y;
}

static void show(void) {
    int32_t n = sample(1);
    printf("MiB: app %llu wired %llu compressed %llu cached %llu free %llu total %llu; pressure %u; load %.2f\n",
           sys.mem_app >> 20, sys.mem_wired >> 20, sys.mem_compressed >> 20, sys.mem_cached >> 20, sys.mem_free >> 20,
           sys.mem_total >> 20, sys.pressure, (double)sys.load1);
    qsort(procs, (size_t)n, sizeof *procs, by_mem);
    for (int32_t i = 0; i < n; i++)
        if (i < 15 || procs[i].pid == 1 || procs[i].role)
            if (i < 40 || procs[i].pid == 1)
                printf("%6u resp %6u %7.1f MiB %9.2f s flags %2u role %2u thr %3u %.*s\n", procs[i].pid, procs[i].resp,
                       (double)procs[i].mem / 1048576, (double)procs[i].cpu_ns / 1e9, procs[i].flags, procs[i].role,
                       procs[i].threads, (int)procs[i].name_len, procs[i].name);
    int count[11] = {0};
    for (int32_t i = 0; i < n; i++) count[procs[i].role]++;
    printf("roles 0..10:");
    for (int i = 0; i < 11; i++) printf(" %d", count[i]);
    printf("\n");
}

int main(int argc, char **argv) {
    for (int i = 1; i + 1 < argc; i++)
        if (!strcmp(argv[i], "--hold")) return holding_child(atoi(argv[i + 1]));
    bool is_child = false; // anywhere, so that a child can look like "node --inspect x.js"
    for (int i = 1; i < argc; i++) is_child |= !strcmp(argv[i], "--child");
    if (is_child) {
        char byte = 0;
        if (write(1, &byte, 1) != 1) return 1;
        while (read(0, &byte, 1) > 0) {}
        return 0;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc > 1 && !strcmp(argv[1], "--cores")) { show_cores(); return 0; }
    if (argc > 1 && !strcmp(argv[1], "--dump")) { show(); return 0; }
    alarm(150); // a hang is a failure
    test_time();
    test_counters();
    test_text();
    test_numbers();
    test_levels();
    test_names();
    test_args();
    test_runtimes();
    test_scripts();
    test_labels();
    test_port_set();
    test_assertion_types();
    test_capture();
    test_live();
    test_cpu();
    test_privacy();
    test_ports();
    test_runtime_label();
    test_awake();
    test_stability();
    test_cost();
    puts("all sampler tests passed");
    return 0;
}
