# Development

## Requirements
- macOS 14 or later (Liquid Glass shelf style needs macOS 26), Apple silicon
- Xcode command line tools (`swiftc`, `clang`, `codesign`, `iconutil`), Python 3

There is no Xcode project: `build.sh` compiles `Sources/*.swift` with `swiftc` and `Agent/main.c` with `clang`, and assembles the app bundle with both programs in it.

## Build
```bash
./build.sh                                  # writes "All Menus.app" next to the script
cp -R "All Menus.app" ~/Applications/
open ~/Applications/"All Menus.app"
```
`build.sh` also generates the app icon (once, from `Tools/MakeIcon.swift`) and the localized strings (every build, from `Tools/strings.py`).

## Signing and keeping permissions
macOS ties the Accessibility and Screen Recording permissions to the app's code signature. An ad hoc signature changes with every build, so permissions would have to be granted again after each one. To avoid that, create a local signing certificate once:
```bash
./Tools/make_signing_cert.sh
```
This creates a self-signed **"All Menus Local Signing"** certificate (valid for 10 years) in your login keychain. `build.sh` uses it when present, so the requirement macOS checks (`identifier "local.allmenus" and certificate leaf = H"…"`) stays the same across builds. Without it, `build.sh` falls back to ad hoc signing.
- The certificate's trust settings are not changed; Keychain Access showing it as "not trusted" is expected and signing works anyway.
- If permissions stop working after the signature changed (for example the first build after creating the certificate): in System Settings → Privacy & Security → Accessibility (and Screen & System Audio Recording), select All Menus, remove it with −, and add it again with +. Toggling the switch isn't enough, because the old entry was stored for the old signature.
- Remove the certificate with:
  ```bash
  security delete-identity -c "All Menus Local Signing" ~/Library/Keychains/login.keychain-db
  ```

## Project layout
| Path | What it is |
|---|---|
| `Sources/main.swift` | App delegate, launch, and the command-line test and render modes |
| `Sources/MenuExtras.swift` | Reading menu bar items (Accessibility), hidden detection, opening items, background prefetch |
| `Sources/ItemOpener.swift` | Opening items that ignore a press: real click, remembered click, opening the app again |
| `Sources/MenuBarSwitch.swift` | Showing and hiding apps in the menu bar through System Settings |
| `Sources/MenuBarSpacing.swift` | Spacing of chosen apps' items |
| `Sources/IconCache.swift`, `Sources/Matting.swift` | Capturing icons and separating them from the menu bar background |
| `Sources/ShelfController.swift` | The shelf window: placement, open/close morph, mask, keyboard, auto-dismiss |
| `Sources/ShelfView.swift` | SwiftUI content: shelf path, grid and list layouts, search, caret |
| `Sources/FlyTo.swift` | The flight of a picked icon to the menu bar or into the notch |
| `Agent/main.c` | The program that is always running: notch hover and click, global shortcut, starting the panel |
| `Sources/PanelLink.swift` | The panel's side of the socket to it, and when the panel quits |
| `Sources/LastLook.swift` | The picture of the last shelf, shown while the real one is being made |
| `Sources/SessionMemory.swift` | What was learned about items and has to outlive the panel process |
| `Sources/Triggers.swift` | Where the notch is |
| `Sources/Settings.swift` | Preferences, shortcut model, Korean composition and search |
| `Sources/SettingsWindow.swift`, `Sources/Onboarding.swift`, `Sources/Permissions.swift` | Settings window, permission guide, permission helpers |
| `Sources/L10n.swift` | `L()` for localized text |
| `Sources/DemoContent.swift`, `Sources/DemoRecorder.swift` | Made-up items and the GIF recorder for documentation |
| `Sources/SelfTest.swift`, `Sources/BuiltinSuite.swift`, `Sources/FrameMeter.swift`, `Sources/HoverBench.swift`, `Sources/LayoutBench.swift`, `Sources/ScrollBench.swift` | Verification tools (see [testing.md](testing.md)) |
| `Tests/fixture.swift` | Test app that adds status items of known shape, or overfills the menu bar |
| `Tests/film.swift`, `Tests/keyboard.py`, `Tests/openjudge.c`, `Tests/notchjudge.c` | Judge from outside the app when the list can be read, who has the keyboard, the opening and the notch |
| `Tools/` | Icon generator, translations, localization checker, signing-certificate script |

