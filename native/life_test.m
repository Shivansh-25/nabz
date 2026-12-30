// Standalone test of life.m. The Mac is not put to sleep, nothing is opened, and the general clipboard and the
// app's preferences are not touched:
//   clang -fobjc-arc -Wall -Wextra native/life_test.m native/end.m -framework AppKit -framework IOKit -o life_test && ./life_test
#include "life.m"

#include <assert.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/sysctl.h>
#include <sys/wait.h>

#ifdef NDEBUG
#error "the tests are asserts"
#endif

#define S 1000000000ull

static uint64_t kernel_start(pid_t pid) {
    struct kinfo_proc k;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    size_t n = sizeof k;
    assert(sysctl(mib, 4, &k, &n, NULL, 0) == 0 && n == sizeof k);
    return (uint64_t)k.kp_proc.p_starttime.tv_sec * 1000000 + (uint64_t)k.kp_proc.p_starttime.tv_usec;
}

// ---- overnight -----------------------------------------------------------------------------------

static moment before, after;

static void test_night(void) {
    nabz_night n = {0};
    before = (moment){ .at_ns = 5 * S, .percent = 84, .count = 9 };
    after = (moment){ .at_ns = 5 * S + 27600 * S, .percent = 56, .count = 9 };
    used was[9] = { {90, 1, 100 * S}, {10, 1, 5 * S}, {20, 1, 5 * S}, {30, 1, 50 * S}, {40, 1, 0}, {50, 1, 0}, {60, 1, 0}, {70, 1, 0}, {80, 1, 0} };
    used is[9] = {
        {10, 1, 5 * S + 2 * S}, {20, 2, 500 * S},        // 20 was given to another process: not counted
        {30, 1, 40 * S},                                 // went backwards: not counted
        {40, 1, S - 1},                                  // under a second
        {50, 1, 7 * S}, {60, 1, 3 * S}, {70, 1, 9 * S}, {80, 1, S}, {90, 1, 161 * S},
    };
    memcpy(before.own, was, sizeof was);
    memcpy(after.own, is, sizeof is);
    compare(&before, &after, 77, &n);
    assert(n.slept_s == 27600 && n.woke_us == 77 && n.before == 84 && n.after == 56 && !n.on_power);
    assert(n.count == 6);
    uint32_t order[5] = {90, 70, 50, 60, 10};
    for (int i = 0; i < 5; i++) assert(n.ran[i].pid == order[i] && n.ran[i].start_us == 1);
    assert(n.ran[0].cpu_ns == 61 * S && n.ran[4].cpu_ns == 2 * S);

    // Under an hour leaves the last one standing; a full hour replaces it. Plugged in at either end counts.
    nabz_night kept_night = n;
    after.at_ns = before.at_ns + 3599 * S + S - 1;
    compare(&before, &after, 88, &n);
    assert(memcmp(&n, &kept_night, sizeof n) == 0);
    after.at_ns = before.at_ns + 3600 * S;
    after.on_power = 1;
    after.count = 0;
    compare(&before, &after, 88, &n);
    assert(n.slept_s == 3600 && n.woke_us == 88 && n.on_power && n.count == 0 && n.ran[0].pid == 0);
    after.at_ns = 0; // a clock that went back
    compare(&before, &after, 99, &n);
    assert(n.woke_us == 88);

    // The real noting, without sleeping: it finds this process with the sampler's start time, and is quick.
    static used own[OWN_MAX];
    for (volatile uint64_t i = 0; i < 200000000; i++) {}
    struct rusage mine;
    size_t count = note_own(own, OWN_MAX), me = 0;
    assert(getrusage(RUSAGE_SELF, &mine) == 0);
    while (me < count && own[me].pid != (uint32_t)getpid()) me++;
    assert(me < count && own[me].start_us == kernel_start(getpid()));
    double seconds = (double)(mine.ru_utime.tv_sec + mine.ru_stime.tv_sec) + (mine.ru_utime.tv_usec + mine.ru_stime.tv_usec) / 1e6;
    assert(own[me].cpu_ns / 1e9 > seconds * 0.8 && own[me].cpu_ns / 1e9 < seconds * 1.2); // ticks turned into ns
    uint32_t percent, on_power;
    note_battery(&percent, &on_power);
    assert(percent <= 100);
    uint64_t t = waking_ns();
    going_to_sleep();
    uint64_t took = waking_ns() - t;
    woke();
    nabz_last_night(&n);
    assert(n.woke_us == 0); // nobody slept
    printf("noted %zu own processes, battery %u%% (%s); going to sleep took %.1f ms; CPU %.3f s by rusage, %.3f s noted\n",
        count, percent, on_power ? "plugged in" : "on battery", took / 1e6, seconds, own[me].cpu_ns / 1e9);
}

