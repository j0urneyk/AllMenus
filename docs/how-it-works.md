# How All Menus works

## Two processes
One app, one entry in the permission lists, but two programs inside it:

| | `AllMenus` (`Agent/main.c`) | `AllMenusPanel` (`Sources/`) |
|---|---|---|
| Runs | always | from the moment an opening is likely until 15 s after the last use |
| Does | notices the pointer at the notch and the shortcut | everything with a user interface: the shelf, Settings, the permission guide, opening menus |
| Made of | C, Carbon events, the window server; no AppKit | AppKit and SwiftUI |
| Memory | 4–7 MB | 30–40 MB |

An empty AppKit app with one window takes 9 MB, one with SwiftUI 13 MB, so a resident program with either could never be small. And with everything in one process, 0.3.0 used 62 MB after a week, and most of its CPU time while the shelf was closed.

- **Nothing polls.** An invisible window lies exactly on the notch, where there are no pixels, and the window server reports the pointer entering and leaving it (`SLSAddTrackingRect`, what AppKit's tracking areas are made of). It is cleared to transparent pixels and has no shadow, so nothing shows beside the notch's round corners or in a screenshot; with an alpha of 0 it would get no clicks. That arrives 0.7 ms after the pointer gets there and costs nothing while it doesn't. Before, the pointer's position was sampled 30 times a second, and every mouse move anywhere woke the app. These functions aren't documented; they are looked up at run time, and without them the agent looks where the pointer is ten times a second.
- **Head start.** An opening announces itself: the pointer rests on the notch for the hover delay (0.1 s), and a shortcut's modifiers go down about a tenth of a second before its key. At that moment (15 ms into a stay on the notch, so just passing by doesn't count) the agent starts the panel or, if it is still there, tells it to get ready: read the menu bar, lay the shelf out, put its window up, closed and transparent. The opening itself then only makes it visible and starts the animation, 1–2 ms.
- **From nothing** the panel can open about 70–90 ms after the agent starts it, within the hover delay. AppKit needs 45 ms of that; laying the shelf out (another 45 ms) and reading the menu bar come later. What opens is a picture of the shelf as it last was (`LastLook`, a file in the app's caches that only the user can read), and the real shelf is made behind it while the window server plays the opening. It takes over about 0.1 s after the opening starts, before anything could be clicked. If the menu bar has changed since, the picture fades over the new list and the shelf glides to its new size. The picture is only used for the same display, settings and version, and is made again after a closing when the shelf looks different.
- **Reading the menu bar is slower in a new process:** every app asked checks with macOS whether this process may ask (more than a hundred requests, answered one after another: 60 ms and more). Nothing waits for that any more.
- **The keyboard stays where it is.** AppKit makes an app that LaunchServices didn't start the front app when it has finished launching. In 0.4.0 and 0.4.1 every start of the panel therefore took the keyboard from the app being typed in, even when the pointer only passed over the notch. The panel now launches as an app that can't be in front (`.prohibited`) and becomes an ordinary accessory app right after; its window can only have the keyboard when there is a reason (see Keyboard and focus). `Tests/keyboard.py` checks this.
- **The socket.** The agent sends single letters, the panel answers in lines; the list is at the top of `Agent/main.c`. The panel asks to go when there has been nothing to do for 15 s, naming how much it has read. The agent agrees by closing the socket, unless something is still on its way. Either one ending is noticed by the other the same way: without the agent the panel quits; a panel that crashed is started again with the next opening.
- **Permissions** are the app's: the panel is started by the agent, and macOS holds that one responsible. Both are signed with the same identifier.
- What has to outlive the panel is in files: the icons, the last look, and the clicks remembered for hidden items (`SessionMemory`).
- Run with arguments (`--list`, `--render-ui`, …), `AllMenus` becomes the panel program (`execv`), so tools and tests are one process, without an agent.

## Finding the menu bar items
- Every running app exposes its menu bar items ("status items") through the Accessibility API as `AXExtrasMenuBar`. All Menus reads those, with their titles, descriptions and on-screen frames.
- Whether an item is **hidden** is decided by the item's own window in `CGWindowList`: macOS keeps a window for every status item, but doesn't draw the ones that don't fit (behind the notch, or squeezed out by long app menus). An item whose window isn't on screen is hidden, and so is one that isn't entirely to the right of the notch: an item that was drawn once and then pushed behind the notch keeps its on-screen flag.
- With an external display connected, macOS keeps a menu bar on each display. "Hidden" is judged for the display the shelf opens on, and an item's counterpart on the other display is found by pairing windows of equal width in right-to-left order.
- The list is read on background threads when an opening is likely (see above), not on a schedule: that woke every running app every 5 seconds. All apps are asked at once, so one that answers slowly doesn't hold up the others: 13 ms instead of 35 ms (131 running apps), and the slowest read seen 285 ms instead of 1.5 s.

## Opening an item's menu
- All Menus sends `AXPress` to the item. macOS opens the **app's real menu or popover**, at the item's real spot in the menu bar, even when the item isn't drawn.
- `AXPress` blocks until the menu closes, so it runs off the main thread.
- Some apps accept `AXPress` and do nothing, because they react only to mouse events: they watch for a mouse-down in their button's window (a local event monitor), check the type of the current event, put a view of their own on the button, or use a gesture recognizer. `AXPress` produces no mouse event. If nothing of the item's app appears within 0.4 s (`ItemOpener`):
  - **Visible:** a real click is sent (the pointer is put back afterwards). An event tap looks at that click on its way to the app and remembers it, including the layer context (`CAContext`) the window server addressed it to, in an undocumented event field. AppKit needs it to find the status item's window, because on macOS 26 the windows in the menu bar belong to Control Center; a click without it arrives in the app without a window.
  - **Hidden, opened before while visible:** the remembered click is posted to that process only. The app doesn't know or care that its item isn't drawn. Addresses are kept in memory, until either app quits.
  - **Hidden, never opened while visible:** the app is opened again, as by double-clicking it in Finder. Menu bar apps usually answer by showing their popover or window.
- A press that **switches** something opens nothing either, and a click would switch it back. The item's window is captured before and after (macOS lets a window that isn't drawn be captured); if it changed and stays changed, the press worked. Items that change all the time (a timer) are told apart by a third capture.
- Which way an item needs is remembered, so the next pick goes straight to it. Items that opened by a press never get a click.
- Nothing is ever moved in the menu bar. Moving hidden items into view by a synthetic ⌘-drag was tried and dropped: putting them back isn't reliable.

