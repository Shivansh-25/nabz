// The one contract between the native sampler and Blood. sample.blood mirrors these structs.
// Everything here only READS the system, except nabz_end, which the person has to ask for twice.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum {
    NABZ_MEASURED = 1,  // cpu_ns and mem are known
    NABZ_APP = 2,       // main executable of an .app bundle (not nested inside another .app)
    NABZ_ZOMBIE = 4,
    NABZ_COARSE = 8,    // figures came from ps (another user's process): mem is RSS, CPU steps by 10 ms
    NABZ_DISK = 16,     // disk_read and disk_write are known (never for other users' processes)
    NABZ_NET = 32,      // net_in and net_out are known
    NABZ_AWAKE = 64,    // holds a power assertion, at least 10 s old, that keeps the Mac or its screen awake
};
enum { NABZ_ROLE_NONE, NABZ_ROLE_TAB, NABZ_ROLE_GPU, NABZ_ROLE_NETWORK, NABZ_ROLE_STORAGE, NABZ_ROLE_AUDIO,
       NABZ_ROLE_VIDEO, NABZ_ROLE_UTILITY, NABZ_ROLE_EXTENSION, NABZ_ROLE_CRASH, NABZ_ROLE_XPC };

typedef struct {
    uint32_t pid, ppid;
    uint32_t resp;      // pid macOS holds responsible; 0 when unknown, own pid when it answers for itself
    uint32_t uid;
    uint64_t start_us;  // pid + start_us identifies a process; pids are reused
    uint64_t cpu_ns;    // user + system since start
    uint64_t cpu_at_ns; // monotonic time at which cpu_ns was read
    uint64_t mem;       // physical footprint, as Activity Monitor shows
    uint32_t threads, flags, role, name_len;
    uint8_t name[64];   // UTF-8, cut on a character boundary, no control characters
    uint64_t disk_read, disk_write; // bytes since start
    uint64_t energy_nj;             // CPU energy since start, 0 where the chip does not count it; known with NABZ_DISK
    uint64_t net_in, net_out;       // bytes since Nabz first looked; read at nabz_system.net_at_ns
    uint64_t wakeups;               // interrupt and idle wake-ups since start; known with NABZ_DISK
    uint32_t label_len, port_count; // port_count is all of them, ports holds the lowest eight
    uint16_t ports[8];              // TCP ports it listens on, ascending, each once. Own processes only
    uint32_t ports_any, pad;        // bit i: ports[i] listens on all interfaces, not only on this Mac
    uint8_t label[64];              // what a runtime runs, "my-shop" for a node process; empty when unknown. As name
} nabz_proc;           // 272 bytes
_Static_assert(sizeof(nabz_proc) == 272, "sample.blood mirrors this");

typedef struct {
    uint64_t at_ns;
    // Bytes. app + wired + compressed is "used", as in Activity Monitor. cached + free is the rest.
    uint64_t mem_total, mem_app, mem_wired, mem_compressed, mem_cached, mem_free, swap_used, swap_total;
    uint32_t pressure;  // kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical, 0 unknown
    uint32_t cores;
    float load1, load5, load15;
    uint32_t available; // kern.memorystatus_level: percent of memory the kernel can still hand out; 0 unknown
    // Whole machine, bytes since Nabz first looked. Physical drives and network ports only, so disk images,
    // VPN tunnels and loopback are not counted twice.
    uint64_t disk_read, disk_write, net_in, net_out;
    uint64_t net_at_ns;            // when the per-process network figures were read; 0 never
    uint64_t disk_free, disk_total; // startup volume, as Finder counts it; 0 unknown
    float watts;            // drawn from the battery now, below 0 while it charges; 0 unknown
    uint32_t battery;       // 0 no battery, 1 on battery, 2 plugged in, 3 plugged in and charging
    uint32_t charge;        // percent
    int32_t minutes;        // to empty, or to full while charging; -1 while macOS is still working it out
    uint32_t cycles, pad;
} nabz_system;

typedef struct {
    uint64_t busy, total; // cumulative ticks, widened past the kernel's 32-bit wrap
    uint32_t level;       // hw.perflevelN this core belongs to; 0 on uniform machines
    uint8_t kind[12];     // NUL-padded name of that level: "Super", "Performance", "Efficiency", or empty
} nabz_core;

