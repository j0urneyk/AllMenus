// Judge for noticing the pointer at the notch: sends the pointer in and out n times, from below, from both sides along the
// menu bar and diagonally, at different speeds, staying 30 ms (too short to open anything). Prints how many visits it made;
// the agent run with AM_TIMING=1 logs one "kind 8" (entered) and one "kind 9" (left) for each it saw.
//   clang -O2 Tests/notchjudge.c -o Tests/notchjudge -framework ApplicationServices && Tests/notchjudge 200
#include <ApplicationServices/ApplicationServices.h>
#include <stdio.h>
#include <unistd.h>
static CGPoint now(void) { CGEventRef e = CGEventCreate(0); CGPoint p = CGEventGetLocation(e); CFRelease(e); return p; }
static void move(CGPoint p) { CGEventRef e = CGEventCreateMouseEvent(0, kCGEventMouseMoved, p, 0); CGEventPost(kCGHIDEventTap, e); CFRelease(e); usleep(4000); }
int main(int c, char **v) {
    int n = c > 1 ? atoi(v[1]) : 100, hand = 0;
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    double mx = b.origin.x + b.size.width / 2, y = b.origin.y;
    CGPoint home = now(), from[] = {{mx, y + 200}, {mx - 260, y + 10}, {mx + 260, y + 10}, {mx - 200, y + 160}, {mx + 200, y + 160}}, at[] = {{mx, y + 8}, {mx, y}, {mx - 40, y + 20}, {mx + 40, y + 3}};
    int steps[] = {1, 3, 8, 16};
    for (int i = 0; i < n; i++) {
        CGPoint a = from[i % 5], z = at[(i / 5) % 4]; int k = steps[(i / 3) % 4];
        for (int j = 0; j <= k; j++) move((CGPoint){a.x + (z.x - a.x) * j / k, a.y + (z.y - a.y) * j / k});
        usleep(30000);
        CGPoint p = now(); if (fabs(p.x - z.x) > 2 || fabs(p.y - z.y) > 2) hand++;
        for (int j = k; j >= 0; j--) move((CGPoint){a.x + (z.x - a.x) * j / k, a.y + (z.y - a.y) * j / k});
        usleep(20000);
    }
    move(home);
    printf("%d visits (%d with the pointer moved by hand)\n", n, hand);
}
