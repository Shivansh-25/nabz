// Standalone test of life.m. The Mac is not put to sleep, nothing is opened, the general clipboard and the
// app's preferences are not touched, and the requests go to a server inside this program:
//   clang -fobjc-arc -Wall -Wextra native/life_test.m native/end.m -framework AppKit -framework IOKit -o life_test && ./life_test
#include "life.m"

#include <arpa/inet.h>
#include <assert.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <sys/socket.h>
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

// ---- versions and answers ------------------------------------------------------------------------

static int order(NSString *a, NSString *b) {
    uint32_t x[4], y[4];
    assert(version_of(a, x, NULL) && version_of(b, y, NULL));
    return compare_versions(x, y);
}

static NSString *best_of(NSString *json) {
    NSString *best = nil;
    BOOL list = newest_in([json dataUsingEncoding:NSUTF8StringEncoding], &best);
    return !list ? @"no list" : best ?: @"none";
}

static void test_versions(void) {
    assert(order(@"0.10", @"0.9") > 0 && order(@"v0.2", @"0.2.0") == 0 && order(@"V1", @"0.99.99.99") > 0);
    assert(order(@"0.2.1", @"0.2") > 0 && order(@"0.3-beta.1", @"0.3") == 0);
    uint32_t v[4];
    for (NSString *bad in @[ @"", @"v", @"1.", @".1", @"1..2", @"1.2.3.4.5", @"1234567", @"-1", @"+1", @" 1", @"1 ", @"1.0\n", @"0.3<b>", @"1-", @"latest",
             @"1.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", @"١.٢", @"0x10", @"1e9" ]) assert(!version_of(bad, v, NULL));
    unichar nul[] = {'1', 0, '2'};
    assert(!version_of([NSString stringWithCharacters:nul length:3], v, NULL));
    assert(!version_of(nil, v, NULL) && !version_of(@3, v, NULL) && !version_of(NSNull.null, v, NULL));
    NSString *plain = nil;
    assert(version_of(@"v0.3-rc.2", v, &plain) && [plain isEqualToString:@"0.3"]);

    assert([best_of(@"[]") isEqualToString:@"none"]);
    assert([best_of(@"[{\"tag_name\":\"v0.9\",\"draft\":false},{\"tag_name\":\"v0.10\",\"draft\":false,\"prerelease\":true},{\"tag_name\":\"v9\",\"draft\":true}]") isEqualToString:@"0.10"]);
    assert([best_of(@"[1,null,\"x\",[],{},{\"tag_name\":5,\"draft\":false},{\"tag_name\":\"2\"},{\"tag_name\":\"3\",\"draft\":null},{\"tag_name\":\"4\",\"draft\":\"false\"},{\"tag_name\":null,\"draft\":false}]") isEqualToString:@"none"]);
    for (NSString *bad in @[ @"", @"{", @"{}", @"3", @"\"v9\"", @"{\"message\":\"rate limit\"}", @"[{\"tag_name\":\"v9\",\"draft\":false}", @"<html>" ])
        assert([best_of(bad) isEqualToString:@"no list"]);
    NSString *deep = [@"" stringByPaddingToLength:500000 withString:@"[" startingAtIndex:0];
    assert([best_of(deep) isEqualToString:@"no list"]);
    deep = [deep stringByAppendingString:[@"" stringByPaddingToLength:500000 withString:@"]" startingAtIndex:0]];
    assert([best_of(deep) isEqualToString:@"no list"]);
    NSString *huge = [NSString stringWithFormat:@"[{\"tag_name\":\"v9\",\"draft\":false,\"body\":\"%@\"}]", [@"" stringByPaddingToLength:ANSWER_MAX withString:@"a" startingAtIndex:0]];
    assert([best_of(huge) isEqualToString:@"no list"]);
    uint8_t junk[] = {'[', '"', 0xff, 0xfe, '"', ']'};
    NSString *best = nil;
    assert(!newest_in([NSData dataWithBytes:junk length:sizeof junk], &best) && !newest_in(nil, &best));
    assert([best_of(@"[{\"tag_name\":\"99999999999999999999\",\"draft\":false},{\"tag_name\":\"0.4\",\"draft\":false}]") isEqualToString:@"0.4"]);
}

