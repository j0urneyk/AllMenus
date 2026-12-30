// The part of All Menus that is always running: it notices the pointer at the notch and the shortcut, and starts the
// panel (AllMenusPanel, everything with a user interface) only when it is needed. Kept in C without AppKit, because
// AppKit alone takes more memory than all of this (see docs/how-it-works.md, "Two processes").
//
// Nothing here polls. The window server reports the pointer entering and leaving an invisible window that lies exactly
// on the notch; the shortcut is a Carbon hot key; the panel is told what to do over a socket.
//
// Agent -> panel, one byte each:
//   l  started with the app      w  get ready, an opening may follow   u  it didn't
//   h  open (pointer rests on the notch)   c  open (notch clicked)   k  open or close (shortcut)
//   s  show the settings         d  the displays changed
// Panel -> agent, one line each:
//   g x y w h;…  where the notches are (global, top-left origin)
//   p  preferences changed       r  let go of the shortcut (a new one is being recorded)
//   x n  nothing to do any more, after n bytes: closing the socket is the permission to quit
//   q  quit All Menus
//
// With arguments (--list, --render-ui, …) it only hands over to the panel program.
#include <Carbon/Carbon.h>
#include <crt_externs.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern void RunApplicationEventLoop(void);        // no longer in the 64-bit headers, still what runs Carbon events
extern CGEventRef CopyEventCGEvent(EventRef);

#pragma mark Panel process

static char panelPath[PATH_MAX];
static int channel = -1;
static dispatch_source_t reading;
static uint8_t sent;
static char notchArg[256] = "AM_NOTCHES=";

static void hear(char *line);

static void hangUp(void) {
    if (channel < 0) return;
    channel = -1;
    dispatch_source_cancel(reading);   // closes the socket
    dispatch_release(reading); reading = NULL;
}

static void readPanel(void *ctx) {
    static char buf[1024]; static size_t have;
    if (channel < 0) return;
    ssize_t n = read(channel, buf + have, sizeof buf - 1 - have);
    if (n < 0 && (errno == EAGAIN || errno == EINTR)) return;
    if (n <= 0) { have = 0; hangUp(); return; }
    have += n; buf[have] = 0;
    char *start = buf, *nl;
    while ((nl = strchr(start, '\n'))) { *nl = 0; hear(start); start = nl + 1; if (channel < 0) { have = 0; return; } }
    have = strlen(start);
    if (have >= sizeof buf - 1) have = 0;
    memmove(buf, start, have);
}

static void closeFd(void *fd) { close((int)(intptr_t)fd); }
static void reap(void *src) {
    pid_t p = (pid_t)dispatch_source_get_handle(src);
    struct rusage r;
    if (wait4(p, NULL, WNOHANG, &r) == p && getenv("AM_TIMING"))
        fprintf(stderr, "agent: the panel is gone, it took %.0f ms of CPU\n", (r.ru_utime.tv_sec + r.ru_stime.tv_sec) * 1e3 + (r.ru_utime.tv_usec + r.ru_stime.tv_usec) / 1e3);
    dispatch_source_cancel(src); dispatch_release(src);
}

static void startPanel(void) {
    int s[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, s)) return;
    fcntl(s[0], F_SETFL, O_NONBLOCK);
    int on = 1; setsockopt(s[0], SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
    posix_spawn_file_actions_t fa; posix_spawn_file_actions_init(&fa);
    for (int i = 0; i < 3; i++) posix_spawn_file_actions_addinherit_np(&fa, i);
    posix_spawn_file_actions_adddup2(&fa, s[1], 3);
    posix_spawnattr_t at; posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT);
    char **old = *_NSGetEnviron(); int n = 0; while (old[n]) n++;
    char *env[n + 2]; int k = 0;
    for (int i = 0; i < n; i++) if (strncmp(old[i], "MallocSpaceEfficient=", 21)) env[k++] = old[i];
    env[k++] = notchArg; env[k] = NULL;
    char *argv[] = {panelPath, "--panel", NULL};
    pid_t pid = 0;
    int err = posix_spawn(&pid, panelPath, &fa, &at, argv, env);
    posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&at);
    close(s[1]);
    if (err) { close(s[0]); return; }
    channel = s[0]; sent = 0;
    reading = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, channel, 0, dispatch_get_main_queue());
    dispatch_set_context(reading, (void *)(intptr_t)channel);
    dispatch_source_set_event_handler_f(reading, readPanel);
    dispatch_source_set_cancel_handler_f(reading, closeFd);
    dispatch_resume(reading);
    dispatch_source_t end = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, pid, DISPATCH_PROC_EXIT, dispatch_get_main_queue());
    dispatch_set_context(end, end);
    dispatch_source_set_event_handler_f(end, reap);
    dispatch_resume(end);
}

