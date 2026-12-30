// Standalone test of release.h and update.m. Nothing is installed, the app's preferences and caches are not
// touched, and the requests go to a server inside this program. Twice: as the app is built, then as a test
// build, which alone may talk to 127.0.0.1 and so runs the network tests.
//   for d in "" -DNABZ_UPDATE_TEST; do clang -std=c23 -fobjc-arc -Wall -Wextra $d native/update_test.m \
//     -framework AppKit -framework Security -o update_test && ./update_test || break; done
// The whole path, with real bundles, is scripts/update-e2e.sh.
#include "update.m"

#include <arpa/inet.h>
#include <assert.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <sys/socket.h>

// The usual assert cannot take the commas of an array or a message.
#undef assert
#define assert(...) ((__VA_ARGS__) ? (void)0 : __assert_rtn(__func__, __FILE_NAME__, __LINE__, #__VA_ARGS__))

uint32_t nabz_window_state(void) { return NABZ_CLOSED; }
uint32_t nabz_login(void) { return NABZ_LOGIN_OFF; }
uint32_t nabz_set_login(uint32_t on) { return on; }

static NSData *bytes(NSString *s) { return [s dataUsingEncoding:NSUTF8StringEncoding]; }

// ---- a key pair that lives only in this program ---------------------------------------------------

static SecKeyRef new_key(NSString **public_base64) {
    NSDictionary *how = @{ (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom, (id)kSecAttrKeySizeInBits: @256 };
    SecKeyRef key = SecKeyCreateRandomKey((__bridge CFDictionaryRef)how, NULL);
    SecKeyRef half = SecKeyCopyPublicKey(key);
    *public_base64 = [CFBridgingRelease(SecKeyCopyExternalRepresentation(half, NULL)) base64EncodedStringWithOptions:0];
    CFRelease(half);
    return key;
}

static NSData *signed_by(SecKeyRef key, NSData *text) {
    NSData *signature = CFBridgingRelease(SecKeyCreateSignature(key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256, (__bridge CFDataRef)text, NULL));
    NSMutableData *all = [text mutableCopy];
    [all appendData:bytes([NSString stringWithFormat:@"signature %@\n", [signature base64EncodedStringWithOptions:0]])];
    return all;
}

static NSString *string_of(NSData *d) { return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]; }
static NSString *const SUM = @"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

static void test_versions(void) {
    uint32_t v[4], w[4];
    assert(newer(@"0.10", @"0.9") && newer(@"1", @"0.99.99.99") && newer(@"0.2.1", @"0.2"));
    assert(!newer(@"0.2", @"0.2.0") && !newer(@"0.2.0", @"0.2") && !newer(@"0.1.9", @"0.2") && !newer(nil, @"1") && !newer(@"1", nil));
    assert(version_of(@"999999.999999.999999.999999", v) && version_of(@"0.0", w) && compare_versions(v, w) > 0);
    for (NSString *bad in @[ @"", @"v", @"v1", @"1.", @".1", @"1..2", @"1.2.3.4.5", @"1234567", @"-1", @"+1", @" 1", @"1 ", @"1.0\n", @"0.3<b>",
             @"1-", @"1.0-beta", @"latest", @"١.٢", @"0x10", @"1e9", @"1/..", @"1.0.0.0000000000000000000000000000" ]) assert(!version_of(bad, v));
    unichar nul[] = {'1', 0, '2'};
    assert(!version_of([NSString stringWithCharacters:nul length:3], v));
    assert(!version_of(nil, v) && !version_of((NSString *)@3, v) && !version_of((NSString *)NSNull.null, v));
}

