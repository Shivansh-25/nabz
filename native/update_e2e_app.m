// The smallest app that updates itself, for scripts/update-e2e.sh. Built as a test build of update.m, with the
// bundle id local.nabz.updatetest: it is never Nabz. What a version does is said in its Info.plist
// (NabzBehaviour: normal, crash, hang, quits); how a run goes, in update-test.plist beside the app. It writes
// what it sees to app.log there.
#import <AppKit/AppKit.h>
#include <fcntl.h>
#include <signal.h>

#include "nabz.h"

static NSString *folder, *version;
static NSDictionary *config;

uint32_t nabz_window_state(void) { return [config[@"closed"] boolValue] ? NABZ_CLOSED : 0; }

#ifdef SAN_LOG
// The apps are opened by macOS, with no environment of ours: the sanitizers are told from inside.
const char *__asan_default_options(void) { return "log_path=" SAN_LOG ":abort_on_error=0:exitcode=99"; }
const char *__ubsan_default_options(void) { return "log_path=" SAN_LOG ":halt_on_error=1:print_stacktrace=1"; }
#endif

static void say(NSString *what) {
    NSString *path = config[@"log"] ?: [folder stringByAppendingPathComponent:@"app.log"];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0600);
    if (fd < 0) return;
    dprintf(fd, "%d v=%s %s\n", getpid(), version.UTF8String, what.UTF8String);
    close(fd);
}

int main(void) {
    @autoreleasepool {
        folder = NSBundle.mainBundle.bundlePath.stringByDeletingLastPathComponent;
        version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        config = [NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"update-test.plist"]];
        NSString *behaviour = [NSBundle.mainBundle objectForInfoDictionaryKey:@"NabzBehaviour"];
        say([NSString stringWithFormat:@"started relaunch=%u", nabz_update_relaunch()]);
        if ([behaviour isEqualToString:@"crash"]) raise(SIGKILL); // dies at once, with no crash report to click away
        if ([behaviour isEqualToString:@"hang"]) for (;;) pause();

        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        dispatch_async(dispatch_get_main_queue(), ^{ nabz_update_start(); });
        __block NSString *last = nil;
        [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *t) {
            (void)t;
            nabz_update s;
            nabz_update_state(&s);
            NSString *now = [NSString stringWithFormat:@"state=%u why=%u found=%s mode=%u flags=%u", s.state, s.why, (char *)s.version, s.mode, s.flags];
            if (![now isEqualToString:last]) say(last = now);
            static BOOL progressed;
            if (s.state == NABZ_UPDATE_DOWNLOADING && s.percent > 0 && s.percent < 100 && !progressed) {
                progressed = YES;
                say([NSString stringWithFormat:@"progress %u", s.percent]);
            }
            uint8_t from[32];
            uint32_t happened = nabz_update_happened(from, sizeof from);
            if (happened) say([NSString stringWithFormat:@"happened=%u %s", happened, (char *)from]);
            NSString *command = [folder stringByAppendingPathComponent:@"command"];
            NSString *order = [NSString stringWithContentsOfFile:command encoding:NSUTF8StringEncoding error:NULL];
            if (order) {
                unlink(command.fileSystemRepresentation);
                say([@"told to " stringByAppendingString:order]);
                if ([order hasPrefix:@"install"]) nabz_update_install();
                if ([order hasPrefix:@"check"]) nabz_update_check();
                if ([order hasPrefix:@"cancel"]) nabz_update_cancel();
                if ([order hasPrefix:@"quit"]) [NSApp terminate:nil];
            }
            if (![config[@"quiet"] isEqual:@"NO"]) nabz_update_quiet();
        }];
        if ([behaviour isEqualToString:@"quits"]) // a person who quits it a second after the update
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [app terminate:nil]; });
        [app run];
    }
}
