// What goes on around the processes: sleep, unused apps, the clipboard. Main thread only.
#import <AppKit/AppKit.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/time.h>
#include <unistd.h>

#include "nabz.h"

// ---- overnight -----------------------------------------------------------------------------------

enum { OWN_MAX = 4096, LONG_SLEEP_S = 3600 };

typedef struct { uint32_t pid; uint64_t start_us, cpu_ns; } used;

// What is noted on the way into sleep, and compared with on the way out.
typedef struct {
    uint64_t at_ns;          // a clock that goes on while asleep and that nobody can set
    uint32_t percent, on_power;
    size_t count;
    used own[OWN_MAX];
} moment;

static moment asleep, awake;
static BOOL sleeping;
static nabz_night night;

static uint64_t to_ns(uint64_t ticks) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return ticks / tb.denom * tb.numer + ticks % tb.denom * tb.numer / tb.denom; // no intermediate overflow
}

static int by_pid(const void *a, const void *b) {
    uint32_t x = ((const used *)a)->pid, y = ((const used *)b)->pid;
    return x < y ? -1 : x > y;
}

// pid and start time together, or 0. Start time as the sampler has it.
static uint64_t start_of(pid_t pid) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) != sizeof info) return 0;
    return info.pbi_start_tvsec * 1000000 + info.pbi_start_tvusec;
}

// The person's own processes and the CPU time each has used since it started.
static size_t note_own(used *out, size_t cap) {
    static pid_t pids[2 * OWN_MAX];
    int bytes = proc_listpids(PROC_UID_ONLY, getuid(), pids, sizeof pids);
    size_t count = 0;
    for (int i = 0; i < bytes / (int)sizeof *pids && count < cap; i++) {
        struct rusage_info_v0 r;
        uint64_t start = pids[i] > 0 ? start_of(pids[i]) : 0;
        if (!start || proc_pid_rusage(pids[i], RUSAGE_INFO_V0, (rusage_info_t *)&r) != 0) continue;
        out[count++] = (used){ (uint32_t)pids[i], start, to_ns(r.ri_user_time + r.ri_system_time) }; // mach ticks
    }
    return count;
}

static void note_battery(uint32_t *percent, uint32_t *on_power) {
    *percent = 0;
    *on_power = 1; // a Mac without a battery
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (!info) return;
    CFStringRef from = IOPSGetProvidingPowerSourceType(info);
    *on_power = !from || !CFEqual(from, CFSTR(kIOPSBatteryPowerValue));
    NSArray *list = CFBridgingRelease(IOPSCopyPowerSourcesList(info));
    for (id source in list) {
        NSDictionary *about = (__bridge NSDictionary *)IOPSGetPowerSourceDescription(info, (__bridge CFTypeRef)source);
        if (![about[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType]) continue;
        double now = [about[@kIOPSCurrentCapacityKey] doubleValue], full = [about[@kIOPSMaxCapacityKey] doubleValue];
        if (full > 0 && now >= 0) *percent = (uint32_t)MIN(100 * now / full + 0.5, 100);
    }
    CFRelease(info);
}

// A short sleep says nothing and leaves the last long one standing. after->own is sorted here.
static void compare(moment *before, moment *after, uint64_t woke_us, nabz_night *out) {
    uint64_t slept = after->at_ns > before->at_ns ? (after->at_ns - before->at_ns) / 1000000000 : 0;
    if (slept < LONG_SLEEP_S) return;
    nabz_night told = { .slept_s = slept, .woke_us = woke_us, .before = before->percent, .after = after->percent,
        .on_power = before->on_power || after->on_power };
    qsort(before->own, before->count, sizeof *before->own, by_pid);
    for (size_t i = 0; i < after->count; i++) {
        used now = after->own[i];
        const used *then = bsearch(&now, before->own, before->count, sizeof now, by_pid);
        // Another start time is another process that was given the same number.
        if (!then || then->start_us != now.start_us || now.cpu_ns < then->cpu_ns) continue;
        uint64_t ran = now.cpu_ns - then->cpu_ns;
        if (ran < 1000000000) continue;
        told.count++;
        for (int k = 0; k < 5; k++) { // most first
            if (ran <= told.ran[k].cpu_ns) continue;
            memmove(&told.ran[k + 1], &told.ran[k], (size_t)(4 - k) * sizeof *told.ran);
            told.ran[k].pid = now.pid;
            told.ran[k].pad = 0;
            told.ran[k].start_us = now.start_us;
            told.ran[k].cpu_ns = ran;
            break;
        }
    }
    *out = told;
}

static void note(moment *m) {
    m->at_ns = to_ns(mach_continuous_time());
    m->count = note_own(m->own, OWN_MAX);
    note_battery(&m->percent, &m->on_power);
}

// Both take a few milliseconds, so the Mac is not held up.
static void going_to_sleep(void) {
    if (sleeping) return; // no wake was heard: the first note covers the whole stretch
    sleeping = YES;
    note(&asleep);
}

static void woke(void) {
    if (!sleeping) return;
    sleeping = NO;
    note(&awake);
    struct timeval wall;
    gettimeofday(&wall, NULL);
    compare(&asleep, &awake, (uint64_t)wall.tv_sec * 1000000 + (uint64_t)wall.tv_usec, &night);
}

void nabz_last_night(nabz_night *out) { *out = night; }

// ---- unused apps ---------------------------------------------------------------------------------

// A clock that stands still while the Mac sleeps: a night asleep is not a night of leaving an app unused.
static uint64_t waking_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static uint64_t watching_since;
static NSMutableDictionary<NSNumber *, NSNumber *> *in_front_at; // pid -> when it was last in front, or was launched

static uint32_t unused_for(uint64_t now, uint64_t since, NSNumber *last, BOOL in_front) {
    if (in_front) return 0;
    uint64_t from = MAX(since, last.unsignedLongLongValue);
    uint64_t s = now > from ? (now - from) / 1000000000 : 0;
    return s > UINT32_MAX ? UINT32_MAX : (uint32_t)s;
}

static void begin_counting(void) {
    if (watching_since) return;
    watching_since = waking_ns();
    in_front_at = [NSMutableDictionary new];
}

static void heard(NSNotificationName name, void (^then)(NSRunningApplication *app)) {
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *n) {
        then(n.userInfo[NSWorkspaceApplicationKey]);
    }];
}

