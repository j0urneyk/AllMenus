# All Menus

**Every menu bar item — even the ones hidden behind the notch — in a shelf that grows out of the notch.**

On a MacBook with a notch, menu bar items that don't fit simply disappear. All Menus collects all of them, and clicking one opens **that app's own menu**, exactly as it would from the menu bar.

<p align="center"><img src="docs/images/demo.gif" alt="The shelf growing out of the notch as a list, the selection gliding between rows, the items flying into the grid and back, and the shelf folding back into the notch" width="720"></p>

## Features
- **Out of the notch:** rest the pointer on the notch, click it, or press **⌃⌥M**. The shelf takes only the notch's width at menu bar height and widens below it, so it never covers the menu bar.
- **The real menus:** clicking an item opens the app's actual menu or popover at its spot in the menu bar. The icon flies there first; items hidden behind the notch are drawn into the notch.
- **Hidden items stand out:** items the notch is hiding get their own section and an orange dot.
- **Any number of items:** the shelf stops 40 pt above the bottom of the screen and the items scroll: two-finger scrolling, the arrow keys (the selected item stays in view), or resting the pointer on the faded end that shows a chevron, as in a long menu.
- **Search as you type:** the shelf keeps its size while you search. The grid dims what doesn't match; the list gathers the matches at the top. Korean input and initial-consonant search are supported.
- **Grid or list,** switched right in the shelf (the toggle next to ⚙︎, or ⌘1 / ⌘2): every item flies from its place in one layout to its place in the other. Original-color or monochrome icons, pinning, reordering and hiding items.
- **Real icons:** with Screen Recording allowed, icons look exactly like they do in your menu bar.
- **Smooth:** animations run at the display's refresh rate (up to 120 Hz), and can be simplified or turned off. macOS "Reduce motion" is respected.
- **Light:** while the shelf is closed only a tiny program runs: about 5 MB of memory and practically no CPU. The shelf itself is started the moment it is needed.
- **Right-click an item** for a card with what you can do with it: open it, hide it from the menu bar (or show it again), pin it to the front, or quit its app.
- **Hide apps from the menu bar:** All Menus flips the app's switch in System Settings → Menu Bar for you (its window shows for a moment) and the shelf stays open, showing the progress; the app stays in the shelf, where it still opens. Items not in the menu bar get their own section.
- **Room for more:** chosen apps' menu bar icons can be set closer together, so more of them fit next to the notch.
- **English and Korean,** following the macOS language or set in the app.

<p align="center">
  <img src="docs/images/shelf-grid.png" alt="Grid layout" width="48%">
  <img src="docs/images/shelf-search-grid.png" alt="Searching in the grid: items that don't match are dimmed in place" width="48%">
</p>
<p align="center"><img src="docs/images/shelf-list.png" alt="List layout" width="60%"></p>

## Install
All Menus is built from source (macOS 14 or later, Apple silicon, Xcode command line tools).
```bash
git clone https://github.com/j0urneyk/AllMenus.git
cd AllMenus
./Tools/make_signing_cert.sh     # optional: keeps permissions across rebuilds (see docs/development.md)
./build.sh
cp -R "All Menus.app" ~/Applications/
open ~/Applications/"All Menus.app"
```

### Permissions
On first launch a short guide walks you through two permissions in System Settings → Privacy & Security:
- **Accessibility** (required): to read the menu bar items and open their menus. The guide moves on by itself as soon as it's allowed.
- **Screen Recording** (optional): to show the real icon images. Nothing on screen is saved or sent anywhere; without it, app icons are shown instead. macOS applies this permission after a restart, so the guide has a "Restart to Apply" button.

If a permission is on in the list but All Menus doesn't see it (this happens after the app's signature changes), select All Menus in the list, remove it with −, and add it again with +.

## Use
| | |
|---|---|
| Open | Rest the pointer on the notch (0.1 s by default), click the notch, or press ⌃⌥M |
| Pick an item | Click it, or move with the arrow keys and press ⏎ |
| More items than fit | Scroll with two fingers, or rest the pointer on the end with the chevron |
| Search | Just type; esc clears the search, esc again closes |
| Grid or list | The toggle next to ⚙︎ in the shelf, or ⌘1 / ⌘2 |
| Item actions | Right-click (or two-finger click) an item: open, hide from / show in the menu bar, pin, quit the app. esc or a click elsewhere closes the card |
| Settings | ⚙︎ in the shelf, ⌘, , or open the app again |

When opened by resting on the notch, the shelf closes once the pointer leaves it, and it doesn't take your keystrokes until the pointer is over it (click the search box to type).

### Settings
| Tab | What's there |
|---|---|
| General | Language, open at login, open by resting on / clicking the notch, delay, close when the pointer leaves, shelf position |
| Shortcut | Turn the shortcut on or off, record your own key combination |
| Appearance | Grid or list, shelf style (Out of the Notch / Liquid Glass), icon color, names under icons, group hidden items, animation (Full / Simple / Off), icon flight, trackpad haptics |
| Items | Drag to reorder, ★ to pin, hide or show an app in the menu bar (the eye button), hide items from the shelf |
| Spacing | How close together the menu bar icons of chosen apps are, reopening those apps, putting all back |
| Permissions | Status of both permissions, show the permission guide again |

<p align="center">
  <img src="docs/images/settings-appearance.png" alt="Appearance settings" width="48%">
  <img src="docs/images/onboarding.png" alt="Permission guide" width="48%">
</p>

## Limitations
- Showing or hiding an app in the menu bar presses its switch in System Settings for you. If macOS changes that window, All Menus can't find the switch and leaves the pane open for you to change it.
- Quitting an app from the shelf asks it to quit like its own Quit command; it may ask about unsaved work first.
- An app switched off in the menu bar that reacts only to mouse clicks can't be clicked any more: All Menus opens the app again instead, which usually shows its popover.
- The spacing of sandboxed apps (most App Store apps) and of macOS's own items can't be changed. Before removing All Menus, use Settings → Spacing → Restore All: the spacing is kept in each app's preferences.
- Menus open at the item's real spot in the menu bar (near the notch for hidden items), because they are the apps' real menus.
- A hidden item whose app reacts only to mouse clicks is opened by opening its app again, until it has been opened once while visible. That usually shows the same popover, but an app may show another window, or nothing.
- An icon that has never been drawn on screen is shown with its app icon until it has been.

## Documentation
- [How it works](docs/how-it-works.md): finding items, opening menus, icon images, the shelf's shape and animations, the flight
- [Development](docs/development.md): building, signing and permissions, project layout, localization, documentation images
- [Testing](docs/testing.md): the built-in verification tools and measured results

## License
MIT, see [LICENSE](LICENSE).