// One reading. Returns the number of processes written, or -1. slow == 1 also permits the ps and nettop helpers;
// slow == 2 runs nettop each time instead of every 10 s, for when somebody looks at the network.
int32_t nabz_sample(nabz_system *sys, nabz_core *cores, size_t core_cap, nabz_proc *procs, size_t proc_cap, uint32_t slow);
// Executable path and arguments (NEVER the environment) of one process. Text is "path\0arg0 arg1 ...". 0 when gone.
int32_t nabz_detail(uint32_t pid, uint64_t start_us, uint8_t *out, size_t cap);
// Why this process keeps the Mac awake, in its own words. 0 when it does not, or gives no reason.
int32_t nabz_awake_reason(uint32_t pid, uint8_t *out, size_t cap);
// 0 while the app's window is minimised, hidden or fully covered.
uint32_t nabz_window_visible(void);
// The only calls that act on another process. See end.m for everything they refuse. Main thread.
enum { NABZ_END_SENT, NABZ_END_GONE, NABZ_END_REFUSED, NABZ_END_FAILED };
enum { NABZ_CAN_END, NABZ_CANNOT_SELF, NABZ_CANNOT_OTHER_USER, NABZ_CANNOT_SYSTEM, NABZ_CANNOT_GONE };
uint32_t nabz_can_end(uint32_t pid, uint64_t start_us);
// force == 0 asks politely: an app gets the same request as Cmd+Q, anything else SIGTERM. Otherwise SIGKILL.
uint32_t nabz_end(uint32_t pid, uint64_t start_us, uint32_t force);
// 1 when pid's program lies inside the .app bundle that app runs from, and pid may be ended. A shell in a
// terminal is no helper: its program lies elsewhere.
uint32_t nabz_is_helper(uint32_t app, uint64_t app_start_us, uint32_t pid, uint64_t start_us);
uint32_t nabz_alive(uint32_t pid, uint64_t start_us); // a zombie is not alive
void nabz_set_dock_icon(void);

/* Main thread, after the window opens: keep two full-size frames in memory, not three. */
void nabz_lean_window(void);

// menu.m. Closing the window hides it, frees its frames and puts Nabz in the menu bar.
// OPENING: draw one frame, then nabz_show_window. MENU_OPEN: somebody has the menu bar menu open.
// REDUCE_MOTION: as set in macOS, under Accessibility.
enum { NABZ_ACTIVE = 1, NABZ_CLOSED = 2, NABZ_OPENING = 4, NABZ_MENU_OPEN = 8, NABZ_REDUCE_MOTION = 16 };
void nabz_keep_window(void);
uint32_t nabz_window_state(void);
void nabz_show_window(void);
uint32_t nabz_chosen(void);      // pid clicked in the menu since last asked, or 0
uint32_t nabz_untouched_s(void); // seconds since anyone touched this Mac's keyboard or pointer. Needs no permission.
void nabz_relax(void);           // gives unused heap pages back
#define NABZ_SETTINGS 0xffffffffu // from nabz_chosen: Settings, not a process
#define NABZ_NIGHT 0xfffffffeu    // the overnight card
#define NABZ_APPS 0xfffffffdu     // Open apps
#define NABZ_UPDATE 0xfffffffcu   // "Update to 0.4.0…": opens the window on Settings
#define NABZ_RESTART 0xfffffffbu  // "Restart to update to 0.4.0": no window
// First line: the menu bar text. Then "name\tfigure\tthousandths\tnote" for a vital, "pid\tname\tfigure" for an app.
// Under Memory, one line of what it is made of: "parts", then "thousandths of total\tfigure" for App, Wired,
// Compressed and Cached, then the swap figure. "–" is unknown. A note on Memory means pressure.
// "status\ttag\twords\ttooltip\t" is a line of its own after Memory; tag is one of the numbers above, or a pid.
// An app row may have a fourth and fifth field: the tooltip, and "" ("pid\tname\tfigure\ttooltip\t").
// With dot, a round dot says the pressure (as in nabz_system): green, orange or red. The tooltip and VoiceOver
// say it in words.
void nabz_menu(const uint8_t *text, size_t len, uint32_t pressure, uint32_t dot);
void nabz_quit_on_close(uint32_t on);

// prefs.m. Kept in Nabz's own preferences. The login item is only touched when somebody asks for it.
int32_t nabz_pref(const uint8_t *key, size_t len, int32_t fallback);
void nabz_set_pref(const uint8_t *key, size_t len, int32_t value);
enum { NABZ_LOGIN_OFF, NABZ_LOGIN_ON, NABZ_LOGIN_ASK, NABZ_LOGIN_REFUSED };
uint32_t nabz_login(void);
uint32_t nabz_set_login(uint32_t on);
void nabz_watch_launch(void);        // before the window opens
uint32_t nabz_opened_at_login(void); // macOS started Nabz, not a person

// life.m. What goes on around the processes. Main thread only.
void nabz_watch_life(void);       // once, after the window opens: starts noting sleep, wake and which app is in front

// The last sleep of an hour or more. CPU time is of the person's own processes that ran before and after it.
typedef struct {
    uint64_t slept_s, woke_us;    // woke_us 0: nothing to tell
    uint32_t before, after;       // battery percent; 0 unknown
    uint32_t on_power, count;     // on_power: plugged in at sleep or at wake. count: how many ran at least a second
    struct { uint32_t pid, pad; uint64_t start_us, cpu_ns; } ran[5]; // most first
} nabz_night;
void nabz_last_night(nabz_night *out);

// Apps with a Dock icon, except Finder and Nabz. Returns how many.
typedef struct { uint32_t pid, unused_s; uint64_t start_us; } nabz_desk_app; // unused_s: since it was last in front, at most since Nabz started
uint32_t nabz_desk(nabz_desk_app *out, size_t cap);