static void test_signature(void) {
    NSString *mine, *theirs;
    SecKeyRef key = new_key(&mine), other = new_key(&theirs);
    NSData *text = release_text(@"0.4.0", 1234567, SUM), *good = signed_by(key, text);
    NabzRelease *r = release_from(good, mine);
    assert(r && [r.version isEqualToString:@"0.4.0"] && r.size == 1234567 && [r.sha256 isEqualToString:SUM]);

    assert(!release_from(good, theirs) && !release_from(signed_by(other, text), mine));
    assert(!release_from(good, @NABZ_RELEASE_KEY)); // the placeholder refuses everything
    for (NSString *no_key in @[ @"", @"AAAA", @"not base64", [mine substringFromIndex:4] ]) assert(!release_from(good, no_key));

    // Each field altered after signing.
    NSString *whole = string_of(good);
    NSArray *changes = @[ @[ @"Nabz update 1", @"Nabz update 2" ], @[ @"version 0.4.0", @"version 0.5.0" ], @[ @"version 0.4.0", @"version 0.4" ],
        @[ @"size 1234567", @"size 1234568" ], @[ @"sha256 0", @"sha256 1" ], @[ @"signature M", @"signature N" ] ];
    for (NSArray *c in changes) {
        NSString *changed = [whole stringByReplacingOccurrencesOfString:c[0] withString:c[1]];
        assert(![changed isEqualToString:whole] && !release_from(bytes(changed), mine));
    }
    // Every byte of it changed, one at a time, and cut off at every length.
    for (NSUInteger i = 0; i < good.length; i++) {
        NSMutableData *bad = [good mutableCopy];
        ((uint8_t *)bad.mutableBytes)[i] ^= 1;
        NabzRelease *got = release_from(bad, mine);
        // Bits that base64 does not read may differ; what was signed may not.
        assert(!got || (i > text.length && [got.version isEqualToString:@"0.4.0"] && got.size == 1234567 && [got.sha256 isEqualToString:SUM]));
        assert(!release_from([good subdataWithRange:NSMakeRange(0, i)], mine));
    }
    // Added to, rewritten, or huge.
    for (NSString *bad in @[ [whole stringByAppendingString:@"\n"], [whole stringByAppendingString:@"x"], [@"\n" stringByAppendingString:whole],
             [whole stringByReplacingOccurrencesOfString:@"\n" withString:@"\r\n"], [whole stringByAppendingString:whole] ]) assert(!release_from(bytes(bad), mine));
    NSMutableData *huge = [good mutableCopy];
    huge.length = NABZ_SIG_MAX + 1;
    assert(!release_from(huge, mine) && !release_from([NSData data], mine) && !release_from(nil, mine));
    uint8_t nonsense[] = {0xff, 0xfe, '\n', '\n', '\n', '\n', '\n'};
    assert(!release_from([NSData dataWithBytes:nonsense length:sizeof nonsense], mine));

    // Signed, but not as this writes it: still refused.
    NSString *head = @"Nabz update 1\n", *sum = [NSString stringWithFormat:@"sha256 %@\n", SUM];
    for (NSString *fields in @[ @"version 0.4.0\nsize 01\n", @"version 0.4.0\nsize 0\n", @"version 0.4.0\nsize -1\n", @"version 0.4.0\nsize 1 \n",
             @"version 0.4.0\nsize 9999999999\n", @"version 0.4.0\nsize 67108865\n", @"version 0.4.0-beta\nsize 1\n", @"version v1\nsize 1\n",
             @"size 1\nversion 0.4.0\n", @"version  0.4.0\nsize 1\n" ])
        assert(!release_from(signed_by(key, bytes([NSString stringWithFormat:@"%@%@%@", head, fields, sum])), mine));
    assert(release_from(signed_by(key, release_text(@"1", NABZ_DMG_MAX, SUM)), mine));
    assert(!release_from(signed_by(key, release_text(@"1", 1, SUM.uppercaseString)), mine));
    assert(!release_from(signed_by(key, release_text(@"1", 1, [SUM substringFromIndex:2])), mine));

    // Older and equal are authentic, and are turned down by the version alone.
    for (NSString *v in @[ @"0.2.0", @"0.2", @"0.1.9" ]) {
        r = release_from(signed_by(key, release_text(v, 1, SUM)), mine);
        assert(r && !newer(r.version, @"0.2.0"));
    }

    // The hash of a file, and a file that is too large.
    NSString *path = cache(@"hashed");
    assert([@"abc" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:NULL]);
    int fd = open(path.fileSystemRepresentation, O_RDWR);
    uint64_t size = 0;
    assert([sha256_of(fd, &size) isEqualToString:@"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"] && size == 3);
    assert(ftruncate(fd, NABZ_DMG_MAX + 1) == 0 && !sha256_of(fd, &size));
    close(fd);
    unlink(path.fileSystemRepresentation);
    CFRelease(key);
    CFRelease(other);
}