/// Tells the panel, starting it if it isn't there. One that just died is replaced.
static void tell(char what) {
    if (getenv("AM_TIMING")) fprintf(stderr, "%.1f agent: %c\n", clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6, what);
    if (channel < 0 && what == 'u') return;
    for (int i = 0; i < 2; i++) {
        if (channel < 0) startPanel();
        if (channel < 0) return;
        if (write(channel, &what, 1) == 1) { sent++; return; }
        hangUp();
    }
}

#pragma mark Preferences

static struct { bool hover, click, hotkey; double delay; UInt32 code, mods; } prefs;

static bool prefBool(CFStringRef k, bool d) { Boolean ok; bool v = CFPreferencesGetAppBooleanValue(k, kCFPreferencesCurrentApplication, &ok); return ok ? v : d; }
static long number(const char *json, const char *key, long d) { const char *p = strstr(json, key); return p && (p = strchr(p, ':')) ? strtol(p + 1, NULL, 10) : d; }

static void readPrefs(void) {
    CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication);
    prefs.hover = prefBool(CFSTR("hoverToOpen"), true);
    prefs.click = prefBool(CFSTR("clickNotchToOpen"), true);
    prefs.hotkey = prefBool(CFSTR("hotkeyEnabled"), true);
    prefs.delay = 0.1;
    CFTypeRef v = CFPreferencesCopyAppValue(CFSTR("hoverDelay"), kCFPreferencesCurrentApplication);
    if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue(v, kCFNumberDoubleType, &prefs.delay);
    if (v) CFRelease(v);
    prefs.code = kVK_ANSI_M; prefs.mods = controlKey | optionKey;
    v = CFPreferencesCopyAppValue(CFSTR("hotkey"), kCFPreferencesCurrentApplication);   // JSON, as Swift's KeyCombo writes it
    if (v && CFGetTypeID(v) == CFDataGetTypeID()) {
        char json[200] = {0};
        CFDataGetBytes(v, CFRangeMake(0, MIN(CFDataGetLength(v), (CFIndex)sizeof json - 1)), (UInt8 *)json);
        prefs.code = (UInt32)number(json, "keyCode", prefs.code);
        prefs.mods = (UInt32)number(json, "carbonModifiers", prefs.mods);
    }
    if (v) CFRelease(v);
    // Tests: another shortcut and no notch, so a copy under test doesn't answer along with the installed app.
    const char *t = getenv("AM_HOTKEY");
    if (t) { prefs.hotkey = true; sscanf(t, "%u,%u", &prefs.code, &prefs.mods); }
    if (getenv("AM_TIMING")) fprintf(stderr, "agent: hover %d click %d delay %.2f shortcut %d (%u, %u)\n", prefs.hover, prefs.click, prefs.delay, prefs.hotkey, prefs.code, prefs.mods);
    if (getenv("AM_NO_NOTCH")) prefs.hover = prefs.click = false;
}

#pragma mark Notch

static CGRect notches[4];
static int notchCount;
static uint32_t windows[4];

// The window server's own interface (what AppKit's windows and tracking areas are made of), found at run time.
static int (*SLSMainConnectionID)(void);
static CGError (*CGSNewRegionWithRect)(CGRect *, CFTypeRef *);
static CGError (*SLSNewWindow)(int, int, float, float, CFTypeRef, uint32_t *);
static CGError (*SLSReleaseWindow)(int, uint32_t);
static CGError (*SLSSetWindowLevel)(int, uint32_t, int);
static CGError (*SLSSetWindowTags)(int, uint32_t, uint64_t *, int);
static CGError (*SLSSetWindowOpacity)(int, uint32_t, bool);
static CGContextRef (*SLWindowContextCreate)(int, uint32_t, CFDictionaryRef);
static CGError (*SLSOrderWindow)(int, uint32_t, int, uint32_t);
static CGError (*SLSAddTrackingRect)(int, uint32_t, CGRect);

static bool loadServer(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
#define FIND(f) if (!(*(void **)&f = h ? dlsym(h, #f) : NULL)) return false
    FIND(SLSMainConnectionID); FIND(CGSNewRegionWithRect); FIND(SLSNewWindow); FIND(SLSReleaseWindow); FIND(SLSSetWindowLevel);
    FIND(SLSSetWindowTags); FIND(SLSSetWindowOpacity); FIND(SLWindowContextCreate); FIND(SLSOrderWindow); FIND(SLSAddTrackingRect);
    return true;
}

static bool inNotch(void) {
    CGEventRef e = CGEventCreate(NULL); CGPoint p = CGEventGetLocation(e); CFRelease(e);
    for (int i = 0; i < notchCount; i++) if (CGRectContainsPoint(CGRectInset(notches[i], -0.5, -0.5), p)) return true;
    return false;
}

static void leave(void);
static dispatch_source_t fallback;
static void look(void *ctx);

