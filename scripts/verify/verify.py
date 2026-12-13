#!/usr/bin/env python3
"""Runs VERIFY.md's checklist against a test copy of Monarch.

    python3 scripts/verify/verify.py setup [--identity NAME]   build the helper (once), ask for its permission
    python3 scripts/verify/verify.py run [N…]   all checks, or only checks N…
    python3 scripts/verify/verify.py explore    dump what the helper can see, for writing checks
    python3 scripts/verify/verify.py serve      keep a session open; `send FILE|CODE` runs a snippet in it

`run` quits your Monarch, copies the current Monarch.app as a test copy with
its own bundle ID (so its own settings: your shortcuts, pins and sort orders
are never touched), gives it fixture folders as shortcuts, and drives it
through MonarchVerify. It saves and restores your clipboard, and relaunches
your Monarch at the end. Leave the Mac alone while it runs; moving the mouse
stops the run.

Some checks stay manual: anything you have to see or feel (blink, haptics,
flicker, colours), drags that start in Finder, and Quick Look's own panel
content. The report lists them.
"""
import json, os, plistlib, re, shutil, socket, subprocess, sys, time, traceback, zlib, struct

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HERE = os.path.dirname(os.path.abspath(__file__))
SDK = "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
SUPPORT = os.path.expanduser("~/Library/Application Support/MonarchVerify")
HELPER = os.path.join(SUPPORT, "MonarchVerify.app")
CACHE = os.path.expanduser("~/Library/Caches/com.monarch.verify")   # outside iCloud
COPY = os.path.join(CACHE, "MonarchTestCopy.app")
FIX = os.path.join(CACHE, "fixtures")
VOLUME_NAME = "MonarchVerifyVol"
VOLUME_IMAGE = os.path.join(CACHE, "volume.dmg")
REPORT = os.path.join(CACHE, "report.md")
COPY_ID = "com.monarch.app.verify"

# Key codes
ESC, RETURN, SPACE, UP, DOWN, LEFT, RIGHT, DELETE = 53, 36, 49, 126, 125, 123, 124, 51
PAGE_DOWN, HOME, F5, KEY_C, KEY_F, KEY_I, COMMA, KEY_W = 121, 115, 96, 8, 3, 34, 43, 13


def sh(*cmd, check=True, **kw):
    return subprocess.run(cmd, check=check, capture_output=True, text=True, **kw).stdout


# ---------------------------------------------------------------- setup

IDENTITY_FILE = os.path.join(SUPPORT, "signing-identity")


def signing_identity(arg):
    """The code-signing identity for the helper: `setup --identity NAME`
    saves it for later rebuilds. With a real identity the permission survives
    rebuilds (macOS checks the certificate, not the exact build); ad hoc ("-")
    ties it to one build, so every rebuild needs it switched on again."""
    if arg:
        os.makedirs(SUPPORT, exist_ok=True)
        with open(IDENTITY_FILE, "w") as f:
            f.write(arg)
        return arg
    try:
        with open(IDENTITY_FILE) as f:
            return f.read().strip() or "-"
    except FileNotFoundError:
        return "-"


def build_helper(identity="-"):
    """Builds MonarchVerify.app and signs it with `identity`."""
    exe = os.path.join(HELPER, "Contents", "MacOS")
    os.makedirs(exe, exist_ok=True)
    sh("swiftc", "-O", "-swift-version", "5", "-sdk", SDK, "-target", "arm64-apple-macos13.0",
       os.path.join(HERE, "MonarchVerify", "main.swift"), "-o", os.path.join(exe, "MonarchVerify"))
    with open(os.path.join(HELPER, "Contents", "Info.plist"), "wb") as f:
        plistlib.dump({"CFBundleIdentifier": "com.monarch.verify-helper", "CFBundleName": "MonarchVerify",
                       "CFBundleExecutable": "MonarchVerify", "CFBundlePackageType": "APPL",
                       "LSUIElement": True}, f)
    sh("xattr", "-cr", HELPER)
    sh("codesign", "--force", "--sign", identity, "--identifier", "com.monarch.verify-helper", HELPER)


def make_copy():
    shutil.rmtree(COPY, ignore_errors=True)
    sh("ditto", os.path.join(REPO, "Monarch.app"), COPY)
    sh("/usr/libexec/PlistBuddy", "-c", f"Set :CFBundleIdentifier {COPY_ID}", os.path.join(COPY, "Contents", "Info.plist"))
    sh("xattr", "-cr", COPY)
    sh("codesign", "--force", "--deep", "--sign", "-", COPY)