static void test_addresses(void) {
    for (NSString *good in @[ @"https://github.com/a/b", @"https://release-assets.githubusercontent.com/x?sig=1", @"https://objects.githubusercontent.com/x" ])
        assert(allowed_url([NSURL URLWithString:good]));
    for (NSString *bad in @[ @"http://github.com/a", @"https://github.com.evil.example/a", @"https://evilgithub.com/a", @"https://api.github.com/a",
             @"https://user@github.com/a", @"https://github.com:444/a", @"https://github.com:443/a", @"https://GitHub.com/a", @"file:///etc/passwd",
             @"ftp://github.com/a", @"https://raw.githubusercontent.com/a", @"https://githubusercontent.com/a", @"http://localhost/a" ])
        assert(!allowed_url([NSURL URLWithString:bad]));
#ifdef NABZ_UPDATE_TEST
    assert(allowed_url([NSURL URLWithString:@"http://127.0.0.1:8000/a"]) && !allowed_url([NSURL URLWithString:@"http://10.0.0.1/a"]));
    assert(strcmp(test_mark, "NABZ-TEST-BUILD") == 0);
#else
    assert(!allowed_url([NSURL URLWithString:@"http://127.0.0.1:8000/a"]) && !allowed_url([NSURL URLWithString:@"https://127.0.0.1/a"]));
#endif
    assert([RELEASES_API hasPrefix:@"https://api.github.com/"] && [RELEASES_FILES hasPrefix:@"https://github.com/"]);
    assert([file_url(@"v0.4.0", @"0.4.0", @".sig") hasSuffix:@"/v0.4.0/Nabz-0.4.0.dmg.sig"]);
}

// ---- what GitHub says ----------------------------------------------------------------------------

static NSString *best_of(NSString *json) {
    NSString *version, *tag, *file;
    if (!newest_in(bytes(json), &version, &tag, &file)) return @"no list";
    return version ? [NSString stringWithFormat:@"%@|%@|%@", version, tag, file ?: @"-"] : @"none";
}

static NSString *release(NSString *tag, BOOL draft, NSArray<NSString *> *names) {
    NSMutableArray *assets = [NSMutableArray new];
    for (NSString *n in names) [assets addObject:@{ @"name": n, @"browser_download_url": @"https://evil.example/x" }];
    NSDictionary *d = @{ @"tag_name": tag, @"draft": @(draft), @"prerelease": @YES, @"assets": assets };
    return string_of([NSJSONSerialization dataWithJSONObject:d options:0 error:NULL]);
}

static void test_answers(void) {
    NSArray *both = @[ @"Nabz-0.10.0.dmg", @"Nabz-0.10.0.dmg.sig", @"Nabz-0.10.0.dmg.sha256" ];
    assert([best_of(@"[]") isEqualToString:@"none"]);
    NSString *list = [NSString stringWithFormat:@"[%@,%@,%@,%@]", release(@"v0.9", NO, @[]), release(@"v0.10", NO, both),
        release(@"v9", YES, @[]), release(@"v0.11-beta", NO, @[])];
    assert([best_of(list) isEqualToString:@"0.10|v0.10|0.10.0"]); // "pre-release" counts, drafts and suffixed tags do not
    // The .sig must be of that version, and have its image beside it.
    for (NSArray *names in @[ @[ @"Nabz-0.10.0.dmg.sig" ], @[ @"Nabz-0.10.0.dmg" ], @[ @"Nabz-0.9.dmg", @"Nabz-0.9.dmg.sig" ],
             @[ @"Other-0.10.dmg", @"Other-0.10.dmg.sig" ], @[ @"Nabz-.dmg.sig", @"Nabz-.dmg" ], @[ @"Nabz-../x.dmg.sig", @"Nabz-../x.dmg" ] ])
        assert([best_of([NSString stringWithFormat:@"[%@]", release(@"0.10", NO, names)]) isEqualToString:@"0.10|0.10|-"]);
    assert([best_of(@"[1,null,\"x\",[],{},{\"tag_name\":5,\"draft\":false},{\"tag_name\":\"2\"},{\"tag_name\":\"3\",\"draft\":null},{\"tag_name\":\"4\",\"draft\":\"false\"},{\"tag_name\":null,\"draft\":false}]") isEqualToString:@"none"]);
    assert([best_of(@"[{\"tag_name\":\"2\",\"draft\":false,\"assets\":{}},{\"tag_name\":\"1\",\"draft\":false,\"assets\":[1,{},{\"name\":2}]}]") isEqualToString:@"2|2|-"]);
    assert([best_of(@"[{\"tag_name\":\"99999999999999999999\",\"draft\":false},{\"tag_name\":\"0.4\",\"draft\":false},{\"tag_name\":\"v../../x\",\"draft\":false}]") isEqualToString:@"0.4|0.4|-"]);
    for (NSString *bad in @[ @"", @"{", @"{}", @"3", @"\"v9\"", @"{\"message\":\"rate limit\"}", @"[{\"tag_name\":\"v9\",\"draft\":false}", @"<html>" ])
        assert([best_of(bad) isEqualToString:@"no list"]);
    NSString *deep = [@"" stringByPaddingToLength:500000 withString:@"[" startingAtIndex:0];
    assert([best_of(deep) isEqualToString:@"no list"]);
    deep = [deep stringByAppendingString:[@"" stringByPaddingToLength:500000 withString:@"]" startingAtIndex:0]];
    assert([best_of(deep) isEqualToString:@"no list"]);
    NSString *huge = [NSString stringWithFormat:@"[{\"tag_name\":\"v9\",\"draft\":false,\"body\":\"%@\"}]", [@"" stringByPaddingToLength:ANSWER_MAX withString:@"a" startingAtIndex:0]];
    assert([best_of(huge) isEqualToString:@"no list"]);
    NSString *v, *t, *f;
    uint8_t junk[] = {'[', '"', 0xff, 0xfe, '"', ']'};
    assert(!newest_in([NSData dataWithBytes:junk length:sizeof junk], &v, &t, &f) && !newest_in(nil, &v, &t, &f));
}