## Icon images
The shelf shows the icons as they look in the menu bar, separated from the menu bar's background (difference matting). This needs the Screen Recording permission; without it, app icons and SF Symbols stand in.
- Each item's window is captured. Its top and bottom rows are pure background (the window is taller than anything drawn in it), so the background is interpolated per column between them.
- For every pixel, alpha is the smallest value that explains it as "some color composited over that background".
- A pixel that moved toward white, toward black, or only in brightness (the vibrancy macOS uses on inactive displays) belongs to a monochrome glyph. Monochrome icons are recolored to match the shelf; colored icons keep their colors.
- Alpha is normalized so the solid inside of the icon is fully opaque (inactive displays draw icons dimmed, and for colored pixels the difference to the background is only a lower bound).
- The faint "pill" macOS draws behind the clock and Control Center is peeled off, and anything touching the left or right edge (a neighbor spilling over) is removed.
- Captures from the active menu bar are kept in preference to dimmed captures from another display. Icons are cached in `~/Library/Caches/AllMenus`.
- Accuracy is measured against a fixture with icons of known shape: shape IoU 1.000 and mean color error 0.005 for captures from the active menu bar (see [testing.md](testing.md)).
- Icons are re-captured before the shelf opens (when the pointer reaches the notch) and after a close without picking an item, never while the shelf is open: text-like icons such as the clock change width between captures, which used to resize the open shelf.

## The shelf
### Shape
- The outline is a single path: a "neck" exactly as wide as the notch fills the menu bar height, and the body widens only **below** the menu bar, joined by concave shoulders. The shelf therefore never covers real menu bar items (macOS 26 draws those above other windows anyway), and clicks on the menu bar pass through the shelf's transparent area.
- The closed shape is the notch itself; the open shape has the same path elements, so Core Animation can interpolate between them.