## Localization
English and Korean. The app follows the macOS language (any other language gets English) unless another one is chosen in Settings → General.
- The choice is stored as `AppleLanguages` in the app's defaults, which is also where macOS keeps its per-app language (System Settings → General → Language & Region → Applications), so the two always agree. The app's own text changes at once (`Localization` looks strings up in the chosen `.lproj`); text macOS draws for the app follows at the next launch.
- All UI text goes through `L("English source text")`; text with values uses format strings, e.g. `L("%ld items", n)`.
- Korean translations live in `Tools/strings.py` (English → Korean). The build writes `Resources/en.lproj` and `Resources/ko.lproj` from it (both are generated and not committed).
- `python3 Tools/check_l10n.py` fails on a key without a Korean translation, a format-specifier mismatch (`%ld`, `%@`) between key and translation, or Korean text anywhere in the project outside the Korean-language feature itself. Lines that are part of that feature (the Hangul tables for Korean search, the 2-set keyboard map, the names Korean macOS gives system items) are tagged `// ko-data`.
- To add a language: write a table like `Tools/strings.py` that generates `<language>.lproj/Localizable.strings`, and add it to the copy list in `build.sh` and to `CFBundleLocalizations`.
- App names, system item names and the text inside icons (such as the clock) come from macOS and the apps, so they follow the system language rather than the app's.

## Documentation images
Images in `docs/images` are made from **demo items** (never the apps on the machine that produced them) over a drawn backdrop:
```bash
"./All Menus.app/Contents/MacOS/AllMenus" --render-docs docs/images -AppleLanguages "(en)"
"./All Menus.app/Contents/MacOS/AllMenus" --record-demo docs/images/demo.gif -AppleLanguages "(en)"
```
- `--render-docs` draws the shelf (grid, list, search), the Appearance settings and the first permission-guide step, off screen.
- `--record-demo` shows the shelf on the notched display for about four seconds, captures **only the shelf's own window** (ScreenCaptureKit, `desktopIndependentWindow`), and lays each frame over the drawn backdrop. It needs Screen Recording permission for the process that runs it.
- `AM_DEMO=1` runs the whole app with demo items; picking one does nothing.

## Environment variables
| Variable | Effect |
|---|---|
| `AM_DEMO=1` | Demo items instead of the real menu bar |
| `AM_TIMING=1` | Print how long each step of starting and opening takes, and what the agent sees and sends |
| `AM_HOTKEY=<key code>,<Carbon modifiers>` | Another shortcut, without changing the setting (80,6912 is ⌃⌥⇧⌘F19) |
| `AM_NO_NOTCH=1` | The notch opens nothing, so a copy under test doesn't answer along with the installed app |
| `AM_LINGER=<seconds>` | How long the panel stays with nothing to do (15) |
| `AM_POLL=1` | Watch the notch without the window server's functions |
| `AM_NOSHADOW`, `AM_NOCONTENT`, `AM_KEEPORDERED` | Experiments used to rule out causes of dropped frames (no shadow, no content, keep the window ordered in) |
| `AM_OFFSTAGE=1` | The shelf is drawn past the edge of the display, for `Tests/film` and `Tests/keyboard.py` |
| `AM_NO_LAST_LOOK=1`, `AM_KEEP_COVER=1` | Without the picture of the last shelf; keep it until the shelf opens |
| `AM_DEMO_CHANGED=1` | One demo item less than at the last look |
| `AM_CLICK_LOG=1` | Print how each item was opened |
| `AM_PROBE_MS` | How long `--openprobe` keeps the shelf open |
| `AM_RENDER_KEYS`, `AM_RENDER_FOCUS` | Search text and focused search box for `--render-notch` |
| `ALLMENUS_ONBOARDING_STEP` | Which permission-guide step to show first |
| `ALLMENUS_KEYCHAIN` | Keychain used by `Tools/make_signing_cert.sh` (testing only) |

## Previous names
The app was first called MenuShelf. On first launch it moves preferences from the old defaults domain (`local.menushelf`) to `local.allmenus`, and the icon cache from `~/Library/Caches/MenuShelf` to `~/Library/Caches/AllMenus`.