static void test_mode(void) {
    BOOL untouched;
    struct { id updates, news; uint32_t mode; BOOL untouched; } cases[] = {
        { nil, nil, NABZ_UPDATE_AUTO, YES }, { nil, @1, NABZ_UPDATE_TELL, NO }, { nil, @0, NABZ_UPDATE_OFF, NO },
        { nil, @7, NABZ_UPDATE_OFF, NO }, { nil, @"1", NABZ_UPDATE_OFF, NO }, { @0, nil, NABZ_UPDATE_OFF, NO }, { @1, @0, NABZ_UPDATE_TELL, NO },
        { @2, @0, NABZ_UPDATE_AUTO, NO }, { @9, nil, NABZ_UPDATE_AUTO, YES }, { @"x", @1, NABZ_UPDATE_TELL, NO },
    };
    for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
        [kept() setObject:cases[i].updates forKey:@"updates"];
        [kept() setObject:cases[i].news forKey:@"news"];
        assert(chosen_mode(&untouched) == cases[i].mode && untouched == cases[i].untouched);
    }
    [kept() removeObjectForKey:@"updates"];
    [kept() removeObjectForKey:@"news"];
}

static void test_places(void) {
    assert([staging_for(@"/Applications/Nabz.app") isEqualToString:[NSString stringWithFormat:@"/Applications/.Nabz.app.update-%u", getuid()]]);
    assert(cannot_replace() == NABZ_WHY_NOT_APP); // this program is in no bundle
    // A link where the staging folder belongs is left alone, with what it points to.
    NSString *app = cache(@"Fake.app"), *elsewhere = cache(@"precious");
    assert(private_folder(elsewhere) && symlink(elsewhere.fileSystemRepresentation, staging_for(app).fileSystemRepresentation) == 0);
    remove_staging(app);
    assert(there(elsewhere) && there(staging_for(app)));
    unlink(staging_for(app).fileSystemRepresentation);
    assert(private_folder(staging_for(app)));
    remove_staging(app);
    remove_staging(nil);
    assert(!there(staging_for(app)));
    rmdir(elsewhere.fileSystemRepresentation);
}

#ifdef NABZ_UPDATE_TEST
// ---- the network, against a server inside this program -------------------------------------------

static int listening, port;
static char reply[ANSWER_MAX + 4096], second[4096], heard_request[8192];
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
        const char *out = strstr(heard_request, "GET /onward ") ? second : reply;
        size_t len = out == second ? strlen(second) : reply_len;
        for (size_t sent = 0; sent < len;) {
            ssize_t w = write(c, out + sent, len - sent);
            if (w <= 0) break;
            sent += (size_t)w;
        }
        close(c);
    }
}

