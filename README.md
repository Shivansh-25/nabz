# Nabz

An activity monitor for macOS: every core, memory pressure, disk, network, battery, and a
process tree that puts helpers under the app that owns them. It names your dev servers and their
ports, goes back in time, and can end a process.
Written in Blood.

![Nabz showing 15 cores, the vitals and the process tree, with made-up data](docs/nabz.png)

## Install

Apple silicon only. Built for macOS 15 or later, but only tested on macOS 27.

1. Download `Nabz-<version>.dmg` from [Releases](https://github.com/Shivansh-25/nabz/releases).
2. Open it and drag Nabz to Applications.

Nabz is not notarised by Apple, so macOS blocks it the first time:

1. Open Nabz from Applications. When macOS says it cannot open it, click **Done**.
2. Open **System Settings > Privacy & Security** and scroll down to **Security**.
3. Next to the message about Nabz, click **Open Anyway**. The button stays for about an hour.
4. Confirm in the window that appears, with your password or Touch ID if asked.

After that it opens normally.

Or skip those steps with one command in Terminal, after dragging Nabz to Applications:

    xattr -dr com.apple.quarantine /Applications/Nabz.app

It removes the "downloaded from the internet" mark from Nabz only, so macOS no longer checks it at first launch.
Use it only on a copy from the Releases page, and check the download first.

To check the download, get the `.sha256` file too and run this in the folder that has both:

    shasum -a 256 -c Nabz-<version>.dmg.sha256

## Run

    open dist/Nabz.app

In a terminal:

    dist/Nabz.app/Contents/MacOS/Nabz --tree Ardia

## Build

Needs Blood 0.0.26 and Apple's command line tools.

    scripts/package.sh     # dist/Nabz.app, ad-hoc signed
    scripts/dmg.sh         # dist/Nabz-<version>.dmg and its checksum, from that app
    blood check . && blood test .

`native/sampler_test.c`, `native/end_test.m`, `native/life_test.m`, `native/menu_test.m` and `native/update_test.m` test the
native parts. Each says how to build it. `scripts/update-e2e.sh` updates a throwaway copy from a local server.

## The five vitals

Click a tile, or press 1 to 5. The graph, the facts and the list all switch to it.

| Key | Tile | The list then shows |
|---|---|---|
| 1 | CPU | CPU, highest first |
| 2 | Memory | memory; the graph is pressure |
| 3 | Disk | read and write per second |
| 4 | Network | down and up per second |
| 5 | Battery (laptops only) | CPU power |

Memory pressure is the share of memory macOS could not hand out right now. Normal, Warning and
Critical are macOS's own verdict.

## What else it does

- **Names and ports.** `node` says which project it runs: `node my-shop :3000`. Search `:3000` to find who has a port.
- **Rewind.** Drag the graph, or press `H` and `L`. The whole window shows that moment, back to 300 readings
  (10 minutes at 2 s). Esc returns. Nothing can be ended while you look at the past.
- **Mark.** Press `m`, do something, and see CPU time and memory since then, with what is new.
- **Awake.** A process that keeps the Mac from sleeping says so. Pick it to read why.
- **Open apps.** Press `a`: every app in the Dock with its memory and when you last used it. `Quit` asks that one app, never by force.
- **Overnight.** After an hour or more asleep, a card says what ran and how far the battery fell, if that was worth telling.
- **Tremble.** In Liquid, the liquid shivers when your apps wake the Mac more than 3,000 times a second.
- **Looks.** Liquid is red liquid in glass, Trace is clean lines and history, Dither is ordered dots and glow.
- **Updates.** Nabz asks GitHub once a day, downloads a new version, checks its signature and installs it when you are not
  using it. `Tell me` only says one is out; `Off` asks nothing.

## Keys

Press `?` for this list in the app. The arrows, Return and Cmd+Delete work too.

| Key | Does |
|---|---|
| `j` `k` | down, up |
| `gg` `G` | first, last |
| `Ctrl d` `Ctrl u` | half a page down, up |
| `l` `h` | open and go in, close and go out |
| `E` | expand all, or collapse all |
| `/` | search; Return keeps the result, Esc clears it |
| `:` | search by port |
| `H` `L` | earlier, later |
| `m` | mark, and end the mark |
| `o` | open its port in the browser, or show it in Finder |
| `yy` `yp` `yc` | copy path, PID, command |
| `dd` | ask to end the picked row, then `y` or `n` |
| `1` to `5` | the tiles |
| `a` | open apps |
| `p` | pause; back to live when looking at the past |
| `Cmd ,` | settings |

## Settings

"Settings" at the bottom left, or Cmd+comma.

| Setting | Choices (first is the default) |
|---|---|
| Look | Liquid, Trace, Dither |
| Cores (Trace and Dither) | Scopes, Columns |
| Scene (Dither) | Pulse, Horizon |
| Menu bar | Both, CPU, Mem, Dot (no figures) |
| Pressure dot | On, Off |
| Menu bar refresh | 5 s; also 2, 10 or 30 s |
| Window refresh | 2 s; also 1 or 5 s |
| While you use other apps | Rest, Live: keeps your pace and the animation, for more memory and CPU |
| Closing the window | Hides, Quits |
| Open at login | Off, On: starts in the menu bar, without a window |
| Updates | Automatic, Tell me, Off |

View, tile and sorting are remembered without asking.

## Ending a process

Point at a row, click its **×**, then **Quit** (apps) or **Stop** (the rest) in the same row.
Or pick it and press Cmd+Delete, then Return. A row without × cannot be ended.
An app gets the same request as Cmd+Q, so it can still ask you to save.
If it is still there after 3 seconds, the right side offers to force it, which loses unsaved work.
"Also force its helpers" adds only programs inside that app's own bundle.
Nabz refuses to end itself, other users' processes, and those your login session needs.

## Menu bar and resting

The menu bar shows CPU and memory in use for as long as Nabz runs, and a round dot for memory pressure as macOS
reports it: green, orange or red. The menu and the tooltip say it in words. Its menu has both with a level, shows what
memory is made of and how much is swapped to disk,
and the three apps using most of each; click one to see it in the window. Closing the window (red button, Cmd+W) leaves Nabz there,
unless you chose Quits. Cmd+Q always quits.

While Nabz is the app you are using, the look moves and the pace is the one you chose. Otherwise
it rests: a redraw every 5 seconds, every 10 after a minute, every 30 after ten minutes, and no
animation. The menu bar keeps its own pace, and slows the same way once nobody touches the Mac. The footer says so. A Mac nobody has touched for 5 minutes counts as unused too.

## The three views

- **By owner** (default): a helper sits under the app responsible for it.
- **By launch**: the plain parent PID, as `ps` and btop show it.
- **Flat**: no tree.

In the trees, a row's CPU and memory include everything below it. 100% CPU is one full core.
The order holds still while the pointer is over the list.

## Limits

- Project names, ports and wake-ups are only known for your own processes.
- Rewind, Mark and last-used times start counting when Nabz starts. No history is kept after it quits.
- "–" means macOS will not tell. Disk use and CPU power are only known for your own processes.
- Per-process network covers open connections. Very short ones can be missed.
- CPU power leaves out the screen, graphics and radios, so it is far below the whole Mac's.
- Browser tab titles are not available to other programs. You see the kind of helper.
- For other users' processes (WindowServer, system daemons) macOS only gives the
  resident size, which can be far below Activity Monitor's figure.
- Only run on one Apple silicon Mac, macOS 27. Built for macOS 15 or later.
  The app is arm64 only. Intel Macs are untested.
- Not notarised, so another Mac blocks it at first launch. See Install.

## Licence

MIT, in [LICENSE](LICENSE). `liquid.blood` is derived from Leech; see [THIRD_PARTY.md](THIRD_PARTY.md).
