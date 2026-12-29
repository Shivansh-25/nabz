// The one contract between the native sampler and Blood. sample.blood mirrors these structs.
// Everything here only READS the system, except pulse_end, which the person has to ask for twice.
#pragma once
#include <stddef.h>
#include <stdint.h>

enum {
    PULSE_MEASURED = 1,  // cpu_ns and mem are known
    PULSE_APP = 2,       // main executable of an .app bundle (not nested inside another .app)
    PULSE_ZOMBIE = 4,
    PULSE_COARSE = 8,    // figures came from ps (another user's process): mem is RSS, CPU steps by 10 ms
    PULSE_DISK = 16,     // disk_read and disk_write are known (never for other users' processes)
    PULSE_NET = 32,      // net_in and net_out are known
};
enum { PULSE_ROLE_NONE, PULSE_ROLE_TAB, PULSE_ROLE_GPU, PULSE_ROLE_NETWORK, PULSE_ROLE_STORAGE, PULSE_ROLE_AUDIO,
       PULSE_ROLE_VIDEO, PULSE_ROLE_UTILITY, PULSE_ROLE_EXTENSION, PULSE_ROLE_CRASH, PULSE_ROLE_XPC };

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
    uint64_t energy_nj;             // CPU energy since start, 0 where the chip does not count it; known with PULSE_DISK
    uint64_t net_in, net_out;       // bytes since Pulse first looked; read at pulse_system.net_at_ns
} pulse_proc;           // 168 bytes
_Static_assert(sizeof(pulse_proc) == 168, "sample.blood mirrors this");

typedef struct {
    uint64_t at_ns;
    // Bytes. app + wired + compressed is "used", as in Activity Monitor. cached + free is the rest.
    uint64_t mem_total, mem_app, mem_wired, mem_compressed, mem_cached, mem_free, swap_used, swap_total;
    uint32_t pressure;  // kern.memorystatus_vm_pressure_level: 1 normal, 2 warning, 4 critical, 0 unknown
    uint32_t cores;
    float load1, load5, load15;
    uint32_t available; // kern.memorystatus_level: percent of memory the kernel can still hand out; 0 unknown
    // Whole machine, bytes since Pulse first looked. Physical drives and network ports only, so disk images,
    // VPN tunnels and loopback are not counted twice.
    uint64_t disk_read, disk_write, net_in, net_out;
    uint64_t net_at_ns;            // when the per-process network figures were read; 0 never
    uint64_t disk_free, disk_total; // startup volume, as Finder counts it; 0 unknown
    float watts;            // drawn from the battery now, below 0 while it charges; 0 unknown
    uint32_t battery;       // 0 no battery, 1 on battery, 2 plugged in, 3 plugged in and charging
    uint32_t charge;        // percent
    int32_t minutes;        // to empty, or to full while charging; -1 while macOS is still working it out
    uint32_t cycles, pad;
} pulse_system;

typedef struct {
    uint64_t busy, total; // cumulative ticks, widened past the kernel's 32-bit wrap
    uint32_t level;       // hw.perflevelN this core belongs to; 0 on uniform machines
    uint8_t kind[12];     // NUL-padded name of that level: "Super", "Performance", "Efficiency", or empty
} pulse_core;

// One reading. Returns the number of processes written, or -1. slow == 1 also permits the ps and nettop helpers;
// slow == 2 runs nettop each time instead of every 10 s, for when somebody looks at the network.
int32_t pulse_sample(pulse_system *sys, pulse_core *cores, size_t core_cap, pulse_proc *procs, size_t proc_cap, uint32_t slow);
// Executable path and arguments (NEVER the environment) of one process. Text is "path\0arg0 arg1 ...". 0 when gone.
int32_t pulse_detail(uint32_t pid, uint64_t start_us, uint8_t *out, size_t cap);
// 0 while the app's window is minimised, hidden or fully covered.
uint32_t pulse_window_visible(void);
// The only calls that act on another process. See end.m for everything they refuse. Main thread.
enum { PULSE_END_SENT, PULSE_END_GONE, PULSE_END_REFUSED, PULSE_END_FAILED };
enum { PULSE_CAN_END, PULSE_CANNOT_SELF, PULSE_CANNOT_OTHER_USER, PULSE_CANNOT_SYSTEM, PULSE_CANNOT_GONE };
uint32_t pulse_can_end(uint32_t pid, uint64_t start_us);
// force == 0 asks politely: an app gets the same request as Cmd+Q, anything else SIGTERM. Otherwise SIGKILL.
uint32_t pulse_end(uint32_t pid, uint64_t start_us, uint32_t force);
// 1 when pid's program lies inside the .app bundle that app runs from, and pid may be ended. A shell in a
// terminal is no helper: its program lies elsewhere.
uint32_t pulse_is_helper(uint32_t app, uint64_t app_start_us, uint32_t pid, uint64_t start_us);
uint32_t pulse_alive(uint32_t pid, uint64_t start_us); // a zombie is not alive
void pulse_set_dock_icon(void);

/* Main thread, after the window opens: keep two full-size frames in memory, not three. */
void pulse_lean_window(void);

// menu.m. Closing the window hides it, frees its frames and puts Pulse in the menu bar.
enum { PULSE_ACTIVE = 1, PULSE_CLOSED = 2, PULSE_OPENING = 4 }; // OPENING: draw one frame, then pulse_show_window
void pulse_keep_window(void);
uint32_t pulse_window_state(void);
void pulse_show_window(void);
uint32_t pulse_chosen(void);      // pid clicked in the menu since last asked, or 0
uint32_t pulse_untouched_s(void); // seconds since anyone touched this Mac's keyboard or pointer. Needs no permission.
void pulse_relax(void);           // gives unused heap pages back
#define PULSE_SETTINGS 0xffffffffu // from pulse_chosen: Settings, not a process
// First line: the menu bar text. Then "name\tfigure\tthousandths\tnote" for a vital, "pid\tname\tfigure" for an app.
// Under Memory, one line of what it is made of: "parts", then "thousandths of total\tfigure" for App, Wired,
// Compressed and Cached, then the swap figure. "–" is unknown. A note on Memory means pressure.
void pulse_menu(const uint8_t *text, size_t len, uint32_t pressure); // pressure as in PulseSystem: the dot's colour
void pulse_quit_on_close(uint32_t on);

// prefs.m. Kept in Pulse's own preferences. The login item is only touched when somebody asks for it.
int32_t pulse_pref(const uint8_t *key, size_t len, int32_t fallback);
void pulse_set_pref(const uint8_t *key, size_t len, int32_t value);
enum { PULSE_LOGIN_OFF, PULSE_LOGIN_ON, PULSE_LOGIN_ASK, PULSE_LOGIN_REFUSED };
uint32_t pulse_login(void);
uint32_t pulse_set_login(uint32_t on);
void pulse_watch_launch(void);        // before the window opens
uint32_t pulse_opened_at_login(void); // macOS started Pulse, not a person
