# Testing

All Menus is checked with tools built into the app binary rather than by eye. Each one measures something outside the code under test: windows that appear on screen, pixels on screen, frames the system actually drew.

Commands below assume the app was built with `./build.sh`; `AM` stands for the binary:
```bash
AM="./All Menus.app/Contents/MacOS/AllMenus"
```

## Quick checks
| Command | What it checks |
|---|---|
| `"$AM" --list` | Detected items, whether each is hidden, icon state, and how long reading the list takes |
| `"$AM" --selftest [name...]` | Opens each item for real and passes only if a window owned by that item's app (menu or popover) appears; then closes it |
| `"$AM" --measure` | Time to open the shelf, five times (never takes the keyboard) |
| `"$AM" --openprobe` | The outline the render server is drawing and the content opacity, every 30 ms while opening and closing |
| `"$AM" --search-probe` | Types a search step by step and fails if the shelf's outline or window changes size at any step |
| `"$AM" --repro-search` | Search, close, reopen at once; compares the shelf size with what its content needs |
| `"$AM" --flytest <name> <folder>` | Picks an item and times the flight until the real menu opens, with screenshots |
| `"$AM" --clickthrough auto` | With the shelf open, clicks a real menu bar item under the shelf's transparent area; passes if its menu opens |
| `"$AM" --route-test` | Flight routes against this Mac's notch: no overlap with the notch while gliding; hidden items enter it only at the end, from straight below |
| `"$AM" --render-notch out.png` | Renders the shelf as it looks under a notch, off screen |
| `"$AM" --render-ui <folder> -AppleLanguages "(en)"` | Renders the shelf, all Settings tabs and the permission guide off screen (`--simulate-missing` for the no-permission state) |
| `"$AM" --hangul-test` | Korean 2-set composition and Korean search (see below) |
| `"$AM" --right-click-test` | Opens the shelf (the pointer isn't touched) and checks, for every item, that a right-click at its icon, its name, the far end of its row, just above and below (list), or at the tile's corners, edges and the gap next to it (grid) hits that item |
| `"$AM" --quit-test` | With `Tests/fixture icons <dir>` running: quits the fixture the way the action card does, and checks it is gone from the list |
| `"$AM" --switch-test` | With `Tests/fixture icons <dir>` running: hides the fixture through System Settings → Menu Bar, checks it's gone from the menu bar and still known, shows it again, and checks Settings is left as it was. Only ever the fixture's switch |
| `"$AM" --hide-probe local.allmenus.hidetest` | With the fixture built as `AllMenus Test.app` (bundle identifier `local.allmenus.hidetest`): presses each of its items directly through Accessibility, also when switched off in System Settings → Menu Bar, and says what opened |
| `"$AM" --spacing-test <bundle id>` | With the fixture built as an app bundle (`local.allmenus.fixture`): narrows its items, reopens it, measures its windows, restores, and checks that no other app's value changed |
| `"$AM" --language-test <folder>` | Switches the language while windows stay open: the text changes, the choice is stored where macOS expects it, and "Same as macOS" removes it again |
| `python3 Tools/check_l10n.py` | Translations complete, format specifiers matching, no Korean outside the Korean-language feature |

## When the list can be read: `Tests/film`
```bash
swiftc -O -swift-version 5 Tests/film.swift -o Tests/film
Tests/film "All Menus.app" 3 16             # three openings with 16 items, the panel program running
Tests/film "All Menus.app" 3 16 cold        # … and not running
```
Films the shelf at up to 120 fps while it opens (ScreenCaptureKit) and has macOS's text recognition read every frame: the time that counts is when each line of the final picture can be read, from the pointer reaching the notch, hover delay included. It also counts frames in which a line that could be read is gone again. The shelf is drawn past the edge of the display, so nothing shows.

MacBook with an M5, 120 Hz, 2026-12-31, 16 demo items as a list; medians:

| | First line | All lines |
|---|---|---|
| 0.3.0 | 353 ms | 617 ms |
| 0.4.1 | 1,077 ms | 1,077 ms; panel not running 1,130 ms |
| 0.4.2 | 135 ms | 188 ms; panel not running 187 ms |

## Who has the keyboard: `Tests/keyboard.py`
```bash
python3 Tests/keyboard.py                   # don't type while it runs
```
Starts and opens the panel in every way there is and reads in the window server's log whether All Menus became the front app or took the keyboard over it. Only the shortcut may, and has to: that case shows that the judge can see it.

## Memory, CPU and opening time
The parts of `openjudge` and `notchjudge` that matter know nothing about the app's insides, so any two versions can be compared:
```bash
clang -O2 Tests/openjudge.c -o Tests/openjudge -framework Carbon
clang -O2 Tests/notchjudge.c -o Tests/notchjudge -framework ApplicationServices
open -n --env AM_DEMO=1 --env AM_HOTKEY=80,6912 --env AM_NO_NOTCH=1 "All Menus.app"
Tests/openjudge <agent's pid> key 12        # shortcut pressed → window visible (add --env AM_LINGER=1 and a pause of 3 for a panel that isn't running)
Tests/openjudge <agent's pid> hover 6       # pointer enters the notch → window visible (moves the pointer; without AM_NO_NOTCH)
Tests/notchjudge 200                        # with AM_TIMING=1: every visit to the notch is seen
"$AM" --saved-click-test                    # with "Tests/fixture clicktypes <log> monitor" running: a remembered click survives being saved
```
A version without `AM_HOTKEY` (up to 0.3.0) takes the shortcut as an argument: `--args -hotkey "<…JSON of KeyCombo in hex…>"`.

MacBook with an M5, 2026-12-29, shelf as a list:

| | 0.3.0 | Two processes |
|---|---|---|
| Resident memory | 62 MB (after a week) | 4–5 MB, 6.5 MB after many openings, and 30–40 MB more for 15 s after a use |
| Closed, in use for 3 minutes, both at the same time: CPU | 2,330 ms | 15 ms |
| … wakeups | 8,688 | 1 |
| … energy | 616 mJ | 4 mJ |
| Shortcut → visible, 11 items | 72 ms | 7.6 ms; panel not running 55 ms |
| Shortcut → visible, 33 items | 109 ms | 7.8 ms; panel not running 61 ms |
| Shortcut → visible, a real menu bar | 71 ms | 6.6 ms; panel not running 64 ms |
| Pointer enters the notch → visible (0.1 s of it is the hover delay) | 188 ms | 110 ms; panel not running 157 ms |
| CPU for opening and closing once, 33 items | 0.65 s | 0.11 s; with starting and quitting the panel 0.25 s |

The three minutes were measured with `AM_NO_NOTCH=1` for the new version, so both could run at once; 200 visits to the notch took its agent 0.14 s of CPU.

## Test fixture
`Tests/fixture.swift` is a tiny app that adds status items to the menu bar:
```bash
swiftc -O Tests/fixture.swift -o Tests/fixture -module-name fixture
Tests/fixture overflow 6 &          # six wide items: overfills the menu bar to produce hidden items
Tests/fixture icons /tmp/truth &    # items with icons of known shape; writes the exact images as ground truth
Tests/fixture clicktypes /tmp/log monitor &   # an item that ignores a press (see below)
```

### Items that ignore a press
`clicktypes <log> [type…]` adds one item per type and writes every event, open and close to the log, so the app's side of a click can be checked, not just the windows on screen. Types: `menu` (ordinary), `monitor`, `event`, `view`, `gesture` (the four ways apps react only to mouse events), `timer` (`monitor` with a title that keeps changing) and `toggle` (switches its title, opens nothing). Measured on the MacBook display, picked once while visible and then twice while hidden:

| Type | AXPress | Visible | Hidden |
|---|---|---|---|
| menu | opens | press | press |
| monitor, event, view, gesture, timer | nothing | real click | remembered click, about 85 ms |
| toggle | switches | press only, switched once per pick | press only, switched once per pick |

### Background removal
```bash
"$AM" --matte-test /tmp/truth       # with "Tests/fixture icons /tmp/truth" running
```
Captures the fixture's icons through the same path the app uses and compares them with the ground truth: shape IoU must be at least 0.95, and the monochrome/colored classification must be right. Measured on the active menu bar: IoU 1.000 for both icons, mean color error 0.005.

## On the MacBook display: `--builtin-suite`
macOS uses the menu bar of the display that was last **clicked** as the active menu bar, and item positions and menus follow it; window focus alone doesn't change it. With an external display, tests would otherwise run on the wrong menu bar.
```bash
open -n -W --stdout log.txt "All Menus.app" --args --builtin-suite <folder> test0 test1
```
1. Puts a small window on the MacBook display and clicks it once (the pointer is put back), then checks that the items report MacBook positions.
2. Opens and closes the shelf there, then for each target picks it and records whether the flight window goes away and the real menu opens, capturing the area around the notch.

It has to be started with `open` so the app can take focus; focus moves for a few seconds while it runs.

### Frame rate
Put `--fps` before the targets. A ScreenCaptureKit stream is opened at up to 120 fps; it delivers a frame only when the screen changed, so frames counted during an animation are frames really drawn. A plain animated square is measured first as the ceiling of the method, and only the area below the menu bar is measured (the notch has no pixels).

MacBook display (120 Hz), 2026-11-18; ceiling of the method about 108–111 fps:

| Phase | Before | After |
|---|---|---|
| Shelf opening | 101–107 fps, 2–4 late frames in the first 0.1 s | 108–112 fps, at most the first frame late |
| Shelf closing | 101–110 fps | 109 fps |
| Icon flight | 108–109 fps | 111–113 fps |
| Main thread blocked when opening | 47–95 ms | 11–21 ms |

Shadows, shelf content, window creation and the morph itself were ruled out first, one at a time (`AM_NOSHADOW`, `AM_NOCONTENT`, `AM_KEEPORDERED`, and a single-stage morph). The cause was reading the menu bar items on the main thread; see [how-it-works.md](how-it-works.md).

## Selection following the pointer: `--hover-bench`
```bash
open -n -W --env AM_DEMO=1 --stdout log.txt "All Menus.app" --args --hover-bench [floor|floor-tracking|floor-spring|list|grid]
```
Moves the real pointer over the open shelf on the MacBook display with synthetic mouse-moved events (no clicks; the pointer stays over the shelf and is put back at the end) and films the items with ScreenCaptureKit at up to 120 fps. Each frame is reduced to where the highlight is: the centroid of the pixels that turned toward the accent color since a frame with nothing selected. The script steps through the items one at a time and back, jumps over several, then glides across them at 150, 500 and 1500 pt/s like a trackpad (an event every 8 ms). It reports, from the pointer event: when the app changed its selection, the first frame where the highlight moved, halfway, at rest within 1 pt, overshoot, frames more than 1.5 refresh intervals apart while it moves, and how far behind the pointer the highlight runs during glides (the time shift that best lines the two up). A 2 ms timer on the main thread counts stalls. Hands off the mouse while it runs: a pointer moved by hand stops the run.

`floor` moves a plain layer at once when the pointer enters a row: the shortest pointer-to-pixels path on this machine. `floor-tracking` does the same with AppKit tracking areas (what SwiftUI's hover uses), and `floor-spring` glides the layer with a Core Animation spring run by the render server.

MacBook display (120 Hz), demo items, list layout, 2026-12-04:

| | Before | After | Floor |
|---|---|---|---|
| Hovers the app never saw (16 steps) | 11 of 12¹ | 0 | tracking areas 12 of 13, pointer stream 0 |
| Selection change → first frame that moved | 24 ms | 32 ms | 15 ms at once, 17 ms CA spring |
| Pointer → halfway | 90 ms | 58 ms | 44 ms CA spring |
| Pointer → at rest | 331 ms | 141 ms | 131 ms CA spring |
| Behind the pointer while gliding (150 / 500 / 1500 pt/s) | 100–116 / 108–116 / 108–116 ms | 76 / 52–60 / 52 ms | 44 / 44–52 / 68 ms CA spring |
| Main thread busy over 8 / 16 ms | 81 / 9 times | 2 / 0 | |
| Frames late while moving | 10 % | 9 % | 13 % CA spring (the ceiling of the method) |

¹ Without `AM_BENCH_POLL`. That variable makes the bench ask the window server which window is under the pointer after each jump, which makes it deliver tracking-area events more reliably; the before numbers below the first row were measured with it so they have enough steps.

The first frame moves a little later than before: the old highlight cross-faded in at the new row, the new one slides there. Sampling the old version with `sample` showed the rows' text and icons being drawn on the CPU (`CGDrawingLayer`, `argb32_image`) on every frame of the highlight's animation; after the change that work is gone from the main thread.

## Switching grid ⇄ list: `--layout-bench`
```bash
open -n -W --env AM_DEMO=1 --stdout log.txt "All Menus.app" --args --layout-bench [<folder for pictures>]
```
Opens the shelf on the MacBook display and switches grid → list → grid → list → grid, getting each switch ready first as a pointer approaching the toggle would. For each switch it reports:
- the frames really drawn in the first 0.4 s (ScreenCaptureKit, as `--fps` above) and main-thread stalls;
- whether the shelf ended exactly as if it had been opened in that layout: size equal to a fresh measurement, live content fully visible, no transition layer left, and every frame of the copy laid out ahead equal to where the live content put it;
- whether the pictures look like the live content: a layout change starts from a picture of the current layout and lands on one of the other, both made off screen. The bench films the live content, the prepared picture in its place, and the live content again (the noise floor: the desktop behind Liquid Glass can change), and reports the share of pixels that differ by more than 32 of 255. More than 0.5 % above the floor fails. With a folder, the three frames and a difference map are saved, with the screen at 0, 40, 90, 150, 250 and 450 ms of each switch.

Options, as environment variables: `AM_STYLE=glass` (this run only; the saved setting is untouched), `AM_DEMO_COUNT=<n>` (more demo items), `AM_LAYOUT_SNAP=1` (the old way: the setting changed, the content replaced at once, only the outline animated), `AM_LAYOUT_KEYS=1` (no pointer near the toggle: ready only if the shelf got ready while idle), `AM_NO_IDLE_PREP=1` with it (nothing ready: the worst case). Without `AM_DEMO`, the Mac's own items. The pointer isn't moved, and clicks elsewhere don't close the shelf while it runs.

MacBook display (120 Hz), 2026-12-10, four switches each:

| | Frames in the first 0.4 s | Longest gap | Late frames | Main thread at the click |
|---|---|---|---|---|
| Old way: content replaced at once, outline animated | 100–107 fps | 12–31 ms | 0–2 per switch | 27–39 ms, twice per switch |
| First flight (pictures taken at the click) | 99–107 fps | 12–23 ms | 1–3 per switch | 14–21 ms, then 19–29 ms of SwiftUI layout |
| Now, notch style, 11 / 22 / 33 demo items | 105–112 fps | 10–17 ms | 0–2 per switch, 0 in 8 of 12 | 0.6–2.5 ms; SwiftUI layout 28–57 ms runs during the flight |
| Now, Liquid Glass, 11 / 22 / 33 demo items | 105–111 fps | 10–19 ms | 0–1 per switch, 0 in 7 of 12 | 0.4–2.9 ms |
| Now, ⌘1 / ⌘2 (ready while idle) | 109–112 fps | 11 ms | 0 | 0.9–1.5 ms |
| Now, nothing ready (prepared at the keypress, then the flight) | 110–111 fps | 11 ms | 0 | starts after the five preparation steps |
| Now, this Mac's items (notch style) | 108–110 fps | 11–12 ms | 0 | 0.5–1.4 ms |

All 36 switches ended exactly as a fresh opening in that layout, and every picture matched the live content: 0.00–0.01 % of pixels differing, in both styles. The picture check found one bug on the way: drawing the pictures into an sRGB IOSurface (an attempt to make the handover cheaper) changed the orange and red dots enough to show (0.15 %); the plain CGImage matches exactly, and the handover was never the slow part. The slow part was SwiftUI drawing the old layout again at the new size inside the commit, which changing the content's published sizes before the commit had caused.

`AM_SCROLL_FRACTION=0.5` scrolls half way and selects the item in the middle of the view before each switch, and checks that it keeps its height in view across the switch (unless the other layout can't scroll that far). With 33 items, scrolled half way, 2026-12-16: notch and Liquid Glass, 4 switches each, 0–1 late frames per switch (0 in 6 of 8), the anchor kept to the point every time; pictures 0.01 % from the live content once the fade of the ends was drawn into them (0.09–0.11 % before).

## Scrolling: `--scroll-bench`
```bash
open -n -W --env AM_DEMO=1 --env AM_DEMO_COUNT=33 --stdout log.txt "All Menus.app" --args --scroll-bench
```
Opens the list on the MacBook display and checks: the shelf ends 40 pt above the bottom of the screen and its items scroll; ↓ through every item keeps the selected one fully in view, and ↑ back to the first; typing starts at the top of the results; synthetic two-finger scrolling (phased, continuous, an event every 8 ms, as a trackpad sends) reaches the shelf, which never activates the app, with the frames drawn while it scrolls and main-thread stalls, and afterwards the item under the resting pointer is selected; the pointer resting on the bottom end scrolls to the last item without selecting anything on the way, stops when it leaves, and the top end scrolls back. It moves the pointer (no clicks): hands off the mouse. `AM_SCROLL_NOPOINTER=1` stops before the pointer steps.

MacBook display (120 Hz), 2026-12-16:

| | Content height | Scrolling (1 s at 600 pt/s) | Bottom end to the last item |
|---|---|---|---|
| 33 demo items, notch | 942 pt (cap 942), 552 pt to scroll | 110.8 fps, 0 late frames, no stall over 8 ms | 552 pt in 1.0 s |
| 60 demo items, notch | 942 pt, 1632 pt to scroll | 109.1 fps, 0 late frames | 1632 pt in 3.0 s |
| 33 demo items, Liquid Glass | 903 pt (cap 903), 559 pt to scroll | 106.5 fps, 1 late frame | 559 pt in 1.0 s |

All keyboard, search and end checks passed. The first version faded the ends with a SwiftUI `.mask`: 60 items scrolled at 80.8 fps with 28 late frames, and the list highlight dropped 63 % of its frames moving between rows; with a Core Animation mask set only while there is more to scroll, 109 fps with none late. Idle preparation of a layout change (see `--layout-bench`) first ran its steps back to back (125 ms in one block) and again after every arrow key; its steps now leave a frame between them and wait for 0.4 s without selection changes.

`--right-click-test` now runs at the top, half way and at the end when the items scroll: items fully in view must be hit as before, points on items scrolled out of view must hit nothing (33 items: 460 of 460 points; grid with 60 items: 300 of 300).

## Korean input
```bash
"$AM" --hangul-test
```
2-set (Dubeolsik) key sequences must compose into the right syllables (compound vowels and finals, a final consonant moving to the next syllable, lone consonants), and search must find items by syllables, by jamo typed mid-composition and by initial consonants. The composer is `Hangul.compose` in `Sources/Settings.swift`.
