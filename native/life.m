// What goes on around the processes: sleep, unused apps, the clipboard, new versions. Main thread only.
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

// ---- new versions --------------------------------------------------------------------------------

#define RELEASES_API @"https://api.github.com/repos/Shivansh-25/nabz/releases?per_page=10"
#define RELEASES_PAGE @"https://github.com/Shivansh-25/nabz/releases"
enum { ANSWER_MAX = 1 << 20, DAY_S = 86400 };

// Changed by the test only.
static NSUserDefaults *news_store;
static NSString *news_address = RELEASES_API, *news_own;

static BOOL news_wanted;
static NSURLSession *asking;
static NSTimer *hourly;

static NSUserDefaults *kept(void) { return news_store ?: NSUserDefaults.standardUserDefaults; }
static NSString *own_version(void) { return news_own ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]; }

// "v0.3", "0.3.1", "0.3-beta.1". Up to four numbers; anything else is no version. plain gets the numbers alone.
static BOOL version_of(id text, uint32_t out[4], NSString **plain) {
    if (![text isKindOfClass:NSString.class] || [text length] > 40) return NO;
    const char *s = [text UTF8String];
    if (!s || strlen(s) != [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return NO;
    if (*s == 'v' || *s == 'V') s++;
    const char *from = s;
    memset(out, 0, 4 * sizeof *out);
    for (int i = 0;; i++, s++) {
        int digits = 0;
        for (; *s >= '0' && *s <= '9' && digits < 7; s++, digits++) out[i] = out[i] * 10 + (uint32_t)(*s - '0');
        if (digits < 1 || digits > 6) return NO;
        if (*s != '.') break;
        if (i == 3) return NO;
    }
    const char *end = s;
    if (*s == '-') {
        size_t n = strspn(s + 1, "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-");
        if (n < 1 || n > 32) return NO;
        s += 1 + n;
    }
    if (*s) return NO;
    if (plain) *plain = [[NSString alloc] initWithBytes:from length:(NSUInteger)(end - from) encoding:NSUTF8StringEncoding];
    return YES;
}

// As numbers, so 0.10 is newer than 0.9. A part left out is 0.
static int compare_versions(const uint32_t a[4], const uint32_t b[4]) {
    for (int i = 0; i < 4; i++)
        if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
    return 0;
}

// GitHub's answer, taken as hostile. NO when it is not a list. best stays nil when the list has no release.
static BOOL newest_in(NSData *answer, NSString **best) {
    *best = nil;
    if (!answer.length || answer.length > ANSWER_MAX) return NO;
    id list = [NSJSONSerialization JSONObjectWithData:answer options:0 error:NULL];
    if (![list isKindOfClass:NSArray.class]) return NO;
    uint32_t most[4] = {0};
    for (id release in list) {
        if (![release isKindOfClass:NSDictionary.class]) continue;
        id draft = release[@"draft"];
        uint32_t v[4];
        NSString *plain = nil;
        if (![draft isKindOfClass:NSNumber.class] || [draft boolValue] || !version_of(release[@"tag_name"], v, &plain)) continue;
        if (!*best || compare_versions(v, most) > 0) {
            *best = plain;
            memcpy(most, v, sizeof most);
        }
    }
    return YES;
}

@interface NabzAnswer : NSObject <NSURLSessionDataDelegate>
@property(strong) NSMutableData *data;
@end
@implementation NabzAnswer
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))answer {
    BOOL fits = response.expectedContentLength <= ANSWER_MAX;
    answer(fits ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if (self.data.length + data.length > ANSWER_MAX) { [task cancel]; return; }
    [self.data appendData:data];
}
// One request a day, to the one address.
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))follow {
    follow(nil);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [session finishTasksAndInvalidate];
    if (session != asking) return; // turned off meanwhile
    asking = nil;
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)task.response;
    if (error || !news_wanted || ![response isKindOfClass:NSHTTPURLResponse.class] || response.statusCode != 200) return; // 304: what is stored stands
    NSString *best = nil;
    if (!newest_in(self.data, &best)) return;
    [kept() setObject:best forKey:@"newsLatest"]; // nil removes it: a release was withdrawn
    NSString *tag = [response valueForHTTPHeaderField:@"ETag"];
    [kept() setObject:tag.length <= 200 ? tag : nil forKey:@"newsETag"];
}
@end