void nabz_copy(const uint8_t *text, size_t len);
uint32_t nabz_reveal(uint32_t pid, uint64_t start_us); // its app or program in Finder. 0 when it could not
void nabz_open_port(uint32_t port);                    // http://localhost:port in the browser

// menu.m. This copy's version, "0.3.0", into out. Returns its length, 0 for a bare binary.
uint32_t nabz_version(uint8_t *out, size_t cap);
// end.m. Brings that app to the front, so that its own question (to save, say) is seen. 0 when it could not.
uint32_t nabz_show_app(uint32_t pid, uint64_t start_us);

// update.m. Nabz updating itself; main thread only, nothing here waits for the network or the disk. Only ever
// installs what the release key signed, and leaves a working Nabz whatever fails. See the top of update.m.
enum { NABZ_UPDATE_OFF, NABZ_UPDATE_TELL, NABZ_UPDATE_AUTO };
enum {
    NABZ_UPDATE_IDLE,        // nothing known: nothing was asked, or the mode is Off
    NABZ_UPDATE_CHECKING,
    NABZ_UPDATE_CURRENT,     // this is the newest
    NABZ_UPDATE_FOUND,       // version is newer; nabz_update_install fetches and installs it
    NABZ_UPDATE_DOWNLOADING, // percent; then checking and unpacking at 100
    NABZ_UPDATE_READY,       // checked and waiting: "Restart now", or a quiet moment
    NABZ_UPDATE_INSTALLING,  // Nabz is about to quit and open again
    NABZ_UPDATE_FAILED,      // why
    NABZ_UPDATE_CANNOT,      // version is newer, but this copy cannot replace itself: why, and offer the page
    NABZ_UPDATE_OFFLINE,
};
enum {
    NABZ_WHY_NONE,
    NABZ_WHY_OFFLINE,
    NABZ_WHY_SERVER,       // GitHub answered something else than hoped
    NABZ_WHY_SIGNATURE,    // the .sig is not signed by the release key
    NABZ_WHY_NOT_NEWER,    // signed, but not the version listed, or not newer than this
    NABZ_WHY_SIZE,
    NABZ_WHY_HASH,
    NABZ_WHY_IMAGE,        // the disk image could not be mounted
    NABZ_WHY_BUNDLE,       // what is in it failed a check
    NABZ_WHY_SPACE,        // could not be written; most often a full disk
    NABZ_WHY_CANCELLED,    // never shown
    NABZ_WHY_BUSY,         // another copy of Nabz is open, or is updating
    NABZ_WHY_SWAP,         // the two copies could not be exchanged
    NABZ_WHY_STAYED,       // Nabz did not quit to be replaced
    NABZ_WHY_DID_NOT_OPEN, // tried before: the new one did not open. nabz_update_install tries again
    // The rest come with CANNOT.
    NABZ_WHY_NOT_APP,      // a bare binary
    NABZ_WHY_TRANSLOCATED, // run by macOS from a hidden place: move it to Applications
    NABZ_WHY_READONLY,     // run from the disk image
    NABZ_WHY_PERMISSION,   // the folder or the app is not this person's to change
    NABZ_WHY_VOLUME,       // the disk cannot exchange two folders in one step
    NABZ_WHY_CHANGED,      // the app on disk is not the one running
    NABZ_WHY_NO_KEY,       // built without a release key
    NABZ_WHY_UNSIGNED,     // that release has no .sig
    NABZ_WHY_MACOS,        // that release needs a newer macOS
};
enum { NABZ_UPDATE_INTRODUCE = 1, NABZ_UPDATE_DISMISSED = 2 }; // INTRODUCE: say once that it updates itself
typedef struct {
    uint32_t state, why, percent, mode, flags, pad;
    uint8_t version[32]; // the newer version, "0.4.0", NUL-padded; empty when none is known
} nabz_update;           // 56 bytes
_Static_assert(sizeof(nabz_update) == 56, "sample.blood mirrors this");

void nabz_update_start(void);                // once, after the window opens
void nabz_update_state(nabz_update *out);
void nabz_update_set_mode(uint32_t mode);    // stored; a mode never chosen is AUTO, or what 0.2 was told
void nabz_update_check(void);                // "Check now", in any mode
void nabz_update_install(void);              // "Install now" and "Restart now"
void nabz_update_cancel(void);               // while checking or downloading
void nabz_update_quiet(void);                // the moment is quiet: install now if the mode is AUTO and one is ready
void nabz_update_introduced(void);           // INTRODUCE has been shown
void nabz_update_dismiss(void);              // "not now" for the version found: sets DISMISSED
void nabz_update_page(void);                 // the releases page in the browser
// Once, then 0: after a restart, "updated from X" or "rolled back from X", with X in out (32 bytes).
enum { NABZ_HAPPENED_NOTHING, NABZ_HAPPENED_UPDATED, NABZ_HAPPENED_ROLLED_BACK };
uint32_t nabz_update_happened(uint8_t *out, size_t cap);
// How this start should come up: not after an update, with the window open, or only in the menu bar.
enum { NABZ_RELAUNCH_NONE, NABZ_RELAUNCH_OPEN, NABZ_RELAUNCH_CLOSED };
uint32_t nabz_update_relaunch(void);
