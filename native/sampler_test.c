// Standalone test of sampler.c:
//   clang -std=c23 -Wall -Wextra -O2 native/sampler_test.c -framework IOKit -framework CoreFoundation -o sampler_test
// Optional: --cores (which cpu indices background and interactive threads land on), --dump (readings to compare
// with top and ps). It starts only its own children, which exit by themselves; it signals nothing.
#include "sampler.c" // first: sampler.c sets a feature macro, and the statics are under test

#include <assert.h>
#include <mach-o/dyld.h>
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
static pulse_proc procs[CAP];
static pulse_core cores[MAX_CPUS];
static pulse_system sys;

static int32_t sample(uint32_t slow) {
    int32_t n = pulse_sample(&sys, cores, MAX_CPUS, procs, CAP, slow);
    assert(n > 0);
    return n;
}

static const pulse_proc *find(int32_t n, uint32_t pid) {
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
    expect_name("/Applications/Safari.app/Contents/MacOS/Safari", "Safari", "Safari", PULSE_APP);
    expect_name("/A/X.app/Contents/Frameworks/X Helper (GPU).app/Contents/MacOS/X Helper (GPU)", "X Helper (GPU)", "X Helper (GPU)", 0);
    expect_name("/nowhere/Some App.app/Contents/MacOS/Electron", "Electron", "Some App", PULSE_APP);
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
    assert(ROLE("h", "--type=renderer") == PULSE_ROLE_TAB);
    assert(ROLE("h", "--type=renderer", "--extension-process") == PULSE_ROLE_EXTENSION);
    assert(ROLE("h", "--type=gpu-process") == PULSE_ROLE_GPU);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=network.mojom.NetworkService") == PULSE_ROLE_NETWORK);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=storage.mojom.StorageService") == PULSE_ROLE_STORAGE);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=audio.mojom.AudioService") == PULSE_ROLE_AUDIO);
    assert(ROLE("h", "--type=utility", "--utility-sub-type=video_capture.mojom.VideoCaptureService") == PULSE_ROLE_VIDEO);
    assert(ROLE("h", "--type=utility") == PULSE_ROLE_UTILITY);
    assert(ROLE("h", "--type=crashpad-handler") == PULSE_ROLE_CRASH);
    assert(ROLE("h", "-v") == PULSE_ROLE_NONE);

    // The string after argc arguments is the environment and must be invisible.
    char buf[512];
    argv_iter it;
    const char *a;
    size_t len, n = procargs(buf, "/bin/x", 1, (const char *[]){"", "--type=renderer"}, 2);
    assert(argv_open(buf, n, &it) && role_from_args(it) == PULSE_ROLE_NONE);
    // A retitled process: argc reaches past what is left of argv into the environment.
    n = procargs(buf, "/bin/x", 4, (const char *[]){"title", "", "", "SECRET=1"}, 4);
    assert(argv_open(buf, n, &it));
    for (int i = 0; i < 3; i++) assert(argv_next(&it, &a, &len));
    assert(!argv_next(&it, &a, &len));
    assert(!argv_open(buf, 4, &it));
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
    assert(sizeof(pulse_proc) == 168 && sizeof(pulse_core) == 32 && sizeof(pulse_system) == 176);
    int32_t n = sample(1);
    assert(sys.mem_total > 0 && sys.mem_app && sys.mem_wired && sys.mem_cached);
    assert(sys.mem_app + sys.mem_wired + sys.mem_compressed + sys.mem_cached + sys.mem_free == sys.mem_total);
    assert(sys.swap_used <= sys.swap_total && sys.load1 >= 0);
    int ncpu = 0;
    size_t len = sizeof ncpu;
    assert(sysctlbyname("hw.logicalcpu", &ncpu, &len, NULL, 0) == 0);
    assert(sys.cores == (uint32_t)ncpu);
    for (uint32_t i = 0; i < sys.cores; i++) assert(cores[i].total > 0 && cores[i].busy <= cores[i].total);

    const pulse_proc *me = find(n, (uint32_t)getpid());
    assert(me && (me->flags & PULSE_MEASURED) && !(me->flags & (PULSE_COARSE | PULSE_APP)));
    assert(me->ppid == (uint32_t)getppid() && me->uid == getuid() && me->threads >= 1 && me->mem > 0 && me->start_us);
    assert(me->name_len >= 12 && !memcmp(me->name, "sampler_test", 12));
    const pulse_proc *init = find(n, 1);
    assert(init && init->name_len == 7 && !memcmp(init->name, "launchd", 7));
    if (getuid() != 0) {
        assert((init->flags & (PULSE_MEASURED | PULSE_COARSE)) == (PULSE_MEASURED | PULSE_COARSE));
        assert(init->cpu_ns && init->mem && init->cpu_at_ns >= sys.at_ns);
    }
    int measured = 0, coarse = 0, resp = 0, apps = 0, roles = 0;
    for (int32_t i = 0; i < n; i++) {
        const pulse_proc *p = &procs[i];
        assert(p->name_len <= 64 && (i == 0 || p->pid > procs[i - 1].pid));
        for (uint32_t c = 0; c < p->name_len; c++) assert(p->name[c] >= 0x20 && p->name[c] != 0x7F);
        measured += !!(p->flags & PULSE_MEASURED);
        coarse += !!(p->flags & PULSE_COARSE);
        resp += !!p->resp;
        apps += !!(p->flags & PULSE_APP);
        roles += !!p->role;
    }
    printf("procs %d, measured %d (coarse %d), with resp %d, apps %d, with role %d\n", n, measured, coarse, resp, apps, roles);
    // the earlier ps figures are reused until the next run
    uint64_t at = init->cpu_at_ns;
    n = sample(0);
    init = find(n, 1);
    assert(init && (getuid() == 0 || init->cpu_at_ns == at));
    // a small buffer truncates
    assert(pulse_sample(&sys, cores, 2, procs, 3, 0) == 3 && sys.cores == 2);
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
    pulse_proc a = *find(n, (uint32_t)getpid());
    usleep(800000);
    n = sample(0);
    pulse_proc b = *find(n, (uint32_t)getpid());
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
    static const char marker[] = "PULSE_SECRET_MARKER";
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
            const pulse_proc *p = find(n, (uint32_t)c.pid);
            assert(p && p->role == PULSE_ROLE_EXTENSION);
            size_t got = read_procargs(c.pid, raw, argmax());
            assert(got && contains((uint8_t *)raw, got, marker)); // otherwise this test proves nothing
            uint8_t out[8192];
            int32_t len = pulse_detail(p->pid, p->start_us, out, sizeof out);
            assert(len > 0 && !contains(out, (size_t)len, marker) && !contains(out, (size_t)len, "hunter2"));
            const char *args = (const char *)out + strlen((const char *)out) + 1;
            const char *want = empty ? " --child --type=renderer --extension-process two words  end"
                                     : "zero --child --type=renderer --extension-process two words  end";
            size_t args_len = (size_t)len - (size_t)(args - (const char *)out);
            assert(args_len == strlen(want) && !memcmp(args, want, args_len));
            assert(pulse_detail(p->pid, p->start_us + 1, out, sizeof out) == 0);
            for (size_t cap = 0; cap < (size_t)len + 2; cap++) {
                uint8_t small[8192];
                int32_t m = pulse_detail(p->pid, p->start_us, small, cap);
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

static void test_stability(void) {
    uint64_t mem = 0;
    int fds = 0, ports = 0;
    uint32_t refs = 0;
    for (int i = 0; i < 300; i++) {
        if (i % 25 == 0) ps_last_ns = 0; // force a ps run
        int32_t n = sample(1);
        const pulse_proc *me = find(n, (uint32_t)getpid());
        uint8_t out[512];
        assert(me && pulse_detail(me->pid, me->start_us, out, sizeof out) > 0);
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
    for (int i = 0; i < 3; i++) sample(0);
    uint64_t t = now_ns();
    for (int i = 0; i < 200; i++) sample(0);
    printf("warm sample, slow=0: %.2f ms mean\n", (double)(now_ns() - t) / 200 / 1e6);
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
        pulse_core a[MAX_CPUS];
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
    uint64_t x = ((const pulse_proc *)a)->mem, y = ((const pulse_proc *)b)->mem;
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
    if (argc > 1 && !strcmp(argv[1], "--child")) {
        char byte = 0;
        if (write(1, &byte, 1) != 1) return 1;
        while (read(0, &byte, 1) > 0) {}
        return 0;
    }
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (argc > 1 && !strcmp(argv[1], "--cores")) { show_cores(); return 0; }
    if (argc > 1 && !strcmp(argv[1], "--dump")) { show(); return 0; }
    alarm(60); // a hang is a failure
    test_time();
    test_counters();
    test_text();
    test_numbers();
    test_levels();
    test_names();
    test_args();
    test_capture();
    test_live();
    test_cpu();
    test_privacy();
    test_stability();
    test_cost();
    puts("all sampler tests passed");
    return 0;
}
