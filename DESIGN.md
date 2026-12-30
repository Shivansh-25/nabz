# Design notes

## Who the parent is

When a helper is started through launchd its parent PID is 1, so tools that follow
the parent PID lose it. On the Mac this was built on, 209 of 625 such processes
belonged to an app. macOS keeps a second link, the *responsible* process.

Owner view: use the parent if it is alive and not launchd, else the responsible
process, else treat it as a root. Loops are broken by dropping the responsible link.
The real parent comes first so a tool started in a terminal stays under that terminal.
The details panel also names the launching parent when it differs.

`responsibility_get_pid_responsible_for_pid` is private. It is looked up at run time;
if Apple removes it, the owner view falls back to the parent PID.

## One question at a time

People open a monitor with a question: why is it hot, why is it slow, what is filling the disk
or using the connection, what drains the battery. So the five vitals are always visible, and
picking one points the graph, the facts and the list at it. No separate tabs to visit.

Worked out over three rounds with Gemini 4 Neon at medium. Kept from it: the tiles, one lens for
the whole window, mirrored graphs for two-way traffic, the inline question. Changed: CPU, Memory
and PID never move, new columns slot in beside them; P pauses, since Space presses buttons.

- Liquid belongs to the cores alone. With red tiles too, nothing stood out. CPU, pressure and
  battery get a thin level line; bytes per second have no maximum, so they get bars and a labelled scale. The bars use a square root, so a trickle stays visible.
- The memory tile says bytes in use, but its level is pressure. Used memory is nearly always high
  on a Mac and says little.
- Battery is bone, and red only at 20% or less on battery. No health figure: Apple's could not be
  reproduced from the raw numbers. No "percent of battery" per app: only CPU energy is measured.
- Plain words instead of boxed buttons, one underline for what is on. No PID column: the PID is
  searchable, in the footer while pointing, and in the details. Idle cores have dimmer numbers.
- Turned down in the last round: Option-click to force (skips the chance to save) and smooth curves
  for disk and network (they would draw traffic between bursts that never was).
- Unknown is "–", never 0, and sorts last.

## Safety

- No root, no helper tool, no kernel extension. Nothing is sent anywhere, except the update check, on by
  default: one plain request a day to GitHub's public list of releases, with nothing about the user. A download is
  installed only with the owner's signature, and only in a quiet moment. Off asks nothing. Apart from that the only
  thing changed on the Mac is the login item, and only when Open at login is clicked. Choices are kept in the app's
  own preferences (`local.nabz.monitor`).
- Everything reads, except `native/end.m`. It is tested on processes it starts itself.
- The × is in the row, and so is the answer: the first version kept it in the panel and it was not
  found. Cancel lands where × was, so a double click ends nothing. Rows hold still meanwhile.
- No key forces. `dd` only asks and `y` answers only the polite question.
- Ending takes two clicks, asks politely first, and offers force only after 3 seconds.
- A PID can be reused, so PID and start time are both checked right before the signal.
- Only the picked process is ended. Helpers are an unticked choice at the force step, limited to
  programs inside the app's bundle: a terminal's shells and what runs in them never count.
  The app goes first, or it would start its helpers again.
- Refused: Nabz, other users' processes, everything when run as root, and the login session's own.
- Other users' figures come from `/bin/ps` and network figures from `/usr/bin/nettop`, about every
  10 seconds (nettop with each reading in the Network view). They are killed if they hang.
- Arguments are read for the picked process only. The environment is never read out,
  since it often holds keys. A program that rewrites its own arguments could still expose some.

- Project names come from what the kernel says. Nabz never opens the folder, or macOS would ask for access to Documents.
- Nothing can be ended while looking at the past: the PID may belong to something else by now.
- Open apps only asks, as Cmd+Q does: one app for each click, no ticks, never by force. Finder and Nabz are never listed.

## Time

- The list is live, rewound or marked, one at a time. Esc goes back one step.
- 300 readings are kept, in memory only, about 1.4 MB: one table of names, and per reading only what changed.
- A rewound view is pinned to its reading, so it stays still while new readings arrive.
- The graph starts at 90 readings and widens to 300, since ten empty minutes after launch look broken.
- Overnight says "ran while asleep", never "caused". It stays away unless the battery fell 5 points or something used a minute of CPU.
- The tremble starts at 3,000 wake-ups a second. At 400 it never stopped: ordinary use is about 2,500.

## Look

From Leech: near-black, bone text, a serif for the big numbers, red liquid in glass.
Red means load, writing or sending, or a warning. Cores are vessels, fastest kind first, in a fixed order.
Trace and Dither keep the palette and the layout and change how the figures are drawn. In all three the mark
beside the name stands still.
CPU in the list is a thin line under the number, so the number stays readable.

## Settings and keys

- In Settings, answers share one right edge and descriptions stay in the left column.
- A setting exists only where two people would want different things. The rest is remembered.
- Settings and Keys replace the right side, so the list stays in view. No second window.
- Only the basics of Vim, always on: no counts, no modes, no switch. While typing in search every
  letter is text. Letters are matched by what they type, so other keyboard layouts work.

## Light and smooth

- Reading happens on its own thread, so a slow reading never drops a frame.
- The liquid moves at up to 60 frames a second and only until it settles. Scrolling uses the
  screen's full rate. Nothing is drawn when nothing moves.
- The list is placed with `View.list`: ui turns a negative inset into zero, which made scrolling jump
  by whole rows and cut off the last one.
- Load changes under 12 points raise the level without stirring the liquid.
- Two full-size frames are kept, not three. A frame is 31 MB in a large Retina window.
- Any app that keeps drawing with Metal is charged about 70 MB of driver memory, even for one triangle
  a second. It goes back a second or two after the last frame. So an unused window draws one still
  frame per reading, and readings get rarer (5, 10, 30 seconds). In use, smoothness wins.
- Closing hides the window and shows its layer a 1x1 frame, which frees the two large ones. It is not
  really closed: ui 0.0.26 keeps every closed window, about 62 MB each time.
- The menu answers two questions, what uses the CPU and what uses the memory, with three apps each.
  It is built when opened, and its figures stand still while it is open.
- In the menu the memory level is the window's parts, not a second bar. Cached is the quiet one, since
  the figure above leaves it out. No alarm colours: swap turns bold only while there is pressure.
- The menu bar has figures and one round dot, no icon. The dot is memory pressure as macOS judges it, since memory
  in use alone does not say whether the Mac is short of it. It sits after the figures, can be turned off, and is
  said in words in the menu, the tooltip and VoiceOver.
- The menu bar item is never hidden or removed: macOS keeps four windows each time.
- The menu bar and the window have separate paces. Readings follow the menu bar while Nabz rests;
  the window redraws on its own, slower beat, since a redraw is what costs memory.
- Covered or minimised: no `ps` or `nettop`, no drawing.
  The first 3 seconds always draw, so a window opened behind others is complete.

Measured on a 15-core Mac with about 1,050 processes, window nearly full screen (3580x2240 pixels):

| | Memory | CPU, of one core |
|---|---|---|
| In use | 189 MB | 3 to 4% |
| Resting in sight | 116 MB, 191 MB for about a second at each redraw | about 1% |
| Closed to the menu bar | 46 MB; 59 MB after ten quick open-close rounds | 0.5% |

`ps` and `nettop` are not included. A smaller window needs less: 157 MB in use at 1240x820.