// ---- unused apps, reveal, port, clipboard --------------------------------------------------------

static void test_small(void) {
    assert(unused_for(100 * S, 40 * S, nil, NO) == 60);             // never in front: since watching began
    assert(unused_for(100 * S, 40 * S, @(90 * S), NO) == 10);
    assert(unused_for(100 * S, 40 * S, @(10 * S), NO) == 60);       // at most since watching began
    assert(unused_for(100 * S, 40 * S, @(10 * S), YES) == 0);
    assert(unused_for(1 * S, 40 * S, @(90 * S), NO) == 0);
    assert(on_the_desk(NSApplicationActivationPolicyRegular, 500, @"com.example.editor"));
    assert(on_the_desk(NSApplicationActivationPolicyRegular, 500, nil));
    assert(!on_the_desk(NSApplicationActivationPolicyAccessory, 500, @"com.example.agent"));
    assert(!on_the_desk(NSApplicationActivationPolicyRegular, 500, @"com.apple.finder"));
    assert(!on_the_desk(NSApplicationActivationPolicyRegular, 500, @"local.nabz.monitor"));
    assert(!on_the_desk(NSApplicationActivationPolicyRegular, getpid(), nil));
    nabz_desk_app apps[256];
    nabz_watch_life();
    uint32_t n = nabz_desk(apps, 256);
    for (uint32_t i = 0; i < n; i++) assert(apps[i].start_us == kernel_start((pid_t)apps[i].pid) && apps[i].unused_s < 5);
    assert(nabz_desk(apps, 0) == 0);
    printf("desk: %u apps\n", n);

    assert([shown_for(@"/Applications/A.app/Contents/MacOS/A") isEqualToString:@"/Applications/A.app"]);
    assert([shown_for(@"/Applications/A.app/Contents/Frameworks/B.app/Contents/MacOS/B") isEqualToString:@"/Applications/A.app"]);
    assert([shown_for(@"/Applications/Phone.app/Wrapper/Phone.app/Phone") isEqualToString:@"/Applications/Phone.app"]);
    assert([shown_for(@"/opt/homebrew/bin/node") isEqualToString:@"/opt/homebrew/bin/node"]);
    assert([shown_for(@"/Users/x/my.app/node_modules/.bin/esbuild") isEqualToString:@"/Users/x/my.app/node_modules/.bin/esbuild"]);
    assert([shown_for(@"/tmp/thing.app") isEqualToString:@"/tmp/thing.app"]);
    assert(reveal_path((uint32_t)getpid(), kernel_start(getpid())).length);
    assert(!reveal_path((uint32_t)getpid(), kernel_start(getpid()) + 1) && !reveal_path(0, 0));
    assert(nabz_reveal((uint32_t)getpid(), 1) == 0); // refused, so no Finder window

    assert(!port_url(0) && !port_url(65536) && !port_url(UINT32_MAX));
    assert([port_url(1).absoluteString isEqualToString:@"http://localhost:1"]);
    assert([port_url(65535).absoluteString isEqualToString:@"http://localhost:65535"]);
    nabz_open_port(0); // nothing happens

    NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
    put_on(board, (const uint8_t *)"/usr/bin/x --caf\xc3\xa9 rest", 18);
    assert([[board stringForType:NSPasteboardTypeString] isEqualToString:@"/usr/bin/x --café"]);
    put_on(board, (const uint8_t *)"\xff\xfe", 2); // not text: what was there stays
    assert([[board stringForType:NSPasteboardTypeString] isEqualToString:@"/usr/bin/x --café"]);
    [board releaseGlobally];
}

int main(void) {
    @autoreleasepool {
        test_night();
        test_small();
    }
    puts("all life tests passed");
}