def png(width, height):
    raw = b"".join(b"\x00" + bytes([200, 120, 40]) * width for _ in range(height))
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def write(path, text="x\n", mtime=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    mode = "wb" if isinstance(text, bytes) else "w"
    with open(path, mode) as f:
        f.write(text)
    if mtime:
        os.utime(path, (mtime, mtime))


def p(*parts):
    return os.path.join(FIX, *parts)


def make_fixtures():
    if os.path.exists(FIX):
        sh("chmod", "-R", "u+rwx", FIX, check=False)
        shutil.rmtree(FIX)
    old = time.time() - 3 * 86400
    for name in ["Inner/inner-one.txt", "Inner/inner-two.txt", "Inner/Deeper/deep.txt",
                 "Second/s.txt", "Third/t.txt", "Fourth/f.txt"]:
        write(p("Alpha", name), mtime=old)
    write(p("Alpha", "alpha-one.txt"), "alpha one\n")
    write(p("Alpha", "report.txt"), "report body\n", mtime=old)
    write(p("Alpha", "old-file.txt"), "old\n", mtime=old)
    write(p("Alpha", "picture.png"), png(64, 48), mtime=old)
    # One of each preview kind, in their own folder so Alpha's peek fits
    # on screen (rows below a peek's bottom edge aren't in the AX tree).
    write(p("Kinds", "picture.png"), png(64, 48), mtime=old)
    write(p("Kinds", "notes.zzqqx"), "zzqqx body text, plain words\n", mtime=old)
    write(p("Kinds", "COPYING"), "copying body text, plain words\n", mtime=old)
    write(p("Kinds", "source.swift"), "let monarchVerify = 1\n", mtime=old)
    sh("textutil", "-convert", "docx", "-output", p("Kinds", "document.docx"), p("Alpha", "report.txt"))
    for i in range(1, 41):               # folders, so one sits at the bottom once scrolled
        os.makedirs(p("Long", f"item-{i:02}"))
    for name in ["z-one.txt", "z-two.txt", "z-sub/z-deep.txt"]:
        write(p("Long", "zz-Folder", name), mtime=old)
    for name in ["Target/t.txt", "drag-me.txt", "drag-me-2.txt", "Pull/pull.txt", "Spring/spring.txt"]:
        write(p("Drop", name), mtime=old)
    os.makedirs(p("Extra"), exist_ok=True)
    write(p("Extra", "extra.txt"), mtime=old)
    for i in range(1, 13):
        write(p(f"S{i:02}", "s.txt"), mtime=old)
    write(p("Gone", "g.txt"))


def mount_volume():
    detach_volume()
    if not os.path.exists(VOLUME_IMAGE):
        sh("hdiutil", "create", "-size", "4m", "-fs", "APFS", "-volname", VOLUME_NAME, "-ov", VOLUME_IMAGE)
    sh("hdiutil", "attach", "-nobrowse", VOLUME_IMAGE)
    write(f"/Volumes/{VOLUME_NAME}/OnVolume/v.txt")


def detach_volume():
    if os.path.exists(f"/Volumes/{VOLUME_NAME}"):
        sh("hdiutil", "detach", "-force", f"/Volumes/{VOLUME_NAME}", check=False)


SHORTCUTS = ["Alpha", "Long", "Drop", "Kinds", "Gone", "OnVolume", "Library"] + [f"S{i:02}" for i in range(1, 13)]


def seed_defaults():
    folders = [p("Alpha"), p("Long"), p("Drop"), p("Kinds"), p("Gone"), f"/Volumes/{VOLUME_NAME}/OnVolume",
               os.path.expanduser("~/Library")] + [p(f"S{i:02}") for i in range(1, 13)]
    out = subprocess.run(["swift", os.path.join(HERE, "seed_defaults.swift"), COPY_ID, *folders],
                         capture_output=True, text=True, env={**os.environ, "SDKROOT": SDK})
    if out.returncode != 0:
        raise RuntimeError(out.stderr)
    shutil.rmtree(p("Gone"))   # its shortcut is now unresolved: a greyed row


def monarch_pids(copy):
    out = sh("ps", "-axo", "pid=,comm=")
    found = []
    for line in out.splitlines():
        pid, _, comm = line.strip().partition(" ")
        if comm.endswith(".app/Contents/MacOS/Monarch") and comm.startswith(COPY) == copy:
            found.append((int(pid), comm.split("/Contents/MacOS/")[0]))
    return found


# ---------------------------------------------------------------- helper session

class Interrupted(Exception):
    pass


TRACE = os.path.join(CACHE, "trace.log")


def trace(line):
    """Every helper call and check step goes to trace.log, for working out
    why a check failed after the run."""
    with open(TRACE, "a") as f:
        f.write(f"{time.strftime('%H:%M:%S')} {line}\n")


class Helper:
    def __init__(self):
        sockdir = os.path.join(CACHE, "s")
        shutil.rmtree(sockdir, ignore_errors=True)
        os.makedirs(sockdir, mode=0o700)
        path = os.path.join(sockdir, "h")
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(path)
        server.listen(1)
        server.settimeout(20)
        subprocess.run(["open", "-n", HELPER, "--args", "--connect", path], check=True)
        try:
            self.conn, _ = server.accept()
        finally:
            server.close()
            os.unlink(path)   # nothing else can connect now
        self.file = self.conn.makefile("rwb")
        hello = self._read()
        if not hello.get("trusted"):
            raise RuntimeError("MonarchVerify has no permission: switch it on in System Settings → "
                               "Privacy & Security → Device Control and Data Access, then run again.")

    def _read(self):
        line = self.file.readline()
        if not line:
            raise RuntimeError("MonarchVerify disconnected")
        return json.loads(line)

    def __call__(self, op, **kw):
        self.file.write((json.dumps({"op": op, **kw}) + "\n").encode())
        self.file.flush()
        r = self._read()
        trace(f"{op} {json.dumps(kw, ensure_ascii=False)[:160]} -> {json.dumps(r, ensure_ascii=False)[:300]}")
        if str(r.get("error", "")).startswith("interrupted"):
            raise Interrupted("you moved the mouse")
        return r

    def close(self):
        try:
            self("quit")
        except Exception:
            pass
        self.conn.close()


# ---------------------------------------------------------------- driving Monarch

class Driver:
    def __init__(self, h):
        self.h = h
        self.screen = h("screens")["screens"][0]
        self.popover_number = None
        self.row_offset = None   # text top minus row top, learned in check 2

    # Elements -------------------------------------------------------
    def find(self, text=None, **spec):
        if text is not None:
            spec["text"] = text
        r = self.h("find", target=spec)
        return r.get("el") if r["ok"] else None

    def find_all(self, text=None, **spec):
        if text is not None:
            spec["text"] = text
        return self.h("findAll", target=spec)["els"]

    def wait(self, text=None, timeout=2.0, gone=False, **spec):
        if text is not None:
            spec["text"] = text
        r = self.h("wait", target=spec, timeout=timeout, gone=gone)
        return (r.get("el") or True) if r["ok"] else None

    def texts(self, within=None):
        """Every label, value and description in the copy's windows."""
        tree = self.h("tree")["tree"]
        out = []

        def walk(n):
            for k in ("title", "value", "desc"):
                if k in n and isinstance(n[k], str):
                    f = n.get("frame")
                    if within is None or (f and inside(f, within)):
                        out.append(n[k])
            for c in n.get("children", []):
                walk(c)
        for root in tree:
            walk(root)
        return out

    # Windows ------------------------------------------------------------
    def windows(self):
        # alpha 0: a closing popover or peek, still listed until its
        # animation ends.
        return [w for w in self.h("windows")["windows"]
                if w["frame"][2] > 100 and w["frame"][3] > 60 and w["alpha"] > 0]

    def popover(self):
        for w in self.windows():
            if w["layer"] != 101 and w["frame"][1] <= 45:
                return w
        return None

    def menu_open(self):
        return self.find(role="AXMenu") is not None

    def peeks(self):
        """Peek windows, left to right as they open (level 1 first)."""
        menus = [m.get("frame") for m in self.find_all(role="AXMenu")]
        pop = self.popover()
        out = [w for w in self.windows() if w["layer"] == 101 and (not pop or w["number"] != pop["number"])
               and not any(m and overlap(m, w["frame"]) for m in menus)]
        return sorted(out, key=lambda w: w["number"])

    def settle(self, timeout=1.5):
        """Waits until the copy's windows stop moving (peeks slide in)."""
        last, until = None, time.time() + timeout
        while time.time() < until:
            now = [(w["number"], tuple(w["frame"])) for w in self.windows()]
            if now == last:
                return
            last = now
            time.sleep(0.12)

    # Input -----------------------------------------------------------
    def front(self):
        """The app keys go to. Accessibility can't say while Quick Look's
        panel has the keyboard (its view runs in another process), so then
        LaunchServices is asked."""
        b = self.h("frontmost").get("bundleID")
        if b:
            return b
        asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True).stdout.strip()
        if not asn:
            return None
        info = subprocess.run(["lsappinfo", "info", "-only", "bundleid", asn],
                              capture_output=True, text=True).stdout
        m = re.search(r'(?:bundleID|"CFBundleIdentifier")="([^"]+)"', info)
        return m.group(1) if m else None

    def ql_panel(self):
        """The copy's Quick Look panel, if it's on screen. It floats (layer 9)
        while Monarch is in front and drops to an ordinary window when
        another app takes the front, so it's found by its title."""
        el = self.find(role="AXWindow", text="Quick Look")
        if not el or "frame" not in el:
            return None
        return {"frame": el["frame"]}

    def ql_shows(self, timeout=1.5):
        """The name in the Quick Look panel's title bar: what it's showing."""
        until = time.time() + timeout
        while True:
            panel = self.ql_panel()
            if panel:
                f = panel["frame"]
                el = self.find(role="AXStaticText", within=[f[0], f[1], f[2], 40])
                if not el:
                    # A folder: no title bar. Its name, kind and item count
                    # sit beside its icon, in one text.
                    el = self.find(role="AXStaticText", within=f)
                name = el and (el.get("value") or el.get("title"))
                if name:
                    return name
            if time.time() > until:
                return None
            time.sleep(0.1)

    def key(self, code, *mods, app=COPY_ID):
        """Keys go to the frontmost app, so they're only sent while the test
        copy (or, for closing its windows, Finder) is in front."""
        if self.front() != app:
            raise AssertionError(f"{app} isn't in front; not sending key {code}")
        self.h("key", code=code, mods=list(mods))
        time.sleep(0.12)

    def hotkey(self):
        """⌥⌘Space: a global hotkey, safe to send whatever is in front."""
        self.h("key", code=SPACE, mods=["cmd", "opt"])
        time.sleep(0.4)

    def type(self, text):
        if self.front() != COPY_ID:
            raise AssertionError(f"Monarch isn't in front; not typing {text!r}")
        self.h("type", text=text)
        time.sleep(0.15)

    def allowed(self, x, y):
        """True when (x, y) is on the test copy: one of its windows or its
        menu bar icon. Clicks and drops go nowhere else."""
        areas = [w["frame"] for w in self.h("windows")["windows"]]
        icon = self.h("find", target={"statusItem": True}).get("el")
        if icon:
            areas.append(icon["frame"])
        return any(inside_point(x, y, a) for a in areas)

    def point(self, spec):
        """Centre of the element `spec` (or an {"x","y"} point), checked to
        be on the test copy."""
        if "x" in spec:
            x, y = spec["x"], spec["y"]
        else:
            el = self.settled_find(spec)
            if not el or "frame" not in el:
                raise AssertionError(f"can't find {spec}")
            f = el["frame"]
            x, y = f[0] + f[2] / 2, f[1] + f[3] / 2
        if not self.allowed(x, y):
            raise AssertionError(f"{spec} is at ({round(x)}, {round(y)}), outside Monarch: not clicking there")
        return x, y

    def settled_find(self, spec, timeout=0.8):
        """find(), waiting briefly: rows are rebuilt when the pointer
        arrives (see AGENTS.md, row identity churn), and for that moment the
        row isn't in the accessibility tree."""
        r = self.h("wait", target=spec, timeout=timeout)
        return r.get("el") if r["ok"] else None

    def center(self, spec):
        el = self.settled_find(spec)
        if not el or "frame" not in el:
            raise AssertionError(f"can't find {spec}")
        f = el["frame"]
        return f[0] + f[2] / 2, f[1] + f[3] / 2

    def travel(self, x, y, ms=250):
        """Moves the pointer the way a person heads into a peek: sideways
        first, then up or down. A straight diagonal from a row to a row in
        its peek crosses the neighbouring rows, and hovering one of those
        swaps the peek out from under the pointer."""
        cx, cy = self.h("cursor")["cursor"]["at"]
        if abs(cy - y) > 4 and abs(cx - x) > 40:
            self.h("move", x=x, y=cy, ms=ms // 2)
        self.h("move", x=x, y=y, ms=max(ms // 2, 20))

    def move(self, text=None, ms=250, **spec):
        if text is not None:
            spec["text"] = text
        x, y = self.center(spec)
        self.travel(x, y, ms)
        return x, y

    def move_to(self, x, y, ms=250):
        self.travel(x, y, ms)

    def click(self, text=None, button="left", mods=(), **spec):
        if text is not None:
            spec["text"] = text
        x, y = self.point(spec)
        self.travel(x, y, 200)
        x, y = self.point(spec)          # the pointer's arrival may have moved things
        self.h("click", x=x, y=y, button=button, mods=list(mods))
        time.sleep(0.15)
        return x, y

    def drag(self, source, legs, release=True, end_anywhere=False):
        """Drags from element `source` through `legs` ([(spec, hold_ms)]).
        Every point must be on Monarch, except a resize drag's end."""
        start = self.point(source)
        self.travel(*start, 200)
        start = self.point(source)
        path = []
        for i, (spec, hold) in enumerate(legs):
            if end_anywhere and i == len(legs) - 1 and "x" in spec:
                x, y = spec["x"], spec["y"]
            else:
                x, y = self.point(spec)
            path.append({"x": x, "y": y, "ms": 400, "hold": hold})
        r = self.h("drag", **{"from": {"x": start[0], "y": start[1]}, "path": path, "release": release})
        if not r["ok"]:
            raise AssertionError(f"drag failed: {r.get('error')}")
        time.sleep(0.3)

    def park(self):
        """Moves the pointer somewhere harmless: left half of the screen."""
        v = self.screen["visible"]
        self.move_to(v[0] + v[2] * 0.25, v[1] + v[3] * 0.6, ms=150)

    # Popover ---------------------------------------------------------
    def wait_closed(self, timeout=2.0):
        """Waits out the popover's closing animation: until it's over, a tiny
        invisible window is still listed and Monarch counts the popover as
        shown, so the hotkey would close it instead of opening it."""
        until = time.time() + timeout
        while time.time() < until:
            if not self.h("windows")["windows"]:
                return True
            time.sleep(0.08)
        return False

    def open_popover(self, via="hotkey"):
        if self.popover():
            return self.popover()
        self.wait_closed()
        if via == "click":
            self.click(statusItem=True)
        else:
            self.hotkey()
        until = time.time() + 2
        while time.time() < until:
            pop = self.popover()
            if pop:
                self.popover_number = pop["number"]
                self.settle()          # the opening animation grows it
                return self.popover()
            time.sleep(0.1)
        return None

    def close_all(self):
        """Back to a known state: no menu, no alert, no peek, popover closed."""
        if self.ql_panel() and not self.popover() and self.front() != COPY_ID:
            # Quick Look's panel outlives the popover when another app takes
            # the front. With the popover open again, Esc reaches it.
            self.open_popover()
        for _ in range(6):
            menu = self.menu_open()
            if not self.popover() and not self.peeks() and not menu and not self.ql_panel():
                break
            if menu:
                # One of the copy's menus is tracking: it takes every key,
                # whichever app is in front (none is, for the icon's menu).
                self.h("key", code=ESC)
            elif self.front() == COPY_ID:
                self.key(ESC)
            else:
                break
            time.sleep(0.15)
        if self.popover():
            self.hotkey()
        self.wait_closed()
        self.park()

    def click_outside(self):
        """Clicks outside Monarch the way a person does: on another app's
        window. Not the wallpaper: with "Click wallpaper to reveal desktop"
        on, that shoves every window aside, the popover included, and the
        next one opens on the sliver at the screen's edge.

        Opens a Finder window of a fixture folder in the background, clicks
        an empty spot in it that nothing covers, then closes it again.
        True once the popover and its peeks have closed."""
        # Extra, whose window Finder puts where it was last time: clear of
        # Monarch and, so far, in front of everything else. A new folder's
        # window lands at Finder's default spot, behind the user's windows.
        folder = p("Extra")
        before = {w["number"] for w in finder_windows(self)}
        subprocess.run(["open", "-g", folder], check=True)
        new = new_finder_windows(self, before, timeout=4.0)
        if not new:
            raise Skip("no Finder window to click on (Finder didn't open one)")
        mine = new[0]["number"]
        try:
            pt = self.uncovered_point(mine)
            if pt is None:
                # Bring it to the front, so ⌘W below can close it.
                subprocess.run(["open", folder], check=True)
                until = time.time() + 3
                while time.time() < until and self.front() != "com.apple.finder":
                    time.sleep(0.2)
                raise Skip("the Finder window opened for \"click outside\" is covered")
            self.travel(*pt, 200)
            self.h("click", x=pt[0], y=pt[1])
            return self.wait_closed(2.5)
        finally:
            close_new_finder_windows(self, [{"number": mine}])

    def switch_away(self):
        """Switches to another app the way ⌘Tab does: opens a fresh folder in
        Finder, in front, then closes that window again. For when no click
        can be placed: a Finder window opened in the background can land
        behind the user's own windows. True once the popover and its peeks
        have closed."""
        folder = p("Outside", str(time.time_ns()))
        os.makedirs(folder)
        before = {w["number"] for w in finder_windows(self)}
        subprocess.run(["open", folder], check=True)
        new = new_finder_windows(self, before, timeout=4.0)
        if not new:
            raise Skip("Finder didn't open a window to switch to")
        try:
            until = time.time() + 2.5
            while time.time() < until and (self.popover() or self.peeks()):
                time.sleep(0.1)
            return not self.popover() and not self.peeks()
        finally:
            close_new_finder_windows(self, new[:1])

    def uncovered_point(self, number):
        """An empty spot in window `number`: below its toolbar, right of its
        sidebar, above its bottom bar, and under no other window."""
        # The Dock and Notification Center each keep a full-screen,
        # click-through window above every app (Notification Center's while
        # a notification shows).
        wins = [w for w in self.h("windows", owners=["*"])["windows"]
                if not (w["owner"] in ("Dock", "Notification Center") and w["frame"] == self.screen["frame"])]
        idx = next((i for i, w in enumerate(wins) if w["number"] == number), None)
        if idx is None:
            return None
        f = wins[idx]["frame"]
        above = [w["frame"] for w in wins[:idx] if w["layer"] >= 0]      # front to back
        for fy in (0.8, 0.65, 0.5):
            for fx in (0.85, 0.7, 0.55):
                x, y = f[0] + f[2] * fx, f[1] + f[3] * fy
                if y < f[1] + 90 or y > f[1] + f[3] - 50 or x < f[0] + 220:
                    continue
                if not any(inside_point(x, y, a) for a in above):
                    return x, y
        return None

    # Highlight probe ------------------------------------------------
    def highlighted(self):
        """The highlighted row's name, read from the "Copied …" footer that
        ⌘C shows. Not for the top-level list while its filter field is
        being edited: ⌘C copies the field's text there."""
        self.key(KEY_C, "cmd")
        time.sleep(0.3)
        el = self.wait(text="Copied ", contains=True, timeout=1.2)
        if not el or el is True:
            return None
        text = el.get("value") or el.get("title") or el.get("desc") or ""
        return text[len("Copied "):] if text.startswith("Copied ") else text

    # Peeks -------------------------------------------------------------
    def hover_row(self, name, within=None, wait_peek=True):
        """Hovers a row; returns (row text element, newest peek or None)."""
        spec = {"text": name}
        if within:
            spec["within"] = within
        el = self.find(**spec)
        if not el:
            raise AssertionError(f"row {name!r} not found")
        # A peek is new, or a reused window that moved: peeks at one level
        # share a window (PeekWindowManager), so compare frames too.
        before = {(w["number"], tuple(w["frame"])) for w in self.peeks()}
        self.travel(*self.center(spec), 250)
        peek = None
        if wait_peek:
            until = time.time() + 2
            while time.time() < until and not peek:
                time.sleep(0.15)
                changed = [w for w in self.peeks() if (w["number"], tuple(w["frame"])) not in before]
                peek = changed[-1] if changed else None
            self.settle()
            if peek:
                peek = next((w for w in self.peeks() if w["number"] == peek["number"]), peek)
        return self.find(**spec), peek

    def expected_top(self, row_el, peek):
        """Where a peek's top should be: level with its row's top (the row
        text's top minus the row padding learned in check 2), clamped to the
        screen as PeekWindowManager does."""
        top = row_el["frame"][1] - (self.row_offset or 0)
        v = self.screen["visible"]
        low, high = v[1] + 8, v[1] + v[3] - 8 - peek["frame"][3]
        return min(max(top, low), max(low, high))

    def aligned(self, row_el, peek):
        exp = self.expected_top(row_el, peek)
        return abs(peek["frame"][1] - exp) <= 3, f"peek top {peek['frame'][1]}, expected {round(exp)}"


def inside(f, r):
    cx, cy = f[0] + f[2] / 2, f[1] + f[3] / 2
    return r[0] <= cx <= r[0] + r[2] and r[1] <= cy <= r[1] + r[3]


def inside_point(x, y, r):
    return r[0] <= x <= r[0] + r[2] and r[1] <= y <= r[1] + r[3]


def popover_body(f):
    """The popover's visible body: its window frame has a 13 px margin for
    the arrow and shadow on each side."""
    return [f[0] + 13, f[1] + 13, f[2] - 26, f[3] - 26]


def overlap(a, b):
    return a[0] < b[0] + b[2] and b[0] < a[0] + a[2] and a[1] < b[1] + b[3] and b[1] < a[1] + a[3]


# ---------------------------------------------------------------- results

class Skip(Exception):
    pass


class Check:
    def __init__(self, num, title):
        self.num, self.title, self.items = num, title, []

    def ok(self, name, cond, detail=""):
        self.items.append(("PASS" if cond else "FAIL", name, detail))
        trace(f"--- {'PASS' if cond else 'FAIL'} {name} {detail}")
        return cond

    def manual(self, name, why=""):
        self.items.append(("MANUAL", name, why))

    def skip(self, name, why):
        self.items.append(("SKIP", name, why))


CHECKS = {}


def check(num, title):
    def deco(fn):
        CHECKS[num] = (title, fn)
        return fn
    return deco


# ---------------------------------------------------------------- the checks
# Each mirrors the VERIFY.md check with the same number. A check starts and
# ends with the popover closed (the runner calls close_all between them).

@check(1, "Open")
def check_open(d, c):
    c.ok("click on the icon opens the popover", d.open_popover(via="click") is not None)
    d.click(statusItem=True)
    time.sleep(0.5)
    c.ok("a second click closes it", d.popover() is None)
    c.ok("⌥⌘Space opens it", d.open_popover(via="hotkey") is not None)
    d.hotkey()
    c.ok("⌥⌘Space closes it", d.popover() is None)
    d.click(statusItem=True, button="right")
    item = d.wait(text="Monarch ", contains=True, role="AXMenuItem", timeout=1.5)
    info = plistlib.load(open(os.path.join(COPY, "Contents", "Info.plist"), "rb"))
    want = f"Monarch {info.get('CFBundleShortVersionString')} ({info.get('CFBundleVersion')})"
    if c.ok("right-click shows the version line", bool(item) and item is not True, ""):
        c.ok("it names this build, greyed", item.get("title") == want and item.get("enabled") is False,
             f"{item.get('title')!r}, enabled={item.get('enabled')}; want {want!r}")
        items = [m.get("title") for m in d.find_all(role="AXMenuItem")]
        idx = items.index(item.get("title")) if item.get("title") in items else -1
        after = [t for t in items[idx + 1:] if t] if idx >= 0 else []   # skip separators
        c.ok("it sits right above Quit", bool(after) and after[0].startswith("Quit"), str(items))
    d.close_all()
    # Switching apps with the pointer resting on a peek, as ⌘Tab does. The
    # peek guard, meant for clicks inside a peek, used to refuse this close
    # and leave the popover over the other app (found 2026-12-13).
    d.open_popover()
    _, peek = d.hover_row("Alpha", within=d.popover()["frame"])
    if peek:
        d.move("old-file.txt", within=peek["frame"])
        time.sleep(0.4)
        try:
            c.ok("switching apps with the pointer resting on a peek closes the popover", d.switch_away())
        except Skip as e:
            c.skip("switching apps with the pointer resting on a peek closes the popover", str(e))
    else:
        c.skip("switching apps with the pointer resting on a peek closes the popover", "no peek opened")
    d.close_all()


@check(2, "Folder peeks")
def check_peeks(d, c):
    d.open_popover()
    pop = d.popover()["frame"]
    row, peek = d.hover_row("Alpha", within=pop)
    if not c.ok("hovering a folder opens a peek", peek is not None):
        return
    # Learn the row padding from this first, unclamped peek.
    d.row_offset = row["frame"][1] - peek["frame"][1]
    c.ok("the peek is beside the popover", not overlap(peek["frame"], popover_body(pop)),
         f"peek {peek['frame']}, popover {pop}")
    c.ok("row padding looks sane (0–20 px)", 0 <= d.row_offset <= 20, f"{d.row_offset}")
    alpha = peek["frame"]
    inner, peek2 = d.hover_row("Inner", within=alpha)
    c.ok("hovering a subfolder opens a second peek", peek2 is not None and len(d.peeks()) == 2)
    if peek2:
        c.ok("…level with its row", *d.aligned(inner, peek2))
    d.move("Alpha", within=pop)
    time.sleep(0.8)
    c.ok("moving back to the Alpha row keeps Alpha's peek open",
         d.find("alpha-one.txt") is not None, f"{len(d.peeks())} peeks")
    c.manual("highlights follow the mouse with no flicker", "visual")

    # Times
    texts = d.texts(within=alpha)
    today = [t for t in texts if re.search(r"Today, \d{1,2}[:.]\d{2}", t)]
    c.ok("a file changed today shows its time", bool(today), str([t for t in texts if "Today" in t][:3]))
    old = [t for t in texts if "Today" not in t and "Yesterday" not in t and "·" in t]
    c.ok("older files show a date and no time", bool(old) and not any(re.search(r"\d{1,2}:\d{2}", t) for t in old),
         str(old[:2]))

    # Placement after the list changes.
    d.close_all()
    d.open_popover()
    pop = d.popover()["frame"]
    _, longpeek = d.hover_row("Long", within=pop)
    if longpeek:
        f = longpeek["frame"]
        d.travel(f[0] + f[2] / 2, f[1] + f[3] / 2)
        d.h("scroll", x=f[0] + f[2] / 2, y=f[1] + f[3] / 2, lines=-120)
        time.sleep(0.6)
        d.settle()
        longpeek = next((w for w in d.peeks() if w["number"] == longpeek["number"]), longpeek)
        row, zpeek = d.hover_row("zz-Folder", within=longpeek["frame"])
        if c.ok("scrolled long peek: hovering a folder near the bottom opens it", zpeek is not None):
            c.ok("…level with its row", *d.aligned(row, zpeek))
    d.close_all()

    d.open_popover()
    pop = d.popover()["frame"]
    _, apeek = d.hover_row("Alpha", within=pop)
    if apeek:
        d.move("alpha-one.txt", within=apeek["frame"])
        time.sleep(0.4)
        d.type("fo")
        time.sleep(0.4)
        row, fpeek = d.hover_row("Fourth", within=d.peeks()[0]["frame"])
        if c.ok("filtered peek: hovering a folder opens it", fpeek is not None):
            c.ok("…level with its row", *d.aligned(row, fpeek))
    d.close_all()

    d.open_popover()
    pop = d.popover()["frame"]
    _, apeek = d.hover_row("Alpha", within=pop)
    if apeek:
        a = apeek["frame"]
        for name in ["Inner", "Second", "Third"]:
            d.move(name, within=a, ms=60)
        row, last = d.hover_row("Fourth", within=a)
        time.sleep(0.6)
        d.settle()
        peeks = d.peeks()
        c.ok("quick sweep: only the last folder's peek is open", len(peeks) == 2 and d.find("f.txt") is not None,
             f"{len(peeks)} peeks")
        if len(peeks) == 2:
            c.ok("…level with its row", *d.aligned(row, peeks[-1]))
    d.close_all()

    d.open_popover()
    pop = d.popover()["frame"]
    _, apeek = d.hover_row("Alpha", within=pop)
    if apeek:
        write(p("Alpha", "zz-test.txt"))
        time.sleep(1.2)
        row, ipeek = d.hover_row("Inner", within=d.peeks()[0]["frame"])
        os.remove(p("Alpha", "zz-test.txt"))
        if c.ok("after a file appears on disk: hovering a folder opens it", ipeek is not None):
            c.ok("…level with its row", *d.aligned(row, ipeek))
    d.close_all()

    d.open_popover()
    pop = d.popover()["frame"]
    _, apeek = d.hover_row("Alpha", within=pop)
    if apeek:
        a = apeek["frame"]
        d.click("Sort", role="AXMenuButton", within=a)
        menu_item = d.wait(text="Date Modified", role="AXMenuItem", timeout=1.5)
        if c.ok("the peek's sort menu opens", bool(menu_item)):
            d.h("press", target={"text": "Date Modified", "role": "AXMenuItem"})
            time.sleep(0.6)
            row, speek = d.hover_row("Inner", within=d.peeks()[0]["frame"])
            if c.ok("after a sort change: hovering a folder opens it", speek is not None):
                c.ok("…level with its row", *d.aligned(row, speek))
            d.click("Sort", role="AXMenuButton", within=d.peeks()[0]["frame"])   # back to Name
            if d.wait(text="Name", role="AXMenuItem", timeout=1.5):
                d.h("press", target={"text": "Name", "role": "AXMenuItem"})


@check(3, "Previews")
def check_previews(d, c):
    d.open_popover()
    _, kpeek = d.hover_row("Kinds", within=d.popover()["frame"])
    a = kpeek["frame"]
    for name, evidence in [("picture.png", None), ("source.swift", "monarchVerify"),
                           ("document.docx", None), ("notes.zzqqx", "zzqqx body"), ("COPYING", "copying body")]:
        _, prev = d.hover_row(name, within=a)
        running = d.h("ping")["targetRunning"]
        c.ok(f"{name}: a preview opens", prev is not None and running, "" if running else "MONARCH CRASHED")
        if prev and evidence:
            seen = d.texts(within=prev["frame"])
            c.ok(f"{name}: its text shows", any(evidence in t for t in seen), str(seen[:4]))
        if not running:
            return
    c.manual("each preview looks right", "visual")
    c.manual("no stall on an iCloud or network folder", "needs a real iCloud/network folder")


@check(4, "Keyboard")
def check_keyboard(d, c):
    d.open_popover()
    d.park()
    d.key(DOWN)
    first = d.highlighted()
    d.key(DOWN)
    second = d.highlighted()
    c.ok("↓ moves the highlight", first and second and first != second, f"{first} → {second}")
    d.key(UP)
    d.key(UP)
    c.ok("↑ back to the first row", d.highlighted() == "Alpha")
    d.key(RIGHT)
    time.sleep(0.6)
    d.settle()
    c.ok("→ on a folder opens its peek", len(d.peeks()) == 1)
    c.ok("…and moves the highlight into it", d.highlighted() not in (None, "Alpha"))
    d.key(DOWN)
    d.key(DOWN)
    time.sleep(0.3)
    c.ok("↑/↓ inside a peek keep it open", len(d.peeks()) == 1)
    d.key(LEFT)
    time.sleep(0.3)
    c.ok("← comes back to the top level", d.highlighted() == "Alpha")
    d.key(ESC)
    time.sleep(0.4)

    # Peek lifetime: → on a file opens a preview, ↑/↓ close it.
    d.close_all()
    d.open_popover()
    d.park()
    d.key(DOWN)                       # Alpha
    d.key(RIGHT)                      # into Alpha
    time.sleep(0.6)
    d.settle()
    for _ in range(12):               # walk to alpha-one.txt
        if d.highlighted() == "alpha-one.txt":
            break
        d.key(DOWN)
    if d.highlighted() == "alpha-one.txt":
        d.key(RIGHT)
        time.sleep(0.8)
        d.settle()
        c.ok("→ on a file opens its preview", len(d.peeks()) == 2)
        d.key(DOWN)
        time.sleep(0.6)
        c.ok("↓ then closes that preview", len(d.peeks()) == 1)
    else:
        c.skip("→ on a file / ↓ closes the preview", "couldn't reach alpha-one.txt with ↓")

    # → into a folder, ↑/↓ inside keep it open.
    d.close_all()
    d.open_popover()
    d.park()
    d.key(DOWN)
    d.key(RIGHT)
    time.sleep(0.6)
    d.key(RIGHT)                       # into Inner (first row)
    time.sleep(0.6)
    d.settle()
    n = len(d.peeks())
    d.key(DOWN)
    d.key(UP)
    time.sleep(0.4)
    c.ok("→ into a folder, then ↑/↓ there keep its peek open", n == 2 and len(d.peeks()) == 2, f"{n} → {len(d.peeks())}")

    # Quick Look follows the highlight: Space opens it and the popover
    # stays; ↑/↓ switch it; ←/→ are the panel's; Esc and Space close only
    # the panel; the pointer switches it only once it rests on a row.
    d.close_all()
    d.open_popover()
    d.park()
    d.key(DOWN)
    d.key(RIGHT)
    time.sleep(0.7)
    for _ in range(12):
        if d.highlighted() == "alpha-one.txt":
            break
        d.key(DOWN)
    d.wait(text="Copied ", contains=True, gone=True, timeout=2.0)
    d.key(SPACE)
    shown = d.ql_shows()
    c.ok("Space on a file opens Quick Look on it", shown == "alpha-one.txt", str(shown))
    if not shown:
        return
    c.ok("…and the popover and its peek stay open", bool(d.popover()) and len(d.peeks()) == 1,
         f"popover {bool(d.popover())}, {len(d.peeks())} peeks")
    d.key(DOWN)
    shown = d.ql_shows()
    c.ok("↓ with the panel open switches it to the next row", shown not in (None, "alpha-one.txt"), str(shown))
    d.key(UP)
    time.sleep(0.3)
    shown = d.ql_shows()
    c.ok("↑ switches it back", shown == "alpha-one.txt", str(shown))
    d.key(RIGHT)
    time.sleep(0.6)
    c.ok("→ with the panel open opens no preview behind it", len(d.peeks()) == 1, f"{len(d.peeks())} peeks")
    d.key(LEFT)
    time.sleep(0.6)
    c.ok("← with the panel open closes no peek behind it", len(d.peeks()) == 1, f"{len(d.peeks())} peeks")
    d.key(ESC)
    time.sleep(0.6)
    c.ok("Esc closes only the panel", not d.ql_panel() and bool(d.popover()) and len(d.peeks()) == 1,
         f"panel {bool(d.ql_panel())}, popover {bool(d.popover())}, {len(d.peeks())} peeks")
    d.key(SPACE)
    shown = d.ql_shows()
    d.key(SPACE)
    time.sleep(0.6)
    c.ok("Space opens it again from the popover, and Space closes only the panel",
         shown == "alpha-one.txt" and not d.ql_panel() and bool(d.popover()),
         f"showed {shown}, panel {bool(d.ql_panel())}, popover {bool(d.popover())}")

    # A folder.
    d.key(LEFT)
    time.sleep(0.4)
    d.key(SPACE)
    shown = d.ql_shows()
    c.ok("Space on a folder opens Quick Look on it, as Finder shows one (name, item count)",
         bool(shown) and shown.startswith("Alpha") and " items" in shown, str(shown))
    c.manual("a folder in Quick Look looks as it does in Finder (icon, name, item count)", "visual")
    # Onto a missing shortcut (Gone, after Kinds): the panel stays on the
    # row before it, as Space shows nothing there, and ↓ goes on past it.
    for _ in range(5):
        if (shown or "").startswith("Kinds"):
            break
        d.key(DOWN)
        time.sleep(0.4)
        shown = d.ql_shows()
    if (shown or "").startswith("Kinds"):
        d.key(DOWN)
        time.sleep(0.5)
        stayed = d.ql_shows()
        d.key(DOWN)
        time.sleep(0.5)
        went_on = d.ql_shows()
        c.ok("↓ onto a missing shortcut leaves the panel on the row before it",
             (stayed or "").startswith("Kinds"), str(stayed))
        c.ok("…and the next ↓ goes on past it", (went_on or "").startswith("OnVolume"), str(went_on))
    else:
        c.skip("↓ onto a missing shortcut leaves the panel on the row before it", f"couldn't reach Kinds: {shown}")
    # Another app: the popover closes, as it always did, and the panel
    # with it.
    try:
        closed = d.switch_away()
        c.ok("switching to another app with the panel open closes the popover", closed)
        c.ok("…and the panel with it", not d.ql_panel())
    except Skip as e:
        c.skip("switching to another app with the panel open closes the popover", str(e))

    # The pointer.
    d.close_all()
    pop = d.open_popover()["frame"]
    d.park()
    d.key(DOWN)
    d.key(RIGHT)
    time.sleep(0.7)
    peek = d.peeks()[-1]["frame"] if d.peeks() else None
    for _ in range(12):
        if d.highlighted() == "alpha-one.txt":
            break
        d.key(DOWN)
    d.wait(text="Copied ", contains=True, gone=True, timeout=2.0)
    d.key(SPACE)
    if d.ql_shows() != "alpha-one.txt" or not peek:
        c.skip("the panel follows a resting pointer", "couldn't open Quick Look on alpha-one.txt")
        return
    d.move("report.txt", within=peek)
    time.sleep(0.8)
    shown = d.ql_shows()
    c.ok("resting the pointer on a row switches the panel to it", shown == "report.txt", str(shown))
    # Straight to the panel, diagonally across the rows below report.txt,
    # as a hand does: none of them may take the panel, nor the folder the
    # highlight returns to when the pointer leaves the peek.
    panel = d.ql_panel()["frame"]
    d.h("move", x=panel[0] + panel[2] // 2, y=panel[1] + panel[3] // 2, ms=150)
    time.sleep(1.2)
    shown = d.ql_shows()
    c.ok("sweeping across rows to the panel leaves it on report.txt", shown == "report.txt", str(shown))
    c.ok("…and the popover stays open", bool(d.popover()))
    peeks_left = len(d.peeks())
    # ≥ 1: resting on report.txt also opened its own preview peek.
    c.ok("…and the peek holding the previewed file", peeks_left >= 1, f"{peeks_left} peeks")
    d.click(x=panel[0] + panel[2] // 2, y=panel[1] + panel[3] // 2)
    time.sleep(0.8)
    c.ok("a click in the panel keeps the popover open", bool(d.popover()) and bool(d.ql_panel()),
         f"popover {bool(d.popover())}, panel {bool(d.ql_panel())}, peeks {peeks_left} → {len(d.peeks())}")
    # The panel's arrows step from report.txt, not from the rows the
    # pointer crossed, nor from Alpha at the top level (before 2026-12-13
    # the peek closed under the panel and ↑ previewed Alpha itself).
    d.key(UP)
    time.sleep(0.5)
    shown = d.ql_shows()
    alpha = os.listdir(p("Alpha"))
    c.ok("↑ in the panel previews the row above report.txt, in Alpha's peek",
         bool(shown) and shown != "report.txt" and shown.split(" ")[0] in alpha and len(d.peeks()) >= 1,
         f"{shown}, {len(d.peeks())} peeks")
    d.key(DOWN)
    time.sleep(0.5)
    shown = d.ql_shows()
    c.ok("…and ↓ goes back to report.txt", shown == "report.txt", str(shown))
    d.close_all()

    # Pointer resting on a row.
    d.close_all()
    d.open_popover()
    pop = d.popover()["frame"]
    d.move("Long", within=pop)
    time.sleep(0.8)
    d.key(DOWN)
    d.key(DOWN)
    time.sleep(0.3)
    got = d.highlighted()
    c.ok("pointer resting on a row: ↓ ↓ move the highlight and keep it there", got == "Kinds", str(got))
    d.move("Alpha", within=pop)
    time.sleep(0.8)
    c.ok("moving the mouse onto another row takes the highlight", d.highlighted() == "Alpha")
    c.ok("…and its hover peek opens", any(d.find("alpha-one.txt", within=w["frame"]) for w in d.peeks()))

    # Filter closes a peek it no longer owns, keeps one it still owns.
    d.close_all()
    pop = d.open_popover()["frame"]
    _, apeek = d.hover_row("Alpha", within=pop)
    if not apeek:
        c.ok("Alpha's hover peek opens", False)
        return
    # Into the peek's header, sideways: the pointer is on no row, so a peek
    # that stays open does so because Monarch compared the URL, not because
    # the pointer kept hovering Alpha.
    cx, cy = d.h("cursor")["cursor"]["at"]
    d.h("move", x=apeek["frame"][0] + apeek["frame"][2] - 60, y=cy, ms=120)
    time.sleep(0.5)
    d.key(KEY_F, "cmd")
    d.type("alp")                  # Alpha stays first: its peek stays
    time.sleep(0.6)
    c.ok("a filter that keeps the previewed row first keeps its peek",
         any(d.find("alpha-one.txt", within=w["frame"]) for w in d.peeks()))
    d.key(DELETE, "cmd")
    d.type("lon")                  # Long moves first: Alpha's peek closes
    time.sleep(0.6)
    c.ok("a filter that moves the highlight closes the peek",
         not any(d.find("alpha-one.txt", within=w["frame"]) for w in d.peeks()))


@check(5, "Search")
def check_search(d, c):
    d.open_popover()
    d.park()
    d.type("a")
    field = d.wait(role="AXTextField", timeout=1.0)
    c.ok("typing a letter opens the filter field holding it", field and field is not True and field.get("value") == "a",
         str(field))
    if field and field is not True:
        c.ok("the caret is after it, not selecting it", field.get("selectedRange") == [1, 0], str(field.get("selectedRange")))
    d.type("l")
    field = d.find(role="AXTextField")
    c.ok("a second letter keeps both", field and field.get("value") == "al", str(field and field.get("value")))
    d.key(ESC)
    d.key(ESC)
    d.close_all()
    d.open_popover()
    c.ok("reopening: the filter is gone", d.find(role="AXTextField") is None and d.find("Type to filter") is not None)
    d.key(KEY_F, "cmd")
    c.ok("⌘F opens the field", d.wait(role="AXTextField", timeout=1.0) is not None)
    d.key(ESC)
    time.sleep(0.3)
    c.ok("Esc exits search", d.find(role="AXTextField") is None)
    for code, name in [(PAGE_DOWN, "Page Down"), (HOME, "Home"), (F5, "F5")]:
        d.key(code)
        time.sleep(0.2)
        c.ok(f"{name} doesn't start a filter", d.popover() is not None and d.find(role="AXTextField") is None)
    d.click("Type to filter")
    c.ok("clicking the hint opens the field", d.wait(role="AXTextField", timeout=1.0) is not None)
    d.key(ESC)

    # Bold matches.
    d.close_all()
    d.open_popover()
    _, apeek = d.hover_row("Alpha", within=d.popover()["frame"])
    if apeek:
        d.move("alpha-one.txt", within=apeek["frame"])
        time.sleep(0.3)
        d.type("REP")
        time.sleep(0.5)
        a = d.peeks()[0]["frame"]
        c.ok("hovering a peek and typing gives it its own filter", d.find("REP", within=a) is not None)
        r = d.h("attributed", target={"text": "report.txt", "within": a})
        runs = r.get("runs") or []
        bold = [x["text"] for x in runs if re.search(r"bold|semibold|heavy|black", str(x.get("font", "")), re.I)]
        if runs and any("font" in x for x in runs):
            c.ok("the matched part is bold", bold == ["rep"], json.dumps(runs)[:200])
        else:
            c.manual("the matched part is bold (\"REP\" bolds \"rep\")", "bold isn't visible to Accessibility")
        d.key(DELETE, "cmd")
        time.sleep(0.4)
        c.manual("clearing the filter removes the bold", "visual")
    c.manual("↓ to a result, Return opens it", "not automated: opening a file starts another app")


@check(6, "Modal typing")
def check_modal(d, c):
    d.open_popover()
    d.park()
    d.type("a")
    time.sleep(0.3)
    pop = d.popover()["frame"]
    d.click("Alpha", within=pop, button="right")
    item = d.wait(text="Rename…", role="AXMenuItem", timeout=1.5)
    if not c.ok("right-click shows Rename…", bool(item)):
        d.key(ESC)
        return
    d.h("press", target={"text": "Rename…", "role": "AXMenuItem"})
    time.sleep(0.8)
    d.key(0, "cmd")                    # ⌘A: select the name in the alert's field
    d.type("zz")
    time.sleep(0.3)
    fields = d.find_all(role="AXTextField")
    values = [f.get("value") for f in fields]
    c.ok("typing lands in the alert field", "zz" in values, str(values))
    c.ok("…not in the filter", "a" in values and "azz" not in values, str(values))
    d.key(ESC)
    time.sleep(0.4)
    c.ok("Cancel leaves the folder as it was", os.path.isdir(p("Alpha")))


@check(7, "Drag & drop")
def check_drag(d, c):
    d.open_popover()
    _, dpeek = d.hover_row("Drop", within=d.popover()["frame"])
    if not dpeek:
        c.ok("Drop's peek opens", False)
        return
    a = dpeek["frame"]
    d.drag({"text": "drag-me.txt", "within": a}, [({"text": "Target", "within": a}, 150)])
    time.sleep(1.0)
    moved = os.path.exists(p("Drop", "Target", "drag-me.txt"))
    c.ok("a file dragged onto a folder row lands there", moved and not os.path.exists(p("Drop", "drag-me.txt")))
    c.manual("the accent flash on drop", "visual")
    d.settle()
    pk = d.peeks()
    if pk:
        a = pk[0]["frame"]
        d.drag({"text": "drag-me-2.txt", "within": a}, [({"text": "Drop", "within": d.popover()["frame"]}, 150)])
        time.sleep(1.0)
        c.ok("dragging a file onto its own parent's row changes nothing",
             os.path.exists(p("Drop", "drag-me-2.txt")) and d.find(subrole="AXDialog") is None)
    closed = d.click_outside()
    c.ok("a click outside right after a drag closes the popover", closed, str(d.h("windows")["windows"]))

    # Spring-load
    d.open_popover()
    _, dpeek = d.hover_row("Drop", within=d.popover()["frame"])
    a = dpeek["frame"]
    before = len(d.peeks())
    d.drag({"text": "drag-me-2.txt", "within": a}, [({"text": "Spring", "within": a}, 900)], release=False)
    opened = len(d.peeks()) > before and d.find("spring.txt") is not None
    d.h("release")
    time.sleep(0.8)
    c.ok("holding a dragged file over a folder springs it open", opened)
    if os.path.exists(p("Drop", "Spring", "drag-me-2.txt")):
        shutil.move(p("Drop", "Spring", "drag-me-2.txt"), p("Drop", "drag-me-2.txt"))
    d.close_all()
    d.open_popover()
    _, dpeek = d.hover_row("Drop", within=d.popover()["frame"])
    a = dpeek["frame"]
    d.drag({"text": "drag-me-2.txt", "within": a},
           [({"text": "Pull", "within": a}, 200), ({"text": "drag-me-2.txt", "within": a}, 900)], release=False)
    c.ok("moving off before it opens: nothing opens", d.find("pull.txt") is None)
    d.h("release")
    time.sleep(0.6)
    c.manual("the blink before a spring-load, the trackpad tick", "visual / touch")
    c.manual("a drag that starts in Finder (its spring-opened peek stays open crossing windows; click outside closes both)",
             "needs Finder, which MonarchVerify doesn't read")


@check(8, "Add/remove shortcut")
def check_shortcuts(d, c):
    d.open_popover()
    _, dpeek = d.hover_row("Drop", within=d.popover()["frame"])
    a = dpeek["frame"]
    d.drag({"text": "Pull", "within": a}, [({"statusItem": True}, 200)])
    seen = []
    until = time.time() + 1.2
    while time.time() < until:
        icon = d.find(statusItem=True)
        kids = d.h("tree", depth=3)  # the checkmark has its own description
        seen.append(json.dumps(icon))
        if "Shortcut added" in json.dumps(kids):
            seen.append("checkmark")
            break
        time.sleep(0.1)
    d.close_all()
    d.open_popover()
    d.type("pull")
    time.sleep(0.4)
    c.ok("a folder dropped on the icon appears at the top level", d.find("Pull", within=d.popover()["frame"]) is not None)
    if "checkmark" in seen:
        c.ok("the icon shows a checkmark after the drop", True)
    else:
        c.manual("the icon shows a checkmark for a second", "not visible to Accessibility")
    d.click("Pull", within=d.popover()["frame"], button="right")
    if d.wait(text="Remove from Monarch", role="AXMenuItem", timeout=1.5):
        d.h("press", target={"text": "Remove from Monarch", "role": "AXMenuItem"})
        time.sleep(0.6)
    c.ok("Remove from Monarch removes it", d.find("Pull", within=d.popover()["frame"]) is None)
    d.close_all()
    d.open_popover()

    for i in range(3):
        if not d.popover():
            d.open_popover()
        pk = [w for w in d.peeks() if d.find("drag-me-2.txt", within=w["frame"])]
        if not pk:
            _, dpeek = d.hover_row("Drop", within=d.popover()["frame"])
            pk = [dpeek] if dpeek else []
        if not c.ok(f"drop {i + 1} on the icon: the popover and Drop's peek are still open", bool(pk) and d.popover() is not None):
            break
        d.drag({"text": "drag-me-2.txt", "within": pk[0]["frame"]}, [({"statusItem": True}, 150)])
        time.sleep(0.8)
    closed = d.click_outside()
    c.ok("after drops on the icon, a click outside closes popover and peek", closed, str(d.h("windows")["windows"]))
    # Those drops added drag-me-2.txt as a shortcut; take it off again.
    d.open_popover()
    d.type("drag")
    time.sleep(0.4)
    if d.find("drag-me-2.txt", within=d.popover()["frame"]):
        d.click("drag-me-2.txt", within=d.popover()["frame"], button="right")
        if d.wait(text="Remove from Monarch", role="AXMenuItem", timeout=1.5):
            d.h("press", target={"text": "Remove from Monarch", "role": "AXMenuItem"})
    c.manual("dropping an existing shortcut again shows no checkmark", "visual")


def resize_to(d, width, height):
    """Drags the resize grip until the popover is width × height (window
    frame), a few tries at most: the grip's travel isn't one-to-one."""
    for _ in range(4):
        pop = d.popover()["frame"]
        dw, dh = width - pop[2], height - pop[3]
        if abs(dw) <= 2 and abs(dh) <= 2:
            return True
        grip = d.find("Resize")
        gx, gy = grip["frame"][0] + grip["frame"][2] / 2, grip["frame"][1] + grip["frame"][3] / 2
        d.drag({"x": gx, "y": gy}, [({"x": gx + dw / 2, "y": gy + dh}, 0)], end_anywhere=True)
        time.sleep(0.4)
    pop = d.popover()["frame"]
    return abs(width - pop[2]) <= 2 and abs(height - pop[3]) <= 2


@check(9, "Resize")
def check_resize(d, c):
    pop = d.open_popover()["frame"]
    d.drag({"text": "Resize"}, [({"x": pop[0] + pop[2] - 9 + 40, "y": pop[1] + pop[3] - 9 + 30}, 0)], end_anywhere=True)
    time.sleep(0.5)
    bigger = d.popover()["frame"]
    c.ok("dragging the grip resizes the popover", bigger[2] > pop[2] + 20 and bigger[3] > pop[3] + 15, f"{pop} → {bigger}")
    d.hotkey()
    again = d.open_popover()["frame"]
    c.ok("the size persists after reopening", abs(again[2] - bigger[2]) <= 2 and abs(again[3] - bigger[3]) <= 2,
         f"{bigger} → {again}")
    c.ok("dragging it back restores the size", resize_to(d, pop[2], pop[3]), str(d.popover()["frame"]))


@check(10, "Scrolled top-level list")
def check_scrolled(d, c):
    pop = d.open_popover()["frame"]
    size = (pop[2], pop[3])
    if not c.ok("shrink the popover so the list scrolls", resize_to(d, pop[2], pop[3] - 150), str(d.popover()["frame"])):
        return
    pop = d.popover()["frame"]
    y0 = d.find("Alpha")["frame"][1]
    body = popover_body(pop)
    d.travel(body[0] + body[2] / 2, body[1] + body[3] / 2)
    d.h("scroll", x=body[0] + body[2] / 2, y=body[1] + body[3] / 2, lines=-10)
    time.sleep(0.6)
    y1 = d.find("Alpha")["frame"][1]     # scrolled-away rows keep frames, behind the header
    c.ok("the list scrolled", y0 - y1 >= 40, f"Alpha's row moved {y0 - y1} px")
    # Come onto the header and the footer from outside the popover, so the
    # pointer crosses no row on the way: a row it crosses may rightly open
    # its peek. Any peek that opens or moves while it rests there belongs
    # to a row you can't see.
    out_x = pop[0] + pop[2] + 40
    header = d.find("Type to filter")
    footer = [t for t in d.find_all(text="items", contains=True) if inside(t["frame"], pop)]
    for name, el in [("header", header), ("footer", footer[0] if footer else None)]:
        if not el:
            c.skip(f"resting on the {name}", "not found")
            continue
        ex, ey = el["frame"][0] + el["frame"][2] / 2, el["frame"][1] + el["frame"][3] / 2
        cx, cy = d.h("cursor")["cursor"]["at"]
        d.h("move", x=out_x, y=cy, ms=100)
        d.h("move", x=out_x, y=ey, ms=100)
        time.sleep(0.6)
        before = {(w["number"], tuple(w["frame"])) for w in d.peeks()}
        d.h("move", x=ex, y=ey, ms=150)
        time.sleep(0.9)
        after = {(w["number"], tuple(w["frame"])) for w in d.peeks()}
        c.ok(f"resting on the {name}: no hidden row opens a peek", after <= before, f"{before} → {after}")
    d.hotkey()
    d.wait_closed()
    icon = d.find(statusItem=True)
    d.move_to(icon["frame"][0] + icon["frame"][2] / 2, icon["frame"][1] + icon["frame"][3] / 2)
    d.hotkey()
    time.sleep(0.8)
    c.ok("reopening with the mouse over the icon: no peek opens", d.popover() is not None and not d.peeks())
    d.park()
    for _ in range(14):
        d.key(DOWN)
    name = d.highlighted()
    pop = d.popover()["frame"]
    el = d.find(name, within=pop) if name else None
    c.ok("↓ through the list scrolls the highlighted row into view",
         bool(el) and pop[1] + 40 <= el["frame"][1] <= pop[1] + pop[3] - 30, f"{name}: {el and el['frame']}, popover {pop}")
    for _ in range(20):                  # back to the top, then the old size
        d.key(UP)
    resize_to(d, *size)


@check(11, "Get Info")
def check_get_info(d, c):
    pop = d.open_popover()["frame"]
    d.click("Alpha", within=pop, button="right")
    d.wait(text="Get Info", role="AXMenuItem", timeout=1.5)
    titles = [m.get("title") for m in d.find_all(role="AXMenuItem")]
    c.ok("Get Info sits directly under Show in Finder",
         "Show in Finder" in titles and titles.index("Show in Finder") + 1 < len(titles)
         and titles[titles.index("Show in Finder") + 1] == "Get Info", str(titles))
    finder_before = {w["number"] for w in finder_windows(d)}
    prompts_before = {w["number"] for w in d.h("windows", owners=["UserNotificationCenter"])["windows"]
                      if w["owner"] == "UserNotificationCenter"}
    d.h("press", target={"text": "Get Info", "role": "AXMenuItem"})
    new = new_finder_windows(d, finder_before)
    c.ok("Finder's Info window opens", bool(new))
    prompts = [w for w in d.h("windows", owners=["UserNotificationCenter"])["windows"]
               if w["owner"] == "UserNotificationCenter" and w["number"] not in prompts_before]
    c.ok("no permission prompt", not prompts)
    close_new_finder_windows(d, new)
    c.manual("the Info window shows the folder's size", "Finder's window isn't read")

    d.open_popover()
    pop = d.popover()["frame"]
    d.click("Alpha", within=pop, mods=["cmd"])
    d.click("Long", within=pop, mods=["cmd"])
    d.click("Long", within=pop, button="right")
    d.wait(role="AXMenuItem", timeout=1.5)
    titles = [m.get("title") for m in d.find_all(role="AXMenuItem")]
    c.ok("no Get Info for a multi-selection", "Get Info" not in titles and bool(titles), str(titles))
    d.key(ESC)
    d.key(ESC)
    d.click("Gone", within=pop, button="right")
    d.wait(role="AXMenuItem", timeout=1.5)
    titles = [m.get("title") for m in d.find_all(role="AXMenuItem")]
    c.ok("no Get Info for a shortcut whose folder is gone", "Get Info" not in titles and bool(titles), str(titles))
    d.key(ESC)


def finder_windows(d):
    """Finder's ordinary windows, front to back."""
    return [w for w in d.h("windows", owners=["Finder"])["windows"] if w["owner"] == "Finder" and w["layer"] == 0]


def new_finder_windows(d, before, timeout=3.0):
    """Finder windows that weren't there in `before` (a set of numbers)."""
    until = time.time() + timeout
    while time.time() < until:
        new = [w for w in finder_windows(d) if w["number"] not in before]
        if new:
            time.sleep(0.3)
            return [w for w in finder_windows(d) if w["number"] not in before]
        time.sleep(0.2)
    return []


def close_new_finder_windows(d, new):
    """Closes the Finder windows this run opened, and only those: ⌘W goes
    only while Finder is in front and its front window is one of them."""
    mine = {w["number"] for w in new}
    for _ in range(len(mine) + 1):
        wins = finder_windows(d)
        if not wins or wins[0]["number"] not in mine or d.front() != "com.apple.finder":
            break
        d.key(KEY_W, "cmd", app="com.apple.finder")
        time.sleep(0.5)
    left = [w["number"] for w in finder_windows(d) if w["number"] in mine]
    if left:
        print(f"    note: left Finder window(s) {left} open: Finder wasn't in front to close them")


@check(12, "Row shortcuts")
def check_row_keys(d, c):
    throwaway = p("Alpha", "aaa-throwaway.txt")
    write(throwaway)
    d.open_popover()
    d.park()
    d.key(DOWN)
    d.key(RIGHT)
    time.sleep(0.6)
    d.settle()
    for _ in range(14):
        if d.highlighted() == "alpha-one.txt":
            break
        d.key(DOWN)
    if not c.ok("reach alpha-one.txt with the arrows", d.highlighted() == "alpha-one.txt"):
        return
    a = d.peeks()[0]["frame"]
    d.key(KEY_C, "cmd", "opt")
    c.ok("⌥⌘C shows \"Copied path\"", d.wait("Copied path", timeout=1.0) is not None)
    c.ok("…and copies the path", d.h("pbRead").get("text") == p("Alpha", "alpha-one.txt"))
    d.wait("Copied path", gone=True, timeout=2.0)
    d.key(KEY_C, "cmd")
    c.ok("⌘C shows \"Copied alpha-one.txt\"", d.wait("Copied alpha-one.txt", timeout=1.0) is not None)
    c.ok("…and copies the file", d.h("pbRead").get("files") == [p("Alpha", "alpha-one.txt")])
    time.sleep(1.7)
    c.ok("the notice goes after about 1.5 s", d.find("Copied alpha-one.txt") is None)

    finder_before = {w["number"] for w in finder_windows(d)}
    d.key(KEY_I, "cmd")
    new = new_finder_windows(d, finder_before)
    c.ok("⌘I opens Finder's Info window", bool(new))
    close_new_finder_windows(d, new)

    d.open_popover()
    d.park()
    d.key(DOWN)
    d.key(RIGHT)
    time.sleep(0.6)
    for _ in range(14):
        if d.highlighted() == "alpha-one.txt":
            break
        d.key(DOWN)
    finder_before = {w["number"] for w in finder_windows(d)}
    d.key(RETURN, "cmd")
    new = new_finder_windows(d, finder_before)
    front = d.front()
    c.ok("⌘↩ reveals it in Finder", front == "com.apple.finder" and bool(new), f"frontmost {front}, {len(new)} new window(s)")
    close_new_finder_windows(d, new)

    # Context menu shows the same keys.
    d.open_popover()
    _, apeek = d.hover_row("Alpha", within=d.popover()["frame"])
    a = apeek["frame"]
    d.click("alpha-one.txt", within=a, button="right")
    d.wait(text="Copy", role="AXMenuItem", timeout=1.5)
    items = {m.get("title"): m for m in d.find_all(role="AXMenuItem")}
    for title, char in [("Copy", "C"), ("Copy Path", "C"), ("Show in Finder", None), ("Get Info", "I"),
                        ("Move to Trash", None)]:
        m = items.get(title)
        c.ok(f"menu: {title} shows its key", bool(m) and (m.get("cmdChar") or m.get("cmdKey") is not None)
             and (char is None or m.get("cmdChar") == char), str(m and {k: m.get(k) for k in ("cmdChar", "cmdKey", "cmdMods")}))
    # Plain Space. It read ⌘Space, which opens Spotlight. AX reports
    # "no ⌘" as bit 8 of the modifiers.
    m = items.get("Quick Look")
    c.ok("menu: Quick Look shows plain Space, not ⌘Space",
         bool(m) and isinstance(m.get("cmdMods"), int) and bool(m["cmdMods"] & 8),
         str(m and {k: m.get(k) for k in ("cmdChar", "cmdKey", "cmdMods")}))
    if "Copy Name" in items:
        d.h("press", target={"text": "Copy Name", "role": "AXMenuItem"})
        c.ok("Copy Name shows \"Copied name\"", d.wait("Copied name", timeout=1.0) is not None)
        c.ok("…and copies the name", d.h("pbRead").get("text") == "alpha-one.txt")
    else:
        c.ok("menu has Copy Name", False, str(list(items)))
    d.wait("Copied name", gone=True, timeout=2.0)
    d.click("picture.png", within=a, button="right")
    if d.wait(text="Copy Dimensions", contains=True, role="AXMenuItem", timeout=1.5):
        d.h("press", target={"text": "Copy Dimensions", "contains": True, "role": "AXMenuItem"})
        c.ok("Copy Dimensions shows \"Copied 64 × 48\"", d.wait("Copied 64 × 48", timeout=1.0) is not None)
        c.ok("…and copies the size", d.h("pbRead").get("text") == "64 × 48")
    else:
        c.ok("an image's menu has Copy Dimensions", False)
        d.key(ESC)

    # Multi-selection copy.
    d.click("alpha-one.txt", within=a, mods=["cmd"])
    d.click("old-file.txt", within=a, mods=["cmd"])
    d.click("report.txt", within=a, mods=["cmd"])
    d.key(KEY_C, "cmd")
    c.ok("⌘C on three selected rows shows \"Copied 3 items\"", d.wait("Copied 3 items", timeout=1.0) is not None)
    d.key(ESC)
    # A filter drops the selected rows it hides, so the footer and the keys
    # act only on rows on screen (⌘⌫ trashed hidden ones, found 2026-12-13).
    d.wait(text="Copied ", contains=True, gone=True, timeout=2.0)
    d.click("alpha-one.txt", within=a, mods=["cmd"])
    d.click("report.txt", within=a, mods=["cmd"])
    d.move("report.txt", within=a)
    d.type("rep")
    time.sleep(0.5)
    c.ok("a filter hiding a selected row drops it from the selection (\"1 selected\")",
         d.find("1 selected") is not None,
         str([e.get("value") or e.get("title") for e in d.find_all(text=" selected", contains=True)]))
    d.key(KEY_C, "cmd")
    c.ok("…and ⌘C copies only the row on screen", d.wait("Copied report.txt", timeout=1.0) is not None)
    d.key(ESC)
    d.key(ESC)

    # ⌘⌫ on a throwaway file.
    d.close_all()
    d.open_popover()
    d.park()
    d.key(DOWN)
    d.key(RIGHT)
    time.sleep(0.6)
    for _ in range(14):
        if d.highlighted() == "aaa-throwaway.txt":
            break
        d.key(DOWN)
    if d.highlighted() == "aaa-throwaway.txt":
        d.key(DELETE, "cmd")
        time.sleep(1.0)
        c.ok("⌘⌫ moves the file to the Trash", not os.path.exists(throwaway))
        nxt = d.highlighted()
        c.ok("…and the highlight moves to the next row", nxt not in (None, "aaa-throwaway.txt"), str(nxt))
    else:
        c.skip("⌘⌫ on a throwaway file", "couldn't highlight it")

    # Must-not-trash cases.
    d.close_all()
    d.open_popover()
    d.park()
    d.type("al")
    d.key(DELETE, "cmd")
    time.sleep(0.3)
    field = d.find(role="AXTextField")
    c.ok("in the header filter, ⌘⌫ deletes its text", field is not None and not field.get("value"),
         str(field and field.get("value")))
    c.ok("…and trashes nothing", os.path.exists(p("Alpha")))
    # The caret stays in the header field after → into a peek. ⌘⌫ there
    # trashed the peek's highlighted row (found 2026-12-13).
    d.close_all()
    d.open_popover()
    d.park()
    d.type("kin")
    time.sleep(0.3)
    kinds_before = sorted(os.listdir(p("Kinds")))
    d.key(RIGHT)
    time.sleep(0.7)
    d.key(DELETE, "cmd")
    time.sleep(1.0)
    field = d.find(role="AXTextField")
    c.ok("after → into a peek, ⌘⌫ still clears the header filter", field is not None and not field.get("value"),
         str(field and field.get("value")))
    c.ok("…and trashes nothing in the peek", sorted(os.listdir(p("Kinds"))) == kinds_before,
         str(set(kinds_before) - set(os.listdir(p("Kinds")))))
    d.close_all()
    d.open_popover()
    _, apeek = d.hover_row("Alpha", within=d.popover()["frame"])
    d.move("alpha-one.txt", within=apeek["frame"])
    time.sleep(0.3)
    d.type("one")
    time.sleep(0.3)
    c.ok("typing over a peek opens its filter", d.find("one", within=d.peeks()[0]["frame"]) is not None)
    d.key(DELETE, "cmd")
    time.sleep(0.5)
    c.ok("in a peek's filter, ⌘⌫ clears the filter", d.find("one", within=d.peeks()[0]["frame"]) is None)
    c.ok("…and the file stays", os.path.exists(p("Alpha", "alpha-one.txt")))
    d.close_all()
    c.manual("pasting ⌘C'd files into a Finder window", "the clipboard check above covers what's copied")
    c.manual("⌘⌫ on two selected top-level shortcuts (throwaway folders) removes both rows, none left greyed",
             "trashing shortcut folders here would shift the rows other checks count on")


@check(13, "Sort menu and cursors")
def check_sort_menu(d, c):
    d.open_popover()
    _, apeek = d.hover_row("Alpha", within=d.popover()["frame"])
    a = apeek["frame"]
    sort = d.find("Sort", role="AXMenuButton", within=a)
    c.ok("the sort button has a tooltip", bool(sort) and bool(sort.get("help")), str(sort and sort.get("help")))
    d.click("Sort", role="AXMenuButton", within=a)
    d.wait(role="AXMenuItem", timeout=1.5)
    checked = [m.get("title") for m in d.find_all(role="AXMenuItem") if m.get("mark")]
    if "Name" not in checked:            # sort orders persist per folder
        d.h("press", target={"text": "Name", "role": "AXMenuItem"})
        time.sleep(0.4)
        d.click("Sort", role="AXMenuButton", within=a)
        d.wait(role="AXMenuItem", timeout=1.5)
        checked = [m.get("title") for m in d.find_all(role="AXMenuItem") if m.get("mark")]
    c.ok("the menu checks the current order and a named direction", sorted(checked) == ["A to Z", "Name"], str(checked))
    d.h("press", target={"text": "Date Modified", "role": "AXMenuItem"})
    time.sleep(0.4)
    d.click("Sort", role="AXMenuButton", within=a)
    d.wait(role="AXMenuItem", timeout=1.5)
    checked = [m.get("title") for m in d.find_all(role="AXMenuItem") if m.get("mark")]
    c.ok("choosing Date Modified checks Newest First", "Date Modified" in checked and "Newest First" in checked, str(checked))
    d.h("press", target={"text": "Name", "role": "AXMenuItem"})
    time.sleep(0.3)
    d.click("More")
    d.wait(text="Sort By", role="AXMenuItem", timeout=1.5)
    c.ok("··· has Sort By", d.find(text="Sort By", role="AXMenuItem") is not None)
    d.key(ESC)
    d.key(ESC)

    # Straight onto the grip as the popover opens, then 60 points along the
    # footer and back, five times. The window's background view answers
    # AppKit's cursor question with the arrow wherever SwiftUI takes no
    # clicks, and AppKit asks again only on crossing a tracking area: a
    # cursor pushed on hover lost on arrival in 4 of 6 tries, and SwiftUI's
    # pointerStyle lost on every return (2026-12-13). The grip is an AppKit
    # view with its own tracking area now.
    seen = []
    for _ in range(5):
        d.close_all()
        d.park()
        d.open_popover()
        grip = d.find("Resize")
        if not grip:
            break
        gx, gy = grip["frame"][0] + grip["frame"][2] / 2, grip["frame"][1] + grip["frame"][3] / 2
        d.move_to(gx, gy)
        time.sleep(0.4)
        on = (d.h("cursor")["cursor"].get("matches") or ["?"])[0]
        d.move_to(gx - 60, gy, ms=80)
        time.sleep(0.3)
        away = (d.h("cursor")["cursor"].get("matches") or ["?"])[0]
        d.move_to(gx, gy, ms=80)
        time.sleep(0.4)
        back = (d.h("cursor")["cursor"].get("matches") or ["?"])[0]
        seen.append((on, away, back))
    if len(seen) == 5 and not any("?" in t for t in seen):
        c.ok("the grip shows a diagonal resize cursor, every time (5 opens)",
             all(on.startswith("resize") for on, _, _ in seen), str(seen))
        c.ok("…the arrow beside it on the footer", all(away == "arrow" for _, away, _ in seen), str(seen))
        c.ok("…and the resize cursor again on coming back", all(back.startswith("resize") for _, _, back in seen),
             str(seen))
    else:
        c.manual("the grip shows a diagonal resize cursor", f"cursor not recognised: {seen}")
    c.manual("the cursor keeps through the grip drag and goes back to the arrow", "visual")
    # A breadcrumb link's pointing hand, pushed on hover. SwiftUI's
    # pointerStyle(.link) showed the arrow 3 times of 3 here: peeks are
    # never key (2026-12-13).
    hands = []
    for _ in range(3):
        d.close_all()
        d.open_popover()
        _, apeek = d.hover_row("Alpha", within=d.popover()["frame"])
        _, ipeek = d.hover_row("Inner", within=apeek["frame"]) if apeek else (None, None)
        if not ipeek:
            break
        d.move("Alpha", within=ipeek["frame"])
        time.sleep(0.4)
        hands.append((d.h("cursor")["cursor"].get("matches") or ["?"])[0])
    c.ok("a breadcrumb link shows the pointing hand, every time (3 tries)",
         len(hands) == 3 and all(m == "pointingHand" for m in hands), str(hands))
    c.manual("a breadcrumb's pointing hand doesn't stick when its peek closes", "not automated yet")


@check(14, "Unreadable folders")
def check_unreadable(d, c):
    locked = p("Alpha", "locked")
    os.makedirs(locked, exist_ok=True)
    os.chmod(locked, 0)
    try:
        d.open_popover()
        _, apeek = d.hover_row("Alpha", within=d.popover()["frame"])
        _, lpeek = d.hover_row("locked", within=apeek["frame"])
        seen = d.texts(within=lpeek["frame"]) if lpeek else []
        c.ok("a folder you can't read says so", any("don't have permission" in t for t in seen), str(seen[:4]))
        c.ok("…with no Open Privacy Settings button", lpeek is not None and not any("Open Privacy Settings" in t for t in seen))
    finally:
        os.chmod(locked, 0o755)
        os.rmdir(locked)
    d.close_all()
    if not os.path.isdir(os.path.expanduser("~/Library/Mail")):
        c.skip("~/Library/Mail: Open Privacy Settings", "no ~/Library/Mail on this Mac")
        return
    d.open_popover()
    _, lib = d.hover_row("Library", within=d.popover()["frame"])
    if lib:
        d.move_to(lib["frame"][0] + lib["frame"][2] / 2, lib["frame"][1] + 120)
        time.sleep(0.3)
        d.type("mail")
        time.sleep(0.5)
        _, mpeek = d.hover_row("Mail", within=lib["frame"])
        seen = d.texts(within=mpeek["frame"]) if mpeek else []
        c.ok("~/Library/Mail says macOS is blocking Monarch", any("blocking Monarch" in t for t in seen), str(seen[:4]))
        c.ok("…with an Open Privacy Settings button", any("Open Privacy Settings" in t for t in seen))


@check(15, "Top-level preview by content")
def check_top_level_preview(d, c):
    d.open_popover()
    _, kpeek = d.hover_row("Kinds", within=d.popover()["frame"])
    d.drag({"text": "notes.zzqqx", "within": kpeek["frame"]}, [({"statusItem": True}, 200)])
    time.sleep(0.8)
    d.close_all()
    pop = d.open_popover()["frame"]
    d.type("notes")
    time.sleep(0.4)
    if not c.ok("notes.zzqqx dropped on the icon appears at the top level", d.find("notes.zzqqx", within=pop) is not None):
        return
    _, prev = d.hover_row("notes.zzqqx", within=pop)
    seen = d.texts(within=prev["frame"]) if prev else []
    c.ok("hovering it opens a text preview", any("zzqqx body" in t for t in seen), str(seen[:4]))
    d.click("notes.zzqqx", within=pop, button="right")
    if d.wait(text="Remove from Monarch", role="AXMenuItem", timeout=1.5):
        d.h("press", target={"text": "Remove from Monarch", "role": "AXMenuItem"})
        time.sleep(0.5)
    c.ok("Remove from Monarch takes it off", d.find("notes.zzqqx", within=d.popover()["frame"]) is None)


@check(16, "Volumes")
def check_volumes(d, c):
    def order():
        return [t for t in d.texts() if t in SHORTCUTS]
    pop = d.open_popover()["frame"]
    before = d.find("OnVolume", within=pop)
    if not c.ok("a shortcut on a mounted volume shows", before is not None):
        return
    places = order()
    d.close_all()
    sh("hdiutil", "detach", "-force", f"/Volumes/{VOLUME_NAME}")
    time.sleep(1.5)
    pop = d.open_popover()["frame"]
    row = d.find("OnVolume", within=pop)
    c.ok("ejecting it keeps the row in place", row is not None and order() == places, str(order()))
    c.manual("the row is greyed with an eject badge", "visual")
    d.close_all()
    sh("hdiutil", "attach", "-nobrowse", VOLUME_IMAGE)
    time.sleep(2.0)
    pop = d.open_popover()["frame"]
    row = d.find("OnVolume", within=pop)
    c.ok("remounting: the row is back in place", row is not None and order() == places
         and abs(row["frame"][1] - before["frame"][1]) <= 2, str(order()))
    _, vpeek = d.hover_row("OnVolume", within=pop)
    c.ok("…and opens again", vpeek is not None and d.find("v.txt") is not None)


# ---------------------------------------------------------------- runner

def write_report(results, started):
    counts = {}
    lines = [f"# MonarchVerify report — {time.strftime('%Y-%m-%d %H:%M', time.localtime(started))}", ""]
    for c in results:
        lines.append(f"## {c.num}. {c.title}")
        for status, name, detail in c.items:
            counts[status] = counts.get(status, 0) + 1
            lines.append(f"- **{status}** {name}" + (f" — {detail}" if detail and status != "PASS" else ""))
        lines.append("")
    summary = ", ".join(f"{v} {k.lower()}" for k, v in sorted(counts.items()))
    lines.insert(1, f"\n{summary}; {round(time.time() - started)} s\n")
    with open(REPORT, "w") as f:
        f.write("\n".join(lines))
    return summary


import contextlib


@contextlib.contextmanager
def session():
    """Quits your Monarch, starts the test copy and the helper, and puts
    everything back afterwards (clipboard, volume, your Monarch)."""
    if not os.path.exists(HELPER):
        sys.exit("Run `verify.py setup` first.")
    os.makedirs(CACHE, exist_ok=True)
    open(TRACE, "w").close()
    print("Preparing the test copy and fixtures…")
    make_copy()
    make_fixtures()
    mount_volume()
    seed_defaults()
    yours = monarch_pids(copy=False)
    h = None
    try:
        for pid, _ in yours:
            os.kill(pid, 15)
        time.sleep(1.0)
        subprocess.run(["open", "-n", COPY], check=True)
        time.sleep(2.5)
        h = Helper()
        h("pbSave")
        yield h, Driver(h)
    finally:
        if h:
            try:
                h("pbRestore")
            except Exception:
                pass
            h.close()
        for pid, _ in monarch_pids(copy=True):
            os.kill(pid, 15)
        detach_volume()
        for _, app in yours:
            subprocess.run(["open", app])


def run(selected):
    started = time.time()
    results = []
    with session() as (h, d):
        print("Running — leave the Mac alone; moving the mouse stops the run.")
        for num in selected:
            title, fn = CHECKS[num]
            c = Check(num, title)
            results.append(c)
            trace(f"=== check {num}: {title}")
            try:
                fn(d, c)
            except Interrupted:
                c.ok("run stopped", False, "you moved the mouse")
                break
            except Skip as e:
                c.skip("check", str(e))
            except Exception as e:
                c.ok("check finished", False, f"{type(e).__name__}: {e} @ {traceback.extract_tb(e.__traceback__)[-1].lineno}")
            if not h("ping").get("targetRunning"):
                c.ok("Monarch still running", False, "CRASHED")
                subprocess.run(["open", "-n", COPY])
                time.sleep(2.5)
            try:
                d.close_all()
            except Interrupted:
                break
            except Exception:
                pass
            mark = "ok" if all(s != "FAIL" for s, _, _ in c.items) else "FAIL"
            print(f"  {num:>2}. {title}: {mark}")
    summary = write_report(results, started)
    print(f"\n{summary}\nReport: {REPORT}")


def explore():
    """Opens the popover, a peek and a context menu, and saves what the
    helper sees of each, for writing new checks."""
    out = {}
    with session() as (h, d):
        out["screens"] = h("screens")
        d.open_popover(via="click")
        out["popover_tree"] = h("tree")
        _, peek = d.hover_row("Alpha", within=d.popover()["frame"])
        out["peek"] = peek
        out["peek_windows"] = h("windows")
        out["attributed_row"] = h("attributed", target={"text": "report.txt"})
        out["cursor"] = h("cursor")
        d.click("alpha-one.txt", button="right")
        time.sleep(0.6)
        out["menu_windows"] = h("windows")
        out["menu"] = h("findAll", target={"role": "AXMenuItem"})
        d.key(ESC)
    path = os.path.join(CACHE, "explore.json")
    with open(path, "w") as f:
        json.dump(out, f, indent=1, ensure_ascii=False)
    print("saved", path)


SERVE_IN = os.path.join(CACHE, "serve-in.py")
SERVE_OUT = os.path.join(CACHE, "serve-out.txt")


def serve():
    """For writing checks: keeps a session open and runs each snippet that
    `verify.py send` hands it, with `d` (Driver), `h` (Helper) and `c` (a
    scratch Check) in scope. Ends on `send quit` or after 15 idle minutes."""
    import io, importlib.util
    c = None
    with session() as (h, d):
        print("serving", flush=True)
        idle_until = time.time() + 900
        while time.time() < idle_until:
            if not os.path.exists(SERVE_IN):
                time.sleep(0.1)
                continue
            code = open(SERVE_IN).read()
            os.remove(SERVE_IN)
            if code.strip() == "quit":
                break
            buf = io.StringIO()
            try:
                # Reload verify.py so edits to checks and the driver apply
                # without restarting the session.
                spec = importlib.util.spec_from_file_location("verify_live", os.path.abspath(__file__))
                live = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(live)
                d.__class__ = live.Driver
                c = live.Check(0, "serve")
                with contextlib.redirect_stdout(buf):
                    exec(code, {**vars(live), "d": d, "h": h, "c": c})
            except Interrupted:
                buf.write("INTERRUPTED: the mouse moved\n")
            except Exception:
                buf.write(traceback.format_exc())
            for item in (c.items if c else []):
                buf.write(" | ".join(item) + "\n")
            with open(SERVE_OUT + ".tmp", "w") as f:
                f.write(buf.getvalue())
            os.replace(SERVE_OUT + ".tmp", SERVE_OUT)
            idle_until = time.time() + 900


def send(code, timeout=300):
    if os.path.exists(SERVE_OUT):
        os.remove(SERVE_OUT)
    with open(SERVE_IN + ".tmp", "w") as f:
        f.write(code)
    os.replace(SERVE_IN + ".tmp", SERVE_IN)
    if code.strip() == "quit":
        return
    until = time.time() + timeout
    while time.time() < until and not os.path.exists(SERVE_OUT):
        time.sleep(0.1)
    print(open(SERVE_OUT).read() if os.path.exists(SERVE_OUT) else "no answer (is `verify.py serve` running?)")


if __name__ == "__main__":
    args = sys.argv[1:]
    if args[:1] == ["setup"]:
        identity = signing_identity(args[2] if args[1:2] == ["--identity"] and len(args) > 2 else None)
        build_helper(identity)
        subprocess.run(["open", "-n", HELPER, "--args", "--prompt"])
        print("Built", HELPER, "signed by", "ad hoc" if identity == "-" else identity,
              "\nIf it isn't switched on yet, switch it on in System Settings → Privacy & Security → "
              "Device Control and Data Access.")
    elif args[:1] == ["run"]:
        nums = [int(a) for a in args[1:]] or sorted(CHECKS)
        run(nums)
    elif args[:1] == ["explore"]:
        explore()
    elif args[:1] == ["serve"]:
        serve()
    elif args[:1] == ["send"]:
        send(open(args[1]).read() if len(args) > 1 and os.path.exists(args[1]) else (args[1] if len(args) > 1 else sys.stdin.read()))
    else:
        print(__doc__)