void nabz_watch_life(void) {
    static BOOL watching;
    if (watching) return;
    watching = YES;
    begin_counting();
    heard(NSWorkspaceWillSleepNotification, ^(NSRunningApplication *app) { (void)app; going_to_sleep(); });
    heard(NSWorkspaceDidWakeNotification, ^(NSRunningApplication *app) { (void)app; woke(); });
    void (^now_in_front)(NSRunningApplication *) = ^(NSRunningApplication *app) {
        if (app) in_front_at[@(app.processIdentifier)] = @(waking_ns());
    };
    // Leaving the front is the moment that counts. Arriving is noted too, in case the leaving is missed.
    heard(NSWorkspaceDidActivateApplicationNotification, now_in_front);
    heard(NSWorkspaceDidDeactivateApplicationNotification, now_in_front);
    heard(NSWorkspaceDidLaunchApplicationNotification, now_in_front);
    heard(NSWorkspaceDidTerminateApplicationNotification, ^(NSRunningApplication *app) {
        if (app) [in_front_at removeObjectForKey:@(app.processIdentifier)];
    });
}

static BOOL on_the_desk(NSApplicationActivationPolicy policy, pid_t pid, NSString *bundle) {
    return policy == NSApplicationActivationPolicyRegular && pid > 0 && pid != getpid()
        && ![bundle isEqualToString:@"com.apple.finder"] && ![bundle isEqualToString:@"local.nabz.monitor"];
}

uint32_t nabz_desk(nabz_desk_app *out, size_t cap) {
    @autoreleasepool {
        begin_counting();
        NSWorkspace *workspace = NSWorkspace.sharedWorkspace;
        pid_t front = workspace.frontmostApplication.processIdentifier;
        uint64_t now = waking_ns();
        uint32_t count = 0;
        for (NSRunningApplication *app in workspace.runningApplications) {
            pid_t pid = app.processIdentifier;
            if (count >= cap) break;
            if (app.terminated || !on_the_desk(app.activationPolicy, pid, app.bundleIdentifier)) continue;
            uint64_t start = start_of(pid);
            if (!start) continue;
            out[count++] = (nabz_desk_app){ (uint32_t)pid, unused_for(now, watching_since, in_front_at[@(pid)], pid == front), start };
        }
        return count;
    }
}

// ---- small comforts ------------------------------------------------------------------------------

static void put_on(NSPasteboard *board, const uint8_t *text, size_t len) {
    NSString *words = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
    if (!words) return; // better to leave what was there
    [board clearContents];
    [board setString:words forType:NSPasteboardTypeString];
}

void nabz_copy(const uint8_t *text, size_t len) {
    @autoreleasepool { put_on(NSPasteboard.generalPasteboard, text, len); }
}

// The outermost bundle a program lies in, else the program. A folder that merely ends in ".app" is no bundle.
static NSString *shown_for(NSString *program) {
    NSArray<NSString *> *parts = program.pathComponents;
    for (NSUInteger i = 1; i + 2 < parts.count; i++)
        if ([parts[i] hasSuffix:@".app"] && ([parts[i + 1] isEqualToString:@"Contents"] || [parts[i + 1] isEqualToString:@"Wrapper"]))
            return [NSString pathWithComponents:[parts subarrayWithRange:NSMakeRange(0, i + 1)]];
    return program;
}

// nil when the process is gone, or its number now belongs to another.
static NSString *reveal_path(uint32_t pid, uint64_t start_us) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (!nabz_alive(pid, start_us) || proc_pidpath((int)pid, path, sizeof path) <= 0 || !nabz_alive(pid, start_us)) return nil;
    NSString *program = [NSString stringWithUTF8String:path];
    return program ? shown_for(program) : nil;
}

uint32_t nabz_reveal(uint32_t pid, uint64_t start_us) {
    @autoreleasepool {
        NSString *path = reveal_path(pid, start_us);
        if (!path || access(path.fileSystemRepresentation, F_OK) != 0) return 0; // removed while it ran
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:path isDirectory:NO] ]];
        return 1;
    }
}

static NSURL *port_url(uint32_t port) {
    if (port < 1 || port > 65535) return nil;
    return [NSURL URLWithString:[NSString stringWithFormat:@"http://localhost:%u", port]];
}

void nabz_open_port(uint32_t port) {
    @autoreleasepool {
        NSURL *url = port_url(port);
        if (url) [NSWorkspace.sharedWorkspace openURL:url];
    }
}
