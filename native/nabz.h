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
} nabz_proc;           // 168 bytes
_Static_assert(sizeof(nabz_proc) == 168, "sample.blood mirrors this");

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
enum { NABZ_ACTIVE = 1, NABZ_CLOSED = 2, NABZ_OPENING = 4 }; // OPENING: draw one frame, then nabz_show_window
void nabz_keep_window(void);
uint32_t nabz_window_state(void);
void nabz_show_window(void);
uint32_t nabz_chosen(void);      // pid clicked in the menu since last asked, or 0
uint32_t nabz_untouched_s(void); // seconds since anyone touched this Mac's keyboard or pointer. Needs no permission.
void nabz_relax(void);           // gives unused heap pages back
#define NABZ_SETTINGS 0xffffffffu // from nabz_chosen: Settings, not a process
// First line: the menu bar text. Then "name\tfigure\tthousandths\tnote" for a vital, "pid\tname\tfigure" for an app.
// Under Memory, one line of what it is made of: "parts", then "thousandths of total\tfigure" for App, Wired,
// Compressed and Cached, then the swap figure. "–" is unknown. A note on Memory means pressure.
void nabz_menu(const uint8_t *text, size_t len, uint32_t pressure); // pressure as in NabzSystem: the dot's colour
void nabz_quit_on_close(uint32_t on);

// prefs.m. Kept in Nabz's own preferences. The login item is only touched when somebody asks for it.
int32_t nabz_pref(const uint8_t *key, size_t len, int32_t fallback);
void nabz_set_pref(const uint8_t *key, size_t len, int32_t value);
enum { NABZ_LOGIN_OFF, NABZ_LOGIN_ON, NABZ_LOGIN_ASK, NABZ_LOGIN_REFUSED };
uint32_t nabz_login(void);
uint32_t nabz_set_login(uint32_t on);
void nabz_watch_launch(void);        // before the window opens
uint32_t nabz_opened_at_login(void); // macOS started Nabz, not a person
