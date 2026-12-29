// Ending a process. Everything else in Pulse only reads.
#import <AppKit/AppKit.h>
#include <errno.h>
#include <libproc.h>
#include <signal.h>
#include <string.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "pulse.h"

static bool look_up(uint32_t pid, uint64_t start_us, struct kinfo_proc *k) {
    if (pid == 0 || pid > INT32_MAX) return false;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)pid};
    size_t n = sizeof *k;
    if (sysctl(mib, 4, k, &n, NULL, 0) != 0 || n != sizeof *k || (uint32_t)k->kp_proc.p_pid != pid) return false;
    uint64_t start = (uint64_t)k->kp_proc.p_starttime.tv_sec * 1000000 + (uint64_t)k->kp_proc.p_starttime.tv_usec;
    return start == start_us && k->kp_proc.p_stat != SZOMB;
}

uint32_t pulse_alive(uint32_t pid, uint64_t start_us) {
    struct kinfo_proc k;
    return look_up(pid, start_us, &k);
}

uint32_t pulse_can_end(uint32_t pid, uint64_t start_us) {
    struct kinfo_proc k;
    if (pid == (uint32_t)getpid()) return PULSE_CANNOT_SELF;
    if (pid <= 1) return PULSE_CANNOT_SYSTEM;
    if (!look_up(pid, start_us, &k)) return PULSE_CANNOT_GONE;
    // Even when run as root, Pulse only touches what the person at the screen started.
    if (geteuid() == 0 || k.kp_eproc.e_ucred.cr_uid != getuid() || k.kp_eproc.e_pcred.p_ruid != getuid()) return PULSE_CANNOT_OTHER_USER;
    // Ending these logs the person out or takes the session down with it.
    static const char *const session[] = {"loginwindow", "launchd", "WindowServer", "UserEventAgent", "cfprefsd", "distnoted", "tccd", "secd"};
    for (size_t i = 0; i < sizeof session / sizeof *session; i++)
        if (strncmp(k.kp_proc.p_comm, session[i], MAXCOMLEN) == 0) return PULSE_CANNOT_SYSTEM;
    return PULSE_CAN_END;
}

uint32_t pulse_is_helper(uint32_t app, uint64_t app_start_us, uint32_t pid, uint64_t start_us) {
    char own[PROC_PIDPATHINFO_MAXSIZE], other[PROC_PIDPATHINFO_MAXSIZE];
    if (pid == app || !pulse_alive(app, app_start_us) || pulse_can_end(pid, start_us) != PULSE_CAN_END) return 0;
    if (proc_pidpath((int)app, own, sizeof own) <= 0 || proc_pidpath((int)pid, other, sizeof other) <= 0) return 0;
    // The app must be the bundle's own main program, or a helper would claim its siblings.
    char *main = strstr(own, ".app/Contents/MacOS/");
    if (!main || strchr(main + strlen(".app/Contents/MacOS/"), '/')) return 0;
    size_t bundle = (size_t)(main - own) + strlen(".app/");
    return strncmp(own, other, bundle) == 0;
}

uint32_t pulse_end(uint32_t pid, uint64_t start_us, uint32_t force) {
    @autoreleasepool {
        uint32_t can = pulse_can_end(pid, start_us);
        if (can == PULSE_CANNOT_GONE) return PULSE_END_GONE;
        if (can != PULSE_CAN_END) return PULSE_END_REFUSED;
        if (!force) {
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
            // Only apps a person can switch to answer a quit request. Helpers that merely look like apps get SIGTERM.
            if (app && !app.terminated && app.activationPolicy != NSApplicationActivationPolicyProhibited)
                return [app terminate] ? PULSE_END_SENT : PULSE_END_FAILED;
        }
        // Checked again right before the signal: a pid can be reused while AppKit was answering.
        if (!pulse_alive(pid, start_us)) return PULSE_END_GONE;
        if (kill((pid_t)pid, force ? SIGKILL : SIGTERM) == 0) return PULSE_END_SENT;
        return errno == ESRCH ? PULSE_END_GONE : PULSE_END_FAILED;
    }
}