static void answer_with(const char *status, const char *headers, const char *body) {
    reply_len = (size_t)snprintf(reply, sizeof reply, "HTTP/1.1 %s\r\nContent-Length: %zu\r\nConnection: close\r\n%s\r\n%s", status, strlen(body), headers, body);
}

static uint32_t get(uint64_t limit, BOOL follow, int fd, NSString **body) {
    NabzFetch *f = [NabzFetch new];
    f->fd = fd;
    f->limit = limit;
    f->follow = follow;
    f->data = [NSMutableData new];
    uint32_t why = fetch([NSString stringWithFormat:@"http://127.0.0.1:%d/file", port], f, job);
    if (body) *body = string_of(f->data);
    return why;
}

static void test_fetch(void) {
    NSString *body = nil;
    answer_with("200 OK", "Set-Cookie: id=1\r\n", "hello");
    assert(get(5, NO, -1, &body) == NABZ_WHY_NONE && [body isEqualToString:@"hello"]);
    printf("request sent:\n%s", heard_request);
    assert(strstr(heard_request, "\r\nUser-Agent: Nabz\r\n") && strstr(heard_request, "\r\nAccept-Language: en\r\n"));
    assert(get(5, NO, -1, NULL) == NABZ_WHY_NONE);
    assert(!strstr(heard_request, "Cookie") && !strstr(heard_request, "Authorization"));
    assert(get(4, NO, -1, NULL) == NABZ_WHY_SIZE);
    reply_len = (size_t)snprintf(reply, sizeof reply, "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n%s", "no length is said, and it is too long");
    assert(get(5, NO, -1, &body) == NABZ_WHY_SIZE && body.length <= 5);
    for (NSString *status in @[ @"404 Not Found", @"403 Forbidden", @"500 Oh", @"204 No Content", @"304 Not Modified", @"206 Partial Content" ]) {
        answer_with(status.UTF8String, "", "");
        assert(get(100, NO, -1, NULL) == NABZ_WHY_SERVER);
    }
    // Redirects: only where allowed, and only when asked to follow.
    snprintf(second, sizeof second, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\nonward");
    answer_with("302 Found", "Location: /onward\r\n", "");
    assert(get(100, YES, -1, &body) == NABZ_WHY_NONE && [body isEqualToString:@"onward"]);
    int before = requests;
    assert(get(100, NO, -1, NULL) == NABZ_WHY_SERVER && requests == before + 1);
    for (NSString *away in @[ @"http://10.255.255.1/x", @"https://evil.example/x", @"http://localhost:1/x", @"file:///etc/passwd" ]) {
        answer_with("302 Found", [NSString stringWithFormat:@"Location: %@\r\n", away].UTF8String, "");
        before = requests;
        assert(get(100, YES, -1, NULL) == NABZ_WHY_SERVER && requests == before + 1);
    }
    answer_with("302 Found", "Location: /file\r\n", ""); // round and round
    before = requests;
    assert(get(100, YES, -1, NULL) == NABZ_WHY_SERVER && requests - before <= 5);
    // Into a file; one that cannot be written counts as no room.
    NSString *path = cache(@"got");
    answer_with("200 OK", "", "into a file");
    int fd = open(path.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
    assert(get(100, NO, fd, NULL) == NABZ_WHY_NONE && lseek(fd, 0, SEEK_END) == 11);
    close(fd);
    fd = open(path.fileSystemRepresentation, O_RDONLY);
    assert(get(100, NO, fd, NULL) == NABZ_WHY_SPACE);
    close(fd);
    unlink(path.fileSystemRepresentation);
    // Dropped before it starts.
    NabzFetch *f = [NabzFetch new];
    f->fd = -1;
    before = requests;
    assert(fetch([NSString stringWithFormat:@"http://127.0.0.1:%d/", port], f, job + 1) == NABZ_WHY_CANCELLED && requests == before);
    NabzFetch *g = [NabzFetch new];
    g->fd = -1;
    assert(fetch(@"http://127.0.0.1:1/", g, job) == NABZ_WHY_OFFLINE);
}

// ---- checking ------------------------------------------------------------------------------------

static void settle(void) {
    double until = uptime() + 10;
    do [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    while ((checking || told.state == NABZ_UPDATE_CHECKING) && uptime() < until);
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    assert(!checking);
}
static nabz_update state(void) {
    nabz_update s;
    nabz_update_state(&s);
    return s;
}
static void a_day_later(void) { [kept() setDouble:wall() - DAY_S - 1 forKey:@"updateTried"]; }
static void forget_gap(void) { asked_at = -ASK_GAP_S; }
static BOOL is(uint32_t what, NSString *version) {
    nabz_update s = state();
    return s.state == what && [@((char *)s.version) isEqualToString:version];
}

static void listed(NSString *tag, BOOL with_sig) {
    NSString *v = [tag substringFromIndex:1];
    NSArray *names = with_sig ? @[ [NSString stringWithFormat:@"Nabz-%@.dmg", v], [NSString stringWithFormat:@"Nabz-%@.dmg.sig", v] ] : @[];
    answer_with("200 OK", "", [NSString stringWithFormat:@"[%@]", release(tag, NO, names)].UTF8String);
}

static void test_checking(void) {
    api_url = [NSString stringWithFormat:@"http://127.0.0.1:%d/releases", port];
    // Off: no request at all, whatever is stored.
    [kept() setInteger:0 forKey:@"updates"];
    [kept() setObject:@"9.9" forKey:@"updateVersion"];
    [kept() setObject:@"v9.9" forKey:@"updateTag"];
    int before = requests;
    nabz_update_start();
    nabz_update_quiet();
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    assert(requests == before && !hourly && is(NABZ_UPDATE_IDLE, @"") && !(state().flags & NABZ_UPDATE_INTRODUCE));

    // Check now works in Off, once per gap; "tell" behaviour: found, nothing downloaded.
    listed(@"v0.10.0", YES);
    nabz_update_check();
    nabz_update_check();
    settle();
    assert(requests == before + 1 && !hourly);
    // This test is no app bundle, so it cannot replace itself, and says so.
    assert(is(NABZ_UPDATE_CANNOT, @"0.10.0") && state().why == NABZ_WHY_NOT_APP);
    nabz_update_check(); // too soon after the last
    assert(requests == before + 1 && !checking);

    // Not twice a day by itself; after a day, again.
    nabz_update_set_mode(NABZ_UPDATE_TELL);
    settle();
    assert(hourly);
    before = requests;
    ask(NO);
    assert(!checking && requests == before);
    a_day_later();
    ask(NO);
    ask(NO); // one at a time
    settle();
    assert(requests == before + 1 && is(NABZ_UPDATE_CANNOT, @"0.10.0"));

    // "Not now" is per version.
    assert(!(state().flags & NABZ_UPDATE_DISMISSED));
    nabz_update_dismiss();
    assert(state().flags & NABZ_UPDATE_DISMISSED);
    listed(@"v0.11.0", YES);
    a_day_later();
    ask(NO);
    settle();
    assert(is(NABZ_UPDATE_CANNOT, @"0.11.0") && !(state().flags & NABZ_UPDATE_DISMISSED));

    // A release without a .sig is told of, and not installed.
    listed(@"v0.12.0", NO);
    forget_gap();
    nabz_update_check();
    settle();
    assert(is(NABZ_UPDATE_CANNOT, @"0.12.0") && state().why == NABZ_WHY_UNSIGNED);
    nabz_update_install();
    settle();
    assert(is(NABZ_UPDATE_CANNOT, @"0.12.0") && !preparing && !installing);

    // Failures say so and leave what was found, which survives a restart.
    const char *bad[][2] = { {"403 Forbidden", "{\"message\":\"rate limit\"}"}, {"500 Oh", "[]"}, {"200 OK", "<html>"}, {"302 Found", ""} };
    for (int i = 0; i < 4; i++) {
        answer_with(bad[i][0], "Location: /onward\r\n", bad[i][1]);
        forget_gap();
        before = requests;
        nabz_update_check();
        settle();
        assert(state().state == NABZ_UPDATE_FAILED && state().why == NABZ_WHY_SERVER && requests == before + 1);
        assert([found isEqualToString:@"0.12.0"]);
    }
    NSString *good = api_url;
    api_url = @"http://127.0.0.1:1/";
    forget_gap();
    nabz_update_check();
    settle();
    assert(state().state == NABZ_UPDATE_OFFLINE && state().why == NABZ_WHY_OFFLINE);
    api_url = good;
    found = found_tag = found_file = nil;
    recall_found();
    assert([found isEqualToString:@"0.12.0"] && [found_tag isEqualToString:@"v0.12.0"] && !found_file);
    // Stored values are not believed as they stand.
    for (NSArray *stored in @[ @[ @"0.12.0", @"../x", @"0.12.0" ], @[ @"0.12.0", @"v0.13", @"0.12.0" ], @[ @"0.12.0", @"v0.12.0", @"../../x" ], @[ @"0.2.0", @"v0.2.0", @"0.2.0" ] ]) {
        found = found_tag = found_file = nil;
        [kept() setObject:stored[0] forKey:@"updateVersion"];
        [kept() setObject:stored[1] forKey:@"updateTag"];
        [kept() setObject:stored[2] forKey:@"updateFile"];
        recall_found();
        assert(!found);
    }

    // The newest is this one, or the release was withdrawn.
    listed(@"v0.2.0", YES);
    forget_gap();
    nabz_update_check();
    settle();
    assert(is(NABZ_UPDATE_CURRENT, @"") && !found && ![kept() objectForKey:@"updateVersion"]);
    answer_with("200 OK", "", "[]");
    forget_gap();
    nabz_update_check();
    settle();
    assert(is(NABZ_UPDATE_CURRENT, @""));

    // A clock set back waits a day, and asks nothing meanwhile.
    before = requests;
    [kept() setDouble:wall() + 100 * DAY_S forKey:@"updateTried"];
    ask(NO);
    assert(!checking && requests == before && [kept() doubleForKey:@"updateTried"] <= wall());

    // Cancelled, or turned off, while asking: the answer is dropped.
    listed(@"v5.0", YES);
    forget_gap();
    nabz_update_check();
    nabz_update_cancel();
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    assert(!checking && !found && is(NABZ_UPDATE_IDLE, @""));
    a_day_later();
    ask(NO);
    nabz_update_set_mode(NABZ_UPDATE_OFF);
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    assert(!checking && !hourly && !found && is(NABZ_UPDATE_IDLE, @"") && ![kept() objectForKey:@"updateVersion"]);

    // Introduced once, only to whoever never chose.
    [kept() removeObjectForKey:@"updates"];
    [kept() removeObjectForKey:@"updatesTold"];
    mode = chosen_mode(&untouched_mode);
    assert(state().flags & NABZ_UPDATE_INTRODUCE);
    nabz_update_introduced();
    assert(!(state().flags & NABZ_UPDATE_INTRODUCE));

    // Nothing happened here, and nothing is said twice.
    uint8_t out[32];
    assert(nabz_update_happened(out, sizeof out) == 0);
    happened = NABZ_HAPPENED_UPDATED;
    happened_version = @"0.2.0";
    assert(nabz_update_happened(out, 3) == 0);
    assert(nabz_update_happened(out, sizeof out) == NABZ_HAPPENED_UPDATED && !strcmp((char *)out, "0.2.0"));
    assert(nabz_update_happened(out, sizeof out) == 0);
}
#endif

int main(void) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        char folder[] = "/tmp/nabz-update-test.XXXXXX";
        assert(mkdtemp(folder));
        cache_override = @(folder);
        // A suite named by a path is kept in that file: nothing of it reaches ~/Library/Preferences.
        NSString *suite = [cache_override stringByAppendingPathComponent:@"defaults"];
        store = [[NSUserDefaults alloc] initWithSuiteName:suite];
        info_override = @{ @"CFBundleIdentifier": @"local.nabz.updatetest", @"CFBundleName": @"Nabz", @"CFBundleExecutable": @"Nabz", @"CFBundleShortVersionString": @"0.2.0" };

        test_versions();
        test_signature();
        test_addresses();
        test_answers();
        test_mode();
        test_places();
#ifdef NABZ_UPDATE_TEST
        listening = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in at = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
        socklen_t len = sizeof at;
        assert(bind(listening, (struct sockaddr *)&at, sizeof at) == 0 && listen(listening, 8) == 0 && getsockname(listening, (struct sockaddr *)&at, &len) == 0);
        port = ntohs(at.sin_port);
        pthread_t server;
        assert(pthread_create(&server, NULL, serve, NULL) == 0);
        test_fetch();
        test_checking();
        close(listening);
        puts("all update tests passed (test build, with the network)");
#else
        puts("all update tests passed (as the app is built)");
#endif
        [store removePersistentDomainForName:suite];
        [store synchronize];
        [NSFileManager.defaultManager removeItemAtPath:cache_override error:NULL];
    }
}