static void placeWindows(void) {
    static int ok = -1;
    if (ok < 0) ok = loadServer() && !getenv("AM_POLL");
    if (ok) {
        int c = SLSMainConnectionID();
        for (int i = 0; i < 4; i++) if (windows[i]) { SLSReleaseWindow(c, windows[i]); windows[i] = 0; }
        for (int i = 0; i < notchCount && (prefs.hover || prefs.click); i++) {
            CGRect r = {CGPointZero, notches[i].size}; CFTypeRef region = NULL;
            CGSNewRegionWithRect(&r, &region);
            if (SLSNewWindow(c, 2, notches[i].origin.x, notches[i].origin.y, region, &windows[i])) windows[i] = 0;
            if (region) CFRelease(region);
            if (!windows[i]) { ok = false; break; }
            // Not faded by Mission Control, no shadow, on every space (full-screen ones too), never activates us.
            uint64_t tags = 1 << 1 | 1 << 3 | 1 << 8 | 1 << 11 | 1 << 16;
            SLSSetWindowTags(c, windows[i], &tags, 64);
            SLSSetWindowOpacity(c, windows[i], false);
            // A new window is white, and that shows: beside the notch's round corners, in screenshots and on a shared screen.
            CGContextRef g = SLWindowContextCreate(c, windows[i], NULL);
            if (!g) { ok = false; break; }
            CGContextClearRect(g, r);
            CGContextFlush(g);
            CGContextRelease(g);
            // Above the shelf (a pop-up menu's level): the pointer leaving the notch is seen while the shelf is open too.
            SLSSetWindowLevel(c, windows[i], CGWindowLevelForKey(kCGPopUpMenuWindowLevelKey) + 1);
            SLSOrderWindow(c, windows[i], 1, 0);
            if (SLSAddTrackingRect(c, windows[i], r)) { ok = false; break; }
        }
    }
    if (!ok) for (int i = 0; i < 4; i++) if (windows[i]) { SLSReleaseWindow(SLSMainConnectionID(), windows[i]); windows[i] = 0; }
    if (!ok && !fallback && notchCount) {
        // A macOS without these functions: look where the pointer is ten times a second instead.
        fallback = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(fallback, DISPATCH_TIME_NOW, NSEC_PER_SEC / 10, NSEC_PER_SEC / 50);
        dispatch_source_set_event_handler_f(fallback, look);
        dispatch_resume(fallback);
    }
}

/// One stay of the pointer on the notch: opens the shelf at most once.
static bool inside, warmed, fired;
static uintptr_t visit;

static void after(double s, dispatch_function_t f, uintptr_t ctx) { dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_main_queue(), (void *)ctx, f); }

static void getReady(void *v) {
    // Still here a moment later: not just passing on the way along the menu bar.
    if ((uintptr_t)v != visit || !inside || fired || !inNotch()) return;
    warmed = true; tell('w');
}
static void rested(void *v) {
    if ((uintptr_t)v != visit || !inside || fired) return;
    if (!inNotch()) { leave(); return; }
    fired = true; tell('h');
}
static void enter(void) {
    if (inside) return;
    inside = true; warmed = fired = false; visit++;
    if (prefs.hover || prefs.click) after(0.015, getReady, visit);
    if (prefs.hover) after(prefs.delay, rested, visit);
}
static void leave(void) {
    if (!inside) return;
    inside = false; visit++;
    if (warmed && !fired) tell('u');
}
static void look(void *ctx) { if (prefs.hover || prefs.click) inNotch() ? enter() : leave(); }

static OSStatus onMouse(EventHandlerCallRef r, EventRef e, void *u) {
    if (getenv("AM_TIMING")) { CGEventRef g = CGEventCreate(NULL); CGPoint p = CGEventGetLocation(g); CFRelease(g); fprintf(stderr, "%.1f agent: mouse kind %d at %.0f,%.0f in %d inside %d\n", clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6, GetEventKind(e), p.x, p.y, inNotch(), inside); }
    switch (GetEventKind(e)) {
        case kEventMouseEntered: enter(); break;
        case kEventMouseExited: if (!inNotch()) leave(); break;
        case kEventMouseDown: if (prefs.click && inNotch()) { fired = true; tell('c'); } break;
    }
    return eventNotHandledErr;
}

#pragma mark Shortcut

static EventHotKeyRef hotkey;
static bool held;      // its modifiers are down: the key itself comes next, about a tenth of a second later
static CFMachPortRef tap;

static OSStatus onHotKey(EventHandlerCallRef r, EventRef e, void *u) { held = false; tell('k'); return noErr; }

