#!/usr/bin/env python3
"""Judge for who has the keyboard: plays the agent for the panel program and asks the window server's log, after each way of
starting or opening it, whether the app took the keyboard from the app in front. Only the shortcut may.

    python3 Tests/keyboard.py ["All Menus.app"]

The shelf is off stage (nothing shows), but the last case takes the keyboard for about a second, and a failing one longer:
don't type while it runs. It stops at the first case that takes the keyboard and shouldn't.
"""
import os, re, socket, subprocess, sys, time

app = sys.argv[1] if len(sys.argv) > 1 else "All Menus.app"
exe = os.path.abspath(app) + "/Contents/MacOS/AllMenusPanel"


def run(steps):
    """steps: (seconds since the start, what the agent says then); returns the panel's own log as (ms, text)."""
    ours, theirs = socket.socketpair()
    env = dict(os.environ, AM_DEMO="1", AM_DEMO_COUNT="16", AM_OFFSTAGE="1", AM_TIMING="1", AM_LINGER="60", AM_NOTCHES="665 0 185 32")

    def child():
        os.dup2(theirs.fileno(), 3)
        os.set_inheritable(3, True)
    start = time.monotonic()
    p = subprocess.Popen([exe, "--panel"], env=env, preexec_fn=child, close_fds=False, stderr=subprocess.PIPE, stdout=subprocess.DEVNULL)
    for at, what in steps:
        time.sleep(max(0, at - (time.monotonic() - start)))
        if what:
            ours.send(what)
    theirs.close(); ours.close()   # the agent is gone: the panel quits
    try:
        out = p.communicate(timeout=3)[1]
    except subprocess.TimeoutExpired:
        p.kill(); out = p.communicate()[1]
    lines = [l for l in out.decode().split("\n") if l and l[0].isdigit()]
    return [(float(l.split()[0]) - start * 1000, l.split(None, 1)[1]) for l in lines]


def taken(since):
    """Whether the app got the keyboard since then: as the front app, or a window of it over the front app."""
    time.sleep(1.5)
    out = subprocess.run(["/usr/bin/log", "show", "--start", time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(since)), "--style", "compact",
                          "--info", "--debug", "--predicate", 'process == "WindowServer" AND subsystem == "com.apple.SkyLight.processes"'],
                         capture_output=True, text=True).stdout
    front = len(re.findall(r"Deferring events from frontmost process PSN \S+ \(All Menus\)", out))
    over = len(re.findall(r"Setting keyThief connectionID: (?!0 )[0-9A-F]+", out))
    if "Process creation" not in out:
        sys.exit("the window server's log says nothing about the app: can't judge")
    return " and ".join((["became the front app"] if front else []) + (["took the keyboard over the front app"] if over else []))


cases = [("ready, but not opened (the pointer passes over the notch)", [(0, b"w"), (0.7, b"u"), (1.0, None)], False),
         ("opened by resting on the notch", [(0, b"w"), (0.083, b"h"), (1.3, None)], False),
         ("opened with nothing prepared", [(0, b"h"), (1.3, None)], False),
         ("started with the app", [(0, b"l"), (1.5, None)], False),
         ("the shortcut", [(0, b"w"), (0.09, b"k"), (1.0, b"k"), (1.6, None)], True)]
failed = False
for name, steps, may in cases:
    since = time.time()
    time.sleep(1)   # the log is asked by the second
    since += 1
    log = run(steps)
    n = taken(since)
    ok = bool(n) == may
    failed = failed or not ok
    print("ok  " if ok else "FAIL", name, "-", n or "left the keyboard alone",
          [f"{t[7:].split(' after')[0]} {ms:.0f} ms" for ms, t in log if t.startswith("start: ") and ("staged" in t or "live" in t)][:2], flush=True)
    if not ok and not may:
        break
print("RESULT FAIL" if failed else "RESULT PASS")
sys.exit(failed)
