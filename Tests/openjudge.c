// Judge for how long the shelf takes to appear, from outside the app: sends the trigger (the shortcut, or the pointer
// entering the notch), then asks the window server every 0.3 ms for a visible window of the app (or of a process it
// started). Works the same for any version of All Menus, because it knows nothing about its insides.
//
//   clang -O2 Tests/openjudge.c -o Tests/openjudge -framework Carbon
//   openjudge <pid> key  <count> [pause between openings, s] [modifiers' head start, ms]
//   openjudge <pid> hover <count> [pause]            (moves the pointer into the notch and back)
//
// The shortcut it sends is ⌃⌥⇧⌘ + key code 80 (F19; function keys carry the fn flag), so it can't meet a shortcut in real use.
#include <Carbon/Carbon.h>
#include <libproc.h>
#include <time.h>
#include <unistd.h>

static double ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static pid_t root;

static bool ours(pid_t p) {
    if (p == root) return true;
    struct proc_bsdinfo i;
    return proc_pidinfo(p, PROC_PIDTBSDINFO, 0, &i, sizeof i) == sizeof i && (pid_t)i.pbi_ppid == root;
}

/// A window of the app taller than the menu bar, not transparent.
static bool shown(void) {
    CFArrayRef l = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, 0);
    bool yes = false;
    for (CFIndex i = 0; l && i < CFArrayGetCount(l) && !yes; i++) {
        CFDictionaryRef w = CFArrayGetValueAtIndex(l, i);
        int pid = 0; double a = 0; CGRect r = CGRectZero;
        CFNumberGetValue(CFDictionaryGetValue(w, kCGWindowOwnerPID), kCFNumberIntType, &pid);
        CFNumberGetValue(CFDictionaryGetValue(w, kCGWindowAlpha), kCFNumberDoubleType, &a);
        CGRectMakeWithDictionaryRepresentation(CFDictionaryGetValue(w, kCGWindowBounds), &r);
        yes = r.size.height > 60 && a > 0.01 && ours(pid);
    }
    if (l) CFRelease(l);
    return yes;
}

static void key(CGKeyCode c, bool down, CGEventFlags f) {
    CGEventRef e = CGEventCreateKeyboardEvent(0, c, down);
    CGEventSetFlags(e, f); CGEventPost(kCGHIDEventTap, e); CFRelease(e);
}
static void mods(bool down) {
    CGKeyCode k[] = {59, 58, 56, 55}; CGEventFlags f[] = {kCGEventFlagMaskControl, kCGEventFlagMaskAlternate, kCGEventFlagMaskShift, kCGEventFlagMaskCommand}, all = 0;
    if (down) for (int i = 0; i < 4; i++) { all |= f[i]; key(k[i], true, all); }
    else { all = f[0] | f[1] | f[2] | f[3]; for (int i = 3; i >= 0; i--) { all &= ~f[i]; key(k[i], false, all); } }
}
static const CGEventFlags ALL = kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift | kCGEventFlagMaskCommand | kCGEventFlagMaskSecondaryFn;
static void hot(int head) { mods(true); usleep(head * 1000); key(80, true, ALL); }
static void hotUp(void) { key(80, false, ALL); mods(false); }
static void move(CGPoint p) { CGEventRef e = CGEventCreateMouseEvent(0, kCGEventMouseMoved, p, 0); CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
static int cmp(const void *a, const void *b) { double d = *(double *)a - *(double *)b; return d < 0 ? -1 : d > 0; }

int main(int c, char **v) {
    if (c < 4) return 2;
    root = atoi(v[1]);
    bool hover = !strcmp(v[2], "hover");
    int n = atoi(v[3]), missed = 0, got = 0;
    double pause = c > 4 ? atof(v[4]) : 1, t[100];
    int head = c > 5 ? atoi(v[5]) : 90;
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    CGEventRef z = CGEventCreate(0); CGPoint home = CGEventGetLocation(z); CFRelease(z);
    CGPoint notch = {b.origin.x + b.size.width / 2, b.origin.y + 6}, away = {notch.x, b.origin.y + b.size.height - 60};
    for (int i = 0; i < n && i < 100; i++) {
        double t0;
        if (hover) {
            for (int k = 0; k <= 12; k++) { move((CGPoint){notch.x, away.y + (notch.y + 60 - away.y) * k / 12.0}); usleep(8000); }
            t0 = ms(); move(notch);
        } else {
            mods(true); usleep(head * 1000);
            if (shown()) { printf("(already open) "); hotUp(); usleep(1000000); continue; }
            t0 = ms(); key(80, true, ALL);
        }
        double end = t0 + 1500; bool ok = false;
        while (ms() < end) { if (shown()) { ok = true; break; } usleep(300); }
        double d = ms() - t0;
        if (!hover) hotUp();
        if (getenv("AM_TIMING")) fprintf(stderr, "%.1f judge: trigger; seen at %.1f\n", t0, t0 + d);
        if (ok) { t[got++] = d; printf("%.1f ", d); } else { missed++; printf("missed "); if (missed > 2 && !got) { hover ? move(home) : hotUp(); puts("\ngiving up"); return 1; } }
        fflush(stdout);
        usleep(900000);
        if (hover) move(away); else { hot(20); hotUp(); }
        for (int k = 0; k < 150 && shown(); k++) usleep(20000);
        usleep(pause * 1e6);
    }
    if (hover) move(home);
    qsort(t, got, sizeof *t, cmp);
    printf("\n%s: median %.1f ms, best %.1f, worst %.1f (n=%d, missed %d)\n", v[2], got ? t[got / 2] : -1, got ? t[0] : -1, got ? t[got - 1] : -1, got, missed);
    return missed ? 1 : 0;
}
