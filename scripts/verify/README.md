# MonarchVerify

Runs most of `VERIFY.md` against a test copy of Monarch, so a full pass
needs only a short manual look-and-feel round afterwards.

```bash
python3 scripts/verify/verify.py setup --identity NAME   # once: builds the helper app
python3 scripts/verify/verify.py run       # all checks (or: run 2 12)
```

`setup` builds `MonarchVerify.app` in `~/Library/Application Support/MonarchVerify/`,
signed with the code-signing identity NAME (any from
`security find-identity -v -p codesigning`; it's remembered for later
rebuilds). Without `--identity` it's signed ad hoc.
Switch it on in System Settings → Privacy & Security → **Device Control and
Data Access** (macOS 27; "Accessibility" before). Switch it off when you're
done if you like; it only needs it while a run is going.

What a run does:

- quits your Monarch and relaunches it at the end;
- copies `Monarch.app` as a test copy with bundle ID `com.monarch.app.verify`,
  so it has its own settings and never touches your shortcuts, pins or sorts;
- gives the copy fixture folders as shortcuts, in
  `~/Library/Caches/com.monarch.verify/` (outside iCloud), plus a small disk
  image for the volume check and `~/Library` for the Mail permission check;
- saves your clipboard and restores it at the end;
- takes over the mouse and keyboard for a few minutes. Moving the mouse
  stops it.

Safety rules the driver enforces: keys are sent only while the test copy is
the frontmost app (or one of its menus is open), except ⌘W to Finder, and only
while Finder's front window is one the run opened. Clicks and drops land only
on the test copy's windows or menu bar icon. "Click outside" clicks an empty spot in a Finder window the
run opens on a fixture folder, then closes that window: not the wallpaper,
which with "Click wallpaper to reveal desktop" on shoves every window aside.

The report goes to `~/Library/Caches/com.monarch.verify/report.md`. Items
marked MANUAL are the look-and-feel ones: blink, haptics, flicker, colours,
and drags that start in Finder.

Checks live in `verify.py`. Rebuilding the helper (after a change to
`MonarchVerify/main.swift`) keeps its permission only when it's signed with a
real identity. Signed ad hoc, every rebuild makes macOS forget it: remove the
old MonarchVerify entry (−) and switch the new one on.

Writing or fixing a check: `verify.py serve` keeps a session open (the test
copy running, your Monarch quit) and `verify.py send FILE` (or `send 'CODE'`)
runs a snippet in it with `d` (the driver) and `h` (the helper) in scope,
reloading `verify.py` first. `send quit` ends it. Every helper call of a run
or session is logged to `~/Library/Caches/com.monarch.verify/trace.log`.