// ---- asking, against a server inside this program ------------------------------------------------

static int listening;
static char reply[ANSWER_MAX + 4096], heard_request[8192];
static size_t reply_len;
static volatile int requests;

static void *serve(void *unused) {
    (void)unused;
    for (;;) {
        int c = accept(listening, NULL, NULL);
        if (c < 0) return NULL;
        size_t n = 0;
        ssize_t got;
        while (n < sizeof heard_request - 1 && (got = read(c, heard_request + n, sizeof heard_request - 1 - n)) > 0) {
            n += (size_t)got;
            heard_request[n] = 0;
            if (strstr(heard_request, "\r\n\r\n")) break;
        }
        requests++;
        for (size_t sent = 0; sent < reply_len;) {
            ssize_t w = write(c, reply + sent, reply_len - sent);
            if (w <= 0) break;
            sent += (size_t)w;
        }
        close(c);
    }
}

static void answer_with(const char *status, const char *headers, const char *body) {
    reply_len = (size_t)snprintf(reply, sizeof reply, "HTTP/1.1 %s\r\nContent-Length: %zu\r\nConnection: close\r\n%s\r\n%s", status, strlen(body), headers, body);
}

static void settle(void) {
    for (int i = 0; i < 500 && asking; i++) [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(!asking);
}

static void a_day_later(void) { [news_store setDouble:NSDate.date.timeIntervalSince1970 - DAY_S - 1 forKey:@"newsTried"]; }

static NSString *told(void) {
    uint8_t out[64];
    int32_t n = nabz_news(out, sizeof out);
    return [[NSString alloc] initWithBytes:out length:(NSUInteger)n encoding:NSUTF8StringEncoding];
}

static void ask_again(void) { a_day_later(); ask_if_due(); settle(); }

static void test_news(void) {
    signal(SIGPIPE, SIG_IGN);
    listening = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in at = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t len = sizeof at;
    assert(bind(listening, (struct sockaddr *)&at, sizeof at) == 0 && listen(listening, 4) == 0 && getsockname(listening, (struct sockaddr *)&at, &len) == 0);
    pthread_t server;
    assert(pthread_create(&server, NULL, serve, NULL) == 0);
    assert([RELEASES_API isEqualToString:news_address] && [news_address hasPrefix:@"https://api.github.com/"]);
    news_address = [NSString stringWithFormat:@"http://127.0.0.1:%d/releases", ntohs(at.sin_port)];
    NSString *suite = [NSString stringWithFormat:@"nabz-life-test.%d", getpid()];
    news_store = [[NSUserDefaults alloc] initWithSuiteName:suite];
    news_own = @"0.2.0";

    // Off: nothing is asked and nothing is told, whatever is stored.
    [news_store setObject:@"9.9" forKey:@"newsLatest"];
    ask_if_due();
    nabz_news_on(0);
    assert(!asking && !hourly && requests == 0 && told().length == 0 && ![news_store objectForKey:@"newsTried"]);
    [news_store removeObjectForKey:@"newsLatest"];

    answer_with("200 OK", "ETag: \"abc\"\r\nSet-Cookie: id=1\r\n", "[{\"tag_name\":\"v0.10\",\"draft\":false},{\"tag_name\":\"v0.9\",\"draft\":false}]");
    nabz_news_on(1);
    nabz_news_on(1);
    settle();
    assert(requests == 1 && hourly && [told() isEqualToString:@"0.10"]);
    printf("request sent:\n%s", heard_request);
    assert(strstr(heard_request, "\r\nUser-Agent: Nabz\r\n") && strstr(heard_request, "\r\nAccept-Language: en\r\n"));
    assert(!strstr(heard_request, "Cookie") && !strstr(heard_request, "If-None-Match") && !strstr(heard_request, "Authorization"));
    uint8_t small[2];
    assert(nabz_news(small, sizeof small) == 0);

    // Not twice in a day, also after being turned off and on, as across a restart.
    ask_if_due();
    nabz_news_on(0);
    assert(told().length == 0);
    nabz_news_on(1);
    settle();
    assert(requests == 1 && [told() isEqualToString:@"0.10"]);

    // Unchanged: the tag goes along, the cookie does not, and what is stored stands.
    answer_with("304 Not Modified", "ETag: \"abc\"\r\n", "");
    ask_again();
    assert(requests == 2 && strstr(heard_request, "\r\nIf-None-Match: \"abc\"\r\n") && !strstr(heard_request, "Cookie") && [told() isEqualToString:@"0.10"]);

    // Failures change nothing and are not tried again for a day.
    const char *bad[][2] = { {"403 Forbidden", "{\"message\":\"rate limit\"}"}, {"500 Oh", "[]"}, {"200 OK", "<html>"} };
    for (int i = 0; i < 3; i++) {
        answer_with(bad[i][0], "ETag: \"no\"\r\n", bad[i][1]);
        ask_again();
        ask_if_due();
        assert(!asking && requests == 3 + i && [told() isEqualToString:@"0.10"] && [[news_store stringForKey:@"newsETag"] isEqualToString:@"\"abc\""]);
    }
    // A redirect is not followed.
    answer_with("301 Moved", "Location: /elsewhere\r\n", "");
    ask_again();
    assert(requests == 6 && [told() isEqualToString:@"0.10"]);
    // Too big, said outright and not said.
    static char big[ANSWER_MAX + 100];
    memset(big, ' ', sizeof big - 1);
    memcpy(big, "[{\"tag_name\":\"v8\",\"draft\":false}]", 33);
    answer_with("200 OK", "", big);
    ask_again();
    assert([told() isEqualToString:@"0.10"]);
    reply_len = (size_t)snprintf(reply, sizeof reply, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n%s", big);
    ask_again();
    assert(requests == 8 && [told() isEqualToString:@"0.10"]);
    // Nobody there.
    NSString *good = news_address;
    news_address = @"http://127.0.0.1:1/";
    ask_again();
    assert([told() isEqualToString:@"0.10"]);
    news_address = good;

    // Dismissed stays dismissed; a later one is told again.
    nabz_news_dismiss();
    assert(told().length == 0);
    answer_with("200 OK", "", "[{\"tag_name\":\"v0.10.0\",\"draft\":false}]");
    ask_again();
    assert(told().length == 0 && ![news_store objectForKey:@"newsETag"]);
    answer_with("200 OK", "", "[{\"tag_name\":\"v0.11-beta\",\"draft\":false}]");
    ask_again();
    assert([told() isEqualToString:@"0.11"]);
    news_own = @"0.11.0"; // updated by hand
    assert(told().length == 0);
    news_own = @"0.2.0";
    answer_with("200 OK", "", "[]"); // withdrawn
    ask_again();
    assert(told().length == 0 && ![news_store objectForKey:@"newsLatest"]);

    // A clock set back waits a day, and asks nothing meanwhile.
    int so_far = requests;
    [news_store setDouble:NSDate.date.timeIntervalSince1970 + 100 * DAY_S forKey:@"newsTried"];
    ask_if_due();
    assert(!asking && requests == so_far && [news_store doubleForKey:@"newsTried"] <= NSDate.date.timeIntervalSince1970);

    // Without a version of its own, nothing is asked.
    news_own = @"";
    a_day_later();
    ask_if_due();
    assert(!asking && requests == so_far);
    news_own = @"0.2.0";

    // Turned off while asking: the answer is dropped.
    answer_with("200 OK", "", "[{\"tag_name\":\"v5\",\"draft\":false}]");
    a_day_later();
    ask_if_due();
    nabz_news_on(0);
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    assert(!asking && !hourly && ![news_store objectForKey:@"newsLatest"]);

    close(listening);
    [news_store removePersistentDomainForName:suite];
    [news_store synchronize];
    unlink([NSString stringWithFormat:@"%@/Library/Preferences/%@.plist", NSHomeDirectory(), suite].fileSystemRepresentation);
}

int main(void) {
    @autoreleasepool {
        test_night();
        test_small();
        test_versions();
        test_news();
    }
    puts("all life tests passed");
}