// A day after the last try, whether it worked or not, and across restarts.
static BOOL due(double now) {
    double tried = [kept() doubleForKey:@"newsTried"];
    if (tried > now) { // the clock was set back: wait a day from here
        [kept() setDouble:now forKey:@"newsTried"];
        return NO;
    }
    return !(now - tried < DAY_S);
}

static void ask_if_due(void) {
    uint32_t v[4];
    // Without a version of its own, as a bare binary is, there is nothing to compare with.
    if (!news_wanted || asking || !version_of(own_version(), v, NULL) || !due(NSDate.date.timeIntervalSince1970)) return;
    [kept() setDouble:NSDate.date.timeIntervalSince1970 forKey:@"newsTried"]; // noted before anything can fail

    // Nothing is stored or sent along: no cookies, cache or passwords, and no word about this Mac.
    NSURLSessionConfiguration *how = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    how.HTTPCookieStorage = nil;
    how.HTTPShouldSetCookies = NO;
    how.URLCache = nil;
    how.URLCredentialStorage = nil;
    how.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    how.timeoutIntervalForRequest = 15;
    how.timeoutIntervalForResource = 30;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:news_address]];
    [request setValue:@"Nabz" forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"en" forHTTPHeaderField:@"Accept-Language"]; // left alone, it lists the person's languages
    NSString *tag = [kept() stringForKey:@"newsETag"];
    if (tag.length && tag.length <= 200) [request setValue:tag forHTTPHeaderField:@"If-None-Match"];

    NabzAnswer *answer = [NabzAnswer new];
    answer.data = [NSMutableData new];
    asking = [NSURLSession sessionWithConfiguration:how delegate:answer delegateQueue:NSOperationQueue.mainQueue];
    [[asking dataTaskWithRequest:request] resume];
}

void nabz_news_on(uint32_t on) {
    @autoreleasepool {
        if (news_wanted == (on != 0)) return;
        news_wanted = on != 0;
        if (!news_wanted) {
            [asking invalidateAndCancel];
            asking = nil;
            [hourly invalidate];
            hourly = nil;
            return;
        }
        // Looks once an hour whether a day has passed.
        hourly = [NSTimer scheduledTimerWithTimeInterval:3600 repeats:YES block:^(NSTimer *t) { (void)t; ask_if_due(); }];
        hourly.tolerance = 600;
        ask_if_due();
    }
}

// The stored version, when it is newer than this one and was not dismissed.
static NSString *news_to_tell(void) {
    uint32_t latest[4], own[4], put_away[4];
    NSString *plain = nil;
    if (!news_wanted || !version_of([kept() stringForKey:@"newsLatest"], latest, &plain) || !version_of(own_version(), own, NULL)) return nil;
    if (compare_versions(latest, own) <= 0) return nil;
    if (version_of([kept() stringForKey:@"newsDismissed"], put_away, NULL) && compare_versions(latest, put_away) <= 0) return nil;
    return plain;
}

int32_t nabz_news(uint8_t *out, size_t cap) {
    @autoreleasepool {
        const char *s = news_to_tell().UTF8String;
        size_t n = s ? strlen(s) : 0;
        if (!n || n > cap) return 0;
        memcpy(out, s, n);
        return (int32_t)n;
    }
}

void nabz_news_open(void) {
    @autoreleasepool { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:RELEASES_PAGE]]; } // never an address from the answer
}

void nabz_news_dismiss(void) {
    @autoreleasepool {
        NSString *latest = news_to_tell();
        if (latest) [kept() setObject:latest forKey:@"newsDismissed"];
    }
}