### Opening and closing (Full animation)
- **Two stages:** the notch drops a little while still narrow (28 ms), opens up a touch too far (by 0.1 s) and settles (0.28 s in total). The content is there from the first frame and the outline uncovers it, so the whole list can be read about 0.1 s after the opening starts, while the shape is still settling. Closing folds back into the notch in 0.3 s. These are `CAKeyframeAnimation`s on the path (and its shadow), drawn by the render server at the display's refresh rate.
- The content sits in a view masked by the same animated outline, so while the body grows out of the notch the content only shows inside it.
- The window is first committed at the closed, notch-sized (invisible) state, so the first-frame cost of showing a window is paid before anything moves. Usually that happens before the opening, in the head start described above.
- What the shelf is laid out for is remembered (items, their labels and picture sizes, settings, screen). While that stays the same, the next opening lays nothing out.
- The items don't come in one by one any more: with 16 of them that took 0.6 s until the last could be read. (0.4.0 moved pictures of the items instead, which were empty when the panel had just been started: the list showed after 1.1 s. Only the appearance of the window was measured then, not when the list can be read.)
- The selection highlight is one shape behind the items that only changes position, with a stiff spring (response 0.14 s, no bounce) that leaves already moving. The selected item and the item frames live in their own small observable object, so moving the pointer re-renders the highlight and the footer line, not the shelf. Before, every hover re-rendered the whole shelf and redrew the rows' text and icons on the CPU on every animation frame.
- Which item is selected follows the pointer from the raw mouse-moved stream (global and local event monitors), hit-tested against the recorded item frames. SwiftUI's hover callbacks come from tracking areas, and the window server serves those unreliably to a window of an app that isn't active, which the shelf never makes All Menus: some arrive late, some never.
- Taller than the screen allows (40 pt short of its bottom), the items between header and footer scroll in a SwiftUI `ScrollView`. Item frames are recorded in the scrolled content's own space, so scrolling changes no frame and re-renders nothing; the scroll position comes from the NSScrollView (its clip view's bounds notifications) and turns them into the shelf's space for hit-testing, action cards and flights, which only count items inside the scrolling area. Scrolling re-selects the item under the resting pointer. The arrow keys scroll the selected item into view. An end with more past it fades (a Core Animation gradient mask on the scroll view, set only while needed: a SwiftUI `.mask` made SwiftUI redraw the whole area for every frame of the highlight's movement and of scrolling, dropping 60 % of the frames) and shows a chevron; the pointer resting there scrolls that way, 180–900 pt/s by depth, selecting nothing, like the arrows of a long menu. A new search starts at the top.
- Grid ⇄ list while the shelf is open (the header toggle, ⌘1 / ⌘2) is one movement on the render server, the FLIP technique (First, Last, Invert, Play). Copies of the content in both layouts are laid out off screen and pictured without the selection highlight, with every item's frame and the other layout's size, ahead of the click: while the shelf is idle (open for 2.5 s, pointer resting, no typing), when the pointer heads for the toggle, or when ⌘ goes down. That work (30–80 ms) runs in five steps of 5–50 ms, one per run-loop turn. At the click, the picture of the current layout covers the live content; the outline springs to the new size; each item's two pictures (old and new, cut from the two pictures) travel together from the old frame to the new one with the same spring and cross-fade; the header, section titles and footer slide without stretching; the highlight travels on its own layer. These animations are committed before the live content is told to change in any way, including its published sizes and frame: changed earlier, SwiftUI drew the old layout again at the new size inside the commit (20–40 ms before anything moved). So the click costs 1–3 ms of the main thread, and SwiftUI lays out the new layout (hidden under the cover, 30–60 ms) while the animations run on the render server. The pictures are the CGImages cacheDisplay made, shown through `contentsRect` windows; redrawn into an sRGB IOSurface they shifted saturated colors. The live content fades in at 0.2 s, when the spring has 1.5 % of the way left, and the pictures go at 0.36 s. With scrolling, the pictures are made at the current scroll position and at one for the other layout that keeps the anchor item (the selected one if in view, else the first in view) at the same height in view; only items in view at both ends fly, cut to the scrolling area; the live content is scrolled there before it fades in. The pictures get the ends' fade drawn in, since cacheDisplay doesn't draw the mask.
- The **Simple** animation mode is a 0.16 s fade; **Off** is instant. macOS "Reduce motion" turns Full into Simple.

### Size
The size is measured once when the shelf opens and stays fixed while it is open.
- **Search** changes results inside that frame: the grid dims tiles that don't match, in place; the list gathers the matches at the top, with the footer kept at the bottom.
- A capture that arrives while the shelf is open replaces the icons it opened with, except where the size differs: tile sizes never change while it is open.
- Measurement uses a fresh SwiftUI view identity every time; reusing the old one could return the size from before the latest model change.

### Keyboard and focus
- Opened by the shortcut or a notch click, the shelf takes the keyboard right away.
- Opened by resting the pointer on the notch, it doesn't (so a pointer brushing the notch never steals typing). It takes the keyboard once the pointer is over the shelf or the search box is clicked, and it closes when the pointer leaves.
- The shelf receives raw key events, not input-method text. With the Korean 2-set (Dubeolsik) layout active, typed Latin keys are mapped to jamo and composed into syllables by the app itself; search matches on the typed jamo, so in-between composition states never hide a result, and initial-consonant (choseong) search works too.