static CGEventRef onModifiers(CGEventTapProxy p, CGEventType t, CGEventRef e, void *u) {
    if (t == kCGEventTapDisabledByTimeout || t == kCGEventTapDisabledByUserInput) { CGEventTapEnable(tap, true); return e; }
    CGEventFlags f = CGEventGetFlags(e);
    UInt32 m = (f & kCGEventFlagMaskCommand ? cmdKey : 0) | (f & kCGEventFlagMaskShift ? shiftKey : 0) | (f & kCGEventFlagMaskAlternate ? optionKey : 0) | (f & kCGEventFlagMaskControl ? controlKey : 0);
    // One modifier alone (⌘, ⇧) is pressed all day: only a combination of two or more is worth getting ready for.
    bool now = hotkey && m == prefs.mods && (m & (m - 1));
    if (now && !held) tell('w');
    if (!now && held && !m) tell('u');
    if (now || !m) held = now;
    return e;
}

static void applyPrefs(void) {
    if (hotkey) { UnregisterEventHotKey(hotkey); hotkey = NULL; }
    if (prefs.hotkey) RegisterEventHotKey(prefs.code, prefs.mods, (EventHotKeyID){'AMhk', 1}, GetApplicationEventTarget(), 0, &hotkey);
    if (!tap && AXIsProcessTrusted()) {
        tap = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap, kCGEventTapOptionListenOnly, CGEventMaskBit(kCGEventFlagsChanged), onModifiers, NULL);
        if (tap) { CFRunLoopSourceRef s = CFMachPortCreateRunLoopSource(NULL, tap, 0); CFRunLoopAddSource(CFRunLoopGetMain(), s, kCFRunLoopCommonModes); CFRelease(s); }
    }
    if (tap) CGEventTapEnable(tap, hotkey != NULL);
}

#pragma mark Everything else

static void hear(char *line) {
    switch (line[0]) {
        case 'g': {
            CGRect r[4]; int n = 0;
            for (char *p = line + 1; n < 4 && sscanf(p, "%lf %lf %lf %lf", &r[n].origin.x, &r[n].origin.y, &r[n].size.width, &r[n].size.height) == 4; ) {
                n++; if (!(p = strchr(p, ';'))) break; p++;
            }
            if (n == notchCount && !memcmp(r, notches, n * sizeof *r)) break;
            memcpy(notches, r, n * sizeof *r); notchCount = n;
            snprintf(notchArg + 11, sizeof notchArg - 11, "%s", line + 1);
            placeWindows();
            break;
        }
        case 'p': {
            bool had = prefs.hover || prefs.click;
            readPrefs(); applyPrefs();
            if (had != (prefs.hover || prefs.click)) placeWindows();
            break;
        }
        case 'r': if (hotkey) { UnregisterEventHotKey(hotkey); hotkey = NULL; } break;
        case 'x': if ((uint8_t)atoi(line + 1) == sent) hangUp(); break;   // else something for it is under way: it stays
        case 'q': exit(0);
    }
}

static OSErr onReopen(const AppleEvent *e, AppleEvent *r, SRefCon c) { tell('s'); return noErr; }
static OSErr onQuit(const AppleEvent *e, AppleEvent *r, SRefCon c) { exit(0); }   // the panel sees the socket close

static uintptr_t displayChange;
static void displaysSettled(void *v) { if ((uintptr_t)v == displayChange) tell('d'); }
static void onDisplays(CGDirectDisplayID d, CGDisplayChangeSummaryFlags f, void *u) { if (!(f & kCGDisplayBeginConfigurationFlag)) after(1.5, displaysSettled, ++displayChange); }

int main(int argc, char **argv) {
    uint32_t n = sizeof panelPath - 5;
    if (_NSGetExecutablePath(panelPath, &n)) return 1;
    strcat(panelPath, "Panel");
    if (argc > 1) { argv[0] = panelPath; execv(panelPath, argv); perror(panelPath); return 1; }

    readPrefs();
    EventTypeSpec mouse[] = {{kEventClassMouse, kEventMouseEntered}, {kEventClassMouse, kEventMouseExited}, {kEventClassMouse, kEventMouseDown}};
    InstallEventHandler(GetEventDispatcherTarget(), onMouse, 3, mouse, NULL, NULL);
    EventTypeSpec key = {kEventClassKeyboard, kEventHotKeyPressed};
    InstallEventHandler(GetApplicationEventTarget(), onHotKey, 1, &key, NULL, NULL);
    applyPrefs();
    AEInstallEventHandler(kCoreEventClass, kAEReopenApplication, NewAEEventHandlerUPP(onReopen), 0, false);
    AEInstallEventHandler(kCoreEventClass, kAEQuitApplication, NewAEEventHandlerUPP(onQuit), 0, false);
    CGDisplayRegisterReconfigurationCallback(onDisplays, NULL);
    tell('l');   // reads the menu bar once, reports the notches, shows the permission guide if needed
    RunApplicationEventLoop();
    return 0;
}
