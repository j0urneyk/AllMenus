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

Shadows, shelf content, window creation and the morph itself were ruled out first, one at a time (`AM_NOSHADOW`, `AM_NOCONTENT`, `AM_KEEPORDERED`, `AM_SIMPLEMORPH`). The cause was reading the menu bar items on the main thread; see [how-it-works.md](how-it-works.md).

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

## Korean input
```bash
"$AM" --hangul-test
```
2-set (Dubeolsik) key sequences must compose into the right syllables (compound vowels and finals, a final consonant moving to the next syllable, lone consonants), and search must find items by syllables, by jamo typed mid-composition and by initial consonants. The composer is `Hangul.compose` in `Sources/Settings.swift`.