## Picking an item: the flight
- The clicked icon lifts off its tile and travels to the item. The tile background shrinks to the glyph and fades on the way; the destination glows before the icon arrives; on arrival the real menu opens (about 0.45 s).
- **Visible item:** the icon travels below the menu bar and rises straight up into the bar right under the item, so its path never crosses the notch.
- **Hidden item** (behind the notch, touching it, or not drawn at all): it really lives behind the notch, so the icon is drawn into the notch. It travels below the menu bar to just under the notch, rises, shrinks and disappears while the notch's lower edge glows, and the menu opens. On a display without a notch it fades out just under the menu bar, where the menu opens.
- The flight is Core Animation on a separate click-through overlay window. When the icon lands where a menu is about to open, the overlay drops below menu level so nothing covers the menu.

## Items not in the menu bar
System Settings → Menu Bar has a switch per app. No API sets it, so `MenuBarSwitch` presses it the way a user would: it opens that pane (`x-apple.systempreferences:com.apple.ControlCenter-Settings.extension`) without activating Settings, finds the row by the app's name (exact first, then ignoring case; exactly one row and one switch on it), reads the value, presses it through Accessibility and reads it back. Settings is closed again if it wasn't open; if anything goes wrong it is left open at that pane for the user.
- An item not shown in any menu bar is still exposed by its app through Accessibility, outside any menu bar: an app started with the switch off reports the lower left corner of the screen, one switched off while running keeps its last spot moved just above the bar. Apps that hide their own item (an option in the app) look the same, so the shelf says "not in the menu bar", not "switched off"; showing such an item finds its switch already on and says so.
- Measured with a test app: a menu item opens by `AXPress` with the switch off, and its menu shows below the menu bar near the notch. An item that reacts only to clicks can't be clicked (there's nothing to click), so its app is opened again.
- Items not in the menu bar are never clicked and fly into the notch.
- Moving items to reorder the menu bar was tried and dropped: when there isn't room for all of them, macOS decides which to hide, so the result can't be promised (`spike/menubar-order/FINDINGS.md`).

## Right-click: the action card
A right-click (or two-finger click) on an item opens a card in the shelf's own style instead of a system menu: the item's state (in the menu bar, hidden behind the notch, not in the menu bar) and what can be done: open it, hide it from the menu bar or show it again (whichever fits its state), pin or unpin it, and quit its app (apart, under a divider; not for macOS's own items).
- The click is caught by a local event monitor on the shelf's window and matched to an item by the frames the item views report in the shelf content's coordinate space: in the list the icon's frame stands for the whole row at its height, in the grid the frame is the whole tile and the gaps between tiles count half to each side.
- The card sits below the item, or above it when there's no room, over the content, so the shelf keeps its size. A click elsewhere in the shelf or esc closes it.
- Hiding or showing keeps the shelf open. While it runs (the System Settings window flashes up), the item is dimmed with a spinner and can't be clicked, the footer says what is happening, and every other show/hide is unavailable: one at a time. When done, the menu bar is read again and the item moves to its section.
- Quitting asks the app to terminate (`NSRunningApplication.terminate`), like its own Quit command; once it has quit, the menu bar is read again.

## Spacing
A status item is as wide as its content plus a spacing, 16 points by default, which AppKit reads from the preferences of the item's app (`NSStatusItemSpacing`) when the app creates the item. Measured with a test app: the width is content + spacing for fixed and variable lengths, from 2 to 16, and icons aren't clipped. `MenuBarSpacing` writes 8 (Narrow) or 2 (Narrowest) for the apps chosen in Settings.
- What an app had before is remembered and put back; every write is read back before it counts.
- The change shows once the app has been opened again: whether a running app already uses it is told by its start time. Reopening happens only when asked for, after a confirmation.
- Sandboxed apps are left out: their preferences are in a container macOS guards. macOS's own items are left out, too.
- Narrow items don't disturb the icon images: the background removal test gives the same result at 2 as at 16 points.

## Settings and data
- Preferences are stored in the app's defaults domain (`local.allmenus`). The app was first called MenuShelf (`local.menushelf`); preferences saved under that identifier are moved over once on first launch.
- Global shortcut: Carbon `RegisterEventHotKey` (no extra permission). Its modifiers going down are seen by a listen-only event tap for modifier keys. The notch: see [Two processes](#two-processes).
