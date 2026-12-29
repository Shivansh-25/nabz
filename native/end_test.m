// Standalone test of end.m, on processes it starts itself and nothing else:
//   clang -fobjc-arc -Wall -Wextra native/end_test.m -framework AppKit -o end_test && ./end_test
#include "end.m"

#include <assert.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/stat.h>
#include <sys/wait.h>

#ifdef NDEBUG
#error "the tests are asserts"
#endif

static char self[4096], dir[] = "/tmp/pulse-end-test.XXXXXX";

static uint64_t start_of(pid_t pid) {
    struct kinfo_proc k;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    size_t n = sizeof k;
    assert(sysctl(mib, 4, &k, &n, NULL, 0) == 0 && n == sizeof k);
    return (uint64_t)k.kp_proc.p_starttime.tv_sec * 1000000 + (uint64_t)k.kp_proc.p_starttime.tv_usec;
}

// Runs this program again, from `path`, as a child that waits. "deaf" ignores SIGTERM.
static pid_t child(const char *path, const char *mode) {
    pid_t pid;
    char *argv[] = {(char *)path, (char *)mode, NULL}, *env[] = {NULL};
    assert(posix_spawn(&pid, path, NULL, NULL, argv, env) == 0);
    usleep(150000);
    return pid;
}

static bool ended_by(pid_t pid, int sig) {
    int status;
    for (int i = 0; i < 100; i++, usleep(10000))
        if (waitpid(pid, &status, WNOHANG) == pid) return WIFSIGNALED(status) && WTERMSIG(status) == sig;
    return false;
}

static const char *copy(const char *tail) {
    static char out[8][1024];
    static int next;
    char *to = out[next++];
    snprintf(to, 1024, "%s/%s", dir, tail);
    @autoreleasepool {
        NSString *at = @(to);
        assert([NSFileManager.defaultManager createDirectoryAtPath:at.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil]);
        assert([NSFileManager.defaultManager copyItemAtPath:@(self) toPath:at error:nil]);
    }
    return to;
}

int main(int argc, char **argv) {
    if (argc > 1) {
        if (strcmp(argv[1], "deaf") == 0) signal(SIGTERM, SIG_IGN);
        sleep(30); // ends by itself whatever happens
        return 0;
    }
    uint32_t n = sizeof self;
    assert(_NSGetExecutablePath(self, &n) == 0 && mkdtemp(dir));

    // Refused: this process, pid 0 and 1, root's, and anything whose start time does not match.
    assert(pulse_can_end((uint32_t)getpid(), start_of(getpid())) == PULSE_CANNOT_SELF);
    assert(pulse_can_end(0, 0) == PULSE_CANNOT_SYSTEM && pulse_can_end(1, start_of(1)) == PULSE_CANNOT_SYSTEM);

    pid_t a = child(self, "wait");
    uint64_t t = start_of(a);
    assert(pulse_alive((uint32_t)a, t) && pulse_can_end((uint32_t)a, t) == PULSE_CAN_END);
    assert(pulse_end((uint32_t)a, t + 1, 1) == PULSE_END_GONE && pulse_alive((uint32_t)a, t)); // a reused pid
    assert(pulse_end((uint32_t)a, t, 0) == PULSE_END_SENT);
    usleep(100000);
    assert(!pulse_alive((uint32_t)a, t)); // a zombie until waited for
    assert(ended_by(a, SIGTERM));
    assert(pulse_end((uint32_t)a, t, 1) == PULSE_END_GONE);

    pid_t deaf = child(self, "deaf");
    t = start_of(deaf);
    assert(pulse_end((uint32_t)deaf, t, 0) == PULSE_END_SENT);
    usleep(300000);
    assert(pulse_alive((uint32_t)deaf, t));
    assert(pulse_end((uint32_t)deaf, t, 1) == PULSE_END_SENT && ended_by(deaf, SIGKILL));

    // Helpers: what runs from inside the bundle, whoever started it. Nothing beside it.
    pid_t app = child(copy("One.app/Contents/MacOS/One"), "wait");
    pid_t in = child(copy("One.app/Contents/Frameworks/One Helper.app/Contents/MacOS/One Helper"), "wait");
    pid_t shell = child(copy("shell"), "wait");
    pid_t twin = child(copy("One.app.old/One"), "wait");
    pid_t two = child(copy("Two.app/Contents/MacOS/Two"), "wait");
    uint64_t at = start_of(app);
#define HELPER(of, of_t, p) pulse_is_helper((uint32_t)(of), of_t, (uint32_t)(p), start_of(p))
    assert(HELPER(app, at, in) == 1);
    assert(HELPER(app, at, app) == 0 && HELPER(app, at, shell) == 0 && HELPER(app, at, twin) == 0 && HELPER(app, at, two) == 0);
    assert(HELPER(in, start_of(in), app) == 0);   // a helper does not own its app
    assert(HELPER(shell, start_of(shell), app) == 0 && HELPER(app, at + 1, in) == 0);
    pid_t all[] = {app, in, shell, twin, two};
    for (size_t i = 0; i < 5; i++) assert(pulse_end((uint32_t)all[i], start_of(all[i]), 1) == PULSE_END_SENT && ended_by(all[i], SIGKILL));

    @autoreleasepool { [NSFileManager.defaultManager removeItemAtPath:@(dir) error:nil]; }
    puts("all ending tests passed");
}
