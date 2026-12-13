// MonarchVerify — the hands of scripts/verify/verify.py. It reads the test
// copy of Monarch through Accessibility and sends synthetic mouse and
// keyboard events, one command at a time, over a socket the driver opens.
//
// macOS grants Accessibility (macOS 27: "Device Control and Data Access") to
// the app that was launched, so the driver starts this through LaunchServices:
//
//     open -n MonarchVerify.app --args --connect <socket>
//     open -n MonarchVerify.app --args --prompt      (adds it to the list)
//
// Limits, by design:
// - Accessibility reads only the test copy (bundle ID com.monarch.app.verify),
//   never your own Monarch or any other app.
// - It stops taking input commands once you move the mouse: anything more
//   than 30 points from where it last put the pointer ends the run.
// - It quits when the driver disconnects, after 5 idle minutes, or after
//   45 minutes in all.
//
// Keep this file stable. Its signature is ad hoc, so every rebuild makes
// macOS forget the permission. New checks belong in verify.py.

import AppKit
import ApplicationServices
import Darwin

let targetBundleID = "com.monarch.app.verify"
let hardDeadline = Date().addingTimeInterval(45 * 60)

_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)

let argv = CommandLine.arguments
if argv.contains("--prompt") {
    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    exit(0)
}
guard let ci = argv.firstIndex(of: "--connect"), ci + 1 < argv.count else {
    FileHandle.standardError.write("usage: MonarchVerify --connect <socket> | --prompt\n".data(using: .utf8)!)
    exit(2)
}

// MARK: - Socket

let sock = socket(AF_UNIX, SOCK_STREAM, 0)
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let path = argv[ci + 1]
withUnsafeMutableBytes(of: &addr.sun_path) { raw in
    let bytes = Array(path.utf8.prefix(raw.count - 1))
    raw.copyBytes(from: bytes)
    raw[bytes.count] = 0
}
let connected = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else { exit(4) }
var idle = timeval(tv_sec: 300, tv_usec: 0)
setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &idle, socklen_t(MemoryLayout<timeval>.size))

func send(_ obj: [String: Any]) {
    guard var data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
    data.append(0x0A)
    data.withUnsafeBytes { raw in
        var off = 0
        while off < raw.count {
            let n = write(sock, raw.baseAddress! + off, raw.count - off)
            if n <= 0 { exit(0) }
            off += n
        }
    }
}

var inbox = Data()
func nextCommand() -> [String: Any]? {
    while true {
        if let nl = inbox.firstIndex(of: 0x0A) {
            let line = inbox[inbox.startIndex..<nl]
            inbox.removeSubrange(inbox.startIndex...nl)
            return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
        }
        var buf = [UInt8](repeating: 0, count: 65536)
        let n = read(sock, &buf, buf.count)
        if n <= 0 { return nil }
        inbox.append(contentsOf: buf[0..<n])
    }
}

// MARK: - Target

func targetApp() -> NSRunningApplication? {
    NSRunningApplication.runningApplications(withBundleIdentifier: targetBundleID).first
}

// MARK: - Accessibility

let infoAttrs: [String] = [
    kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute,
    kAXDescriptionAttribute, kAXHelpAttribute, kAXIdentifierAttribute, kAXEnabledAttribute,
    kAXFocusedAttribute, kAXSelectedAttribute, kAXPositionAttribute, kAXSizeAttribute,
    "AXMenuItemMarkChar", "AXMenuItemCmdChar", "AXMenuItemCmdModifiers", "AXMenuItemCmdVirtualKey",
    kAXPlaceholderValueAttribute, kAXSelectedTextRangeAttribute, kAXChildrenAttribute,
]

func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var value: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
}

func children(_ el: AXUIElement) -> [AXUIElement] {
    (attr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

/// One node's attributes in a single round trip, as JSON-ready values.
func fetch(_ el: AXUIElement) -> (info: [String: Any], kids: [AXUIElement]) {
    var raw: CFArray?
    AXUIElementCopyMultipleAttributeValues(el, infoAttrs as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
    let values = (raw as [AnyObject]?) ?? []
    var info: [String: Any] = [:]
    var kids: [AXUIElement] = []
    var point = CGPoint.zero, size = CGSize.zero, havePoint = false, haveSize = false
    for (i, name) in infoAttrs.enumerated() where i < values.count {
        let v = values[i]
        if CFGetTypeID(v) == AXValueGetTypeID() {
            let axv = v as! AXValue
            switch AXValueGetType(axv) {
            case .cgPoint: AXValueGetValue(axv, .cgPoint, &point); havePoint = true
            case .cgSize: AXValueGetValue(axv, .cgSize, &size); haveSize = true
            case .cfRange:
                var r = CFRange(); AXValueGetValue(axv, .cfRange, &r)
                info["selectedRange"] = [r.location, r.length]
            default: break  // .axError: attribute missing
            }
            continue
        }
        let key: String
        switch name {
        case kAXRoleAttribute: key = "role"
        case kAXSubroleAttribute: key = "subrole"
        case kAXTitleAttribute: key = "title"
        case kAXValueAttribute: key = "value"
        case kAXDescriptionAttribute: key = "desc"
        case kAXHelpAttribute: key = "help"
        case kAXIdentifierAttribute: key = "id"
        case kAXEnabledAttribute: key = "enabled"
        case kAXFocusedAttribute: key = "focused"
        case kAXSelectedAttribute: key = "selected"
        case "AXMenuItemMarkChar": key = "mark"
        case "AXMenuItemCmdChar": key = "cmdChar"
        case "AXMenuItemCmdModifiers": key = "cmdMods"
        case "AXMenuItemCmdVirtualKey": key = "cmdKey"
        case kAXPlaceholderValueAttribute: key = "placeholder"
        case kAXChildrenAttribute:
            kids = (v as? [AXUIElement]) ?? []
            continue
        default: continue
        }
        if let s = v as? String { if !s.isEmpty { info[key] = String(s.prefix(300)) } }
        else if let n = v as? NSNumber {
            info[key] = (key == "enabled" || key == "focused" || key == "selected") ? n.boolValue as Any : n
        }
        else if let a = v as? NSAttributedString { info[key] = String(a.string.prefix(300)) }
    }
    if havePoint && haveSize {
        info["frame"] = [point.x, point.y, size.width, size.height].map { Int($0.rounded()) }
    }
    return (info, kids)
}

/// Where searches start: the app's windows (popover content, peeks, alerts,
/// Preferences), its open menus, and the status item. Not the main menu
/// bar, whose Edit › Copy would match row searches.
func roots(_ app: AXUIElement) -> [AXUIElement] {
    var out: [AXUIElement] = []
    func add(_ e: AXUIElement) {
        if !out.contains(where: { CFEqual($0, e) }) { out.append(e) }
    }
    ((attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).forEach(add)
    for kid in children(app) where (attr(kid, kAXRoleAttribute) as? String) != (kAXMenuBarRole as String) { add(kid) }
    if let extras = attr(app, "AXExtrasMenuBar") { add(extras as! AXUIElement) }
    return out
}

func rect(_ v: Any?) -> CGRect? {
    guard let a = v as? [Any], a.count == 4 else { return nil }
    let n = a.compactMap { ($0 as? NSNumber)?.doubleValue }
    return n.count == 4 ? CGRect(x: n[0], y: n[1], width: n[2], height: n[3]) : nil
}

/// Spec keys: text (matches title, value, desc or placeholder), contains,
/// role, subrole, help, within ([x,y,w,h]: the element's centre must be
/// inside), index, statusItem.
func matches(_ info: [String: Any], _ spec: [String: Any]) -> Bool {
    if let role = spec["role"] as? String, info["role"] as? String != role { return false }
    if let sub = spec["subrole"] as? String, info["subrole"] as? String != sub { return false }
    if let help = spec["help"] as? String, info["help"] as? String != help { return false }
    if let text = spec["text"] as? String {
        let contains = spec["contains"] as? Bool ?? false
        let fields = ["title", "value", "desc", "placeholder"].compactMap { info[$0] as? String }
        if !fields.contains(where: { contains ? $0.localizedCaseInsensitiveContains(text) : $0 == text }) { return false }
    }
    if let within = rect(spec["within"]) {
        guard let f = rect(info["frame"]), within.contains(CGPoint(x: f.midX, y: f.midY)) else { return false }
    }
    return spec["text"] != nil || spec["role"] != nil || spec["subrole"] != nil || spec["help"] != nil
}

func findAll(_ spec: [String: Any], in app: AXUIElement, limit: Int = 200) -> [(AXUIElement, [String: Any])] {
    if spec["statusItem"] as? Bool == true {
        guard let extras = attr(app, "AXExtrasMenuBar"), let item = children(extras as! AXUIElement).first else { return [] }
        return [(item, fetch(item).info)]
    }
    var found: [(AXUIElement, [String: Any])] = []
    var queue = roots(app)
    var budget = 6000
    while !queue.isEmpty, budget > 0, found.count < limit {
        let el = queue.removeFirst(); budget -= 1
        let (info, kids) = fetch(el)
        if matches(info, spec) { found.append((el, info)) }
        queue.append(contentsOf: kids)
    }
    return found
}

func find(_ spec: [String: Any], in app: AXUIElement) -> (AXUIElement, [String: Any])? {
    let all = findAll(spec, in: app, limit: (spec["index"] as? Int ?? 0) + 1)
    let i = spec["index"] as? Int ?? 0
    return i < all.count ? all[i] : nil
}

func tree(_ el: AXUIElement, depth: Int, budget: inout Int) -> [String: Any] {
    budget -= 1
    var (node, kids) = fetch(el)
    if depth > 0, budget > 0 {
        var out: [[String: Any]] = []
        for k in kids where budget > 0 { out.append(tree(k, depth: depth - 1, budget: &budget)) }
        if !out.isEmpty { node["children"] = out }
    }
    return node
}

/// Text runs with their fonts, for checking bold.
func attributedRuns(_ el: AXUIElement) -> [[String: Any]]? {
    var length = (attr(el, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue ?? 0
    if length == 0 { length = ((attr(el, kAXValueAttribute) as? String) ?? "").utf16.count }
    guard length > 0 else { return nil }
    var range = CFRange(location: 0, length: length)
    guard let param = AXValueCreate(.cfRange, &range) else { return nil }
    var value: AnyObject?
    guard AXUIElementCopyParameterizedAttributeValue(el, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                     param, &value) == .success,
          let s = value as? NSAttributedString else { return nil }
    var runs: [[String: Any]] = []
    s.enumerateAttributes(in: NSRange(location: 0, length: s.length)) { attrs, r, _ in
        var run: [String: Any] = ["text": (s.string as NSString).substring(with: r)]
        if let font = attrs[NSAttributedString.Key(kAXFontTextAttribute.takeUnretainedValue() as String)] as? [String: Any] {
            run["font"] = font["AXFontName"] ?? ""
            run["size"] = font["AXFontSize"] ?? 0
        }
        run["keys"] = attrs.keys.map(\.rawValue).sorted()
        runs.append(run)
    }
    return runs
}

// MARK: - Synthetic input (Quartz coordinates: top-left origin, like AX)

var lastPosted: CGPoint?

func cursorLocation() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }

/// False once the person has moved the mouse away from where we left it.
func personIdle() -> Bool {
    guard let last = lastPosted else { return true }
    let c = cursorLocation()
    return hypot(c.x - last.x, c.y - last.y) < 30
}

func postMouse(_ type: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, clicks: Int = 1,
               flags: CGEventFlags = []) {
    let e = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
    e?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
    e?.flags = flags   // always explicit: left unset, it takes whatever modifiers the system thinks are down
    e?.post(tap: .cghidEventTap)
    lastPosted = p
}

/// Moves in 10 ms steps so tracking areas along the way see the pointer
/// pass, as with a hand-moved mouse. `dragging` sends drag events instead.
func glide(to p: CGPoint, ms: Int, dragging: Bool = false, flags: CGEventFlags = []) {
    let start = cursorLocation()
    let n = max(1, ms / 10)
    for i in 1...n {
        let t = Double(i) / Double(n)
        let q = CGPoint(x: start.x + (p.x - start.x) * t, y: start.y + (p.y - start.y) * t)
        postMouse(dragging ? .leftMouseDragged : .mouseMoved, q, flags: flags)
        usleep(10_000)
    }
}

func flags(_ names: [String]) -> CGEventFlags {
    var f: CGEventFlags = []
    for n in names {
        switch n {
        case "cmd": f.insert(.maskCommand)
        case "opt", "alt": f.insert(.maskAlternate)
        case "shift": f.insert(.maskShift)
        case "ctrl": f.insert(.maskControl)
        case "fn": f.insert(.maskSecondaryFn)
        default: break
        }
    }
    return f
}

/// Modifier keys in the order they go down, with their flags.
let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
    (.maskControl, 59), (.maskAlternate, 58), (.maskShift, 56), (.maskCommand, 55), (.maskSecondaryFn, 63),
]

/// Presses the modifiers in `f` as real keys around `body`, then lets them
/// go, so the system's idea of which modifiers are down ends where it began.
func withModifiers(_ f: CGEventFlags, _ body: () -> Void) {
    let used = modifierKeys.filter { f.contains($0.0) }
    var held: CGEventFlags = []
    for (flag, code) in used {
        held.insert(flag)
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
        e?.flags = held
        e?.post(tap: .cghidEventTap)
        usleep(8_000)
    }
    body()
    for (flag, code) in used.reversed() {
        held.remove(flag)
        let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        e?.flags = held
        e?.post(tap: .cghidEventTap)
        usleep(8_000)
    }
}

func key(_ code: CGKeyCode, _ f: CGEventFlags) {
    withModifiers(f) {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            e?.flags = f
            e?.post(tap: .cghidEventTap)
            usleep(15_000)
        }
    }
}

/// US layout key codes, so typed letters arrive as real key presses.
let usKeys: [Character: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
    "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
    "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40,
    "n": 45, "m": 46, ".": 47, "-": 27, " ": 49,
]

func typeText(_ text: String) {
    for ch in text {
        let lower = Character(ch.lowercased())
        let code = usKeys[lower]
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: code ?? 0, keyDown: down)
            if code == nil || ch != lower {
                var units = Array(String(ch).utf16)
                e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
            }
            e?.flags = ch.isUppercase ? .maskShift : []
            e?.post(tap: .cghidEventTap)
            usleep(12_000)
        }
        usleep(25_000)
    }
}

// MARK: - Window server, screens, cursor, pasteboard

/// The test copy's on-screen windows, plus those of the named owners
/// ("*" for all: frames only, so the driver can find empty desktop to click).
func windows(pid: pid_t?, owners: [String]) -> [[String: Any]] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return info.compactMap { w in
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        let wpid = w[kCGWindowOwnerPID as String] as? pid_t
        guard (pid != nil && wpid == pid) || owners.contains(owner) || owners.contains("*") else { return nil }
        let b = w[kCGWindowBounds as String] as? [String: Double] ?? [:]
        return ["number": w[kCGWindowNumber as String] ?? 0, "owner": owner, "pid": wpid ?? 0,
                "layer": w[kCGWindowLayer as String] ?? 0, "alpha": w[kCGWindowAlpha as String] ?? 0,
                "frame": [b["X"], b["Y"], b["Width"], b["Height"]].map { Int(($0 ?? 0).rounded()) }]
    }
}

func screens() -> [[String: Any]] {
    let h = NSScreen.screens.first?.frame.height ?? 0
    func flip(_ r: NSRect) -> [Int] { [r.minX, h - r.maxY, r.width, r.height].map { Int($0.rounded()) } }
    return NSScreen.screens.map { ["frame": flip($0.frame), "visible": flip($0.visibleFrame)] }
}

func knownCursors() -> [(String, NSCursor)] {
    var list: [(String, NSCursor)] = [("arrow", .arrow), ("pointingHand", .pointingHand), ("iBeam", .iBeam),
                                      ("openHand", .openHand), ("closedHand", .closedHand)]
    if #available(macOS 15.0, *) {
        list.append(("resizeTopLeftBottomRight", NSCursor.frameResize(position: .bottomRight, directions: .all)))
        list.append(("resizeTopRightBottomLeft", NSCursor.frameResize(position: .bottomLeft, directions: .all)))
    }
    return list
}

func cursorInfo() -> [String: Any] {
    let c = cursorLocation()
    var out: [String: Any] = ["at": [Int(c.x), Int(c.y)]]
    guard let current = NSCursor.currentSystem else { return out }
    out["hotSpot"] = [current.hotSpot.x, current.hotSpot.y]
    out["size"] = [current.image.size.width, current.image.size.height]
    let tiff = current.image.tiffRepresentation
    out["matches"] = knownCursors().filter { name, k in
        (tiff != nil && k.image.tiffRepresentation == tiff)
            || (k.hotSpot == current.hotSpot && k.image.size == current.image.size)
    }.map(\.0)
    return out
}

var savedPasteboard: [[NSPasteboard.PasteboardType: Data]]?

// MARK: - Commands

func spec(_ cmd: [String: Any]) -> [String: Any] { cmd["target"] as? [String: Any] ?? [:] }

func point(_ cmd: [String: Any], _ app: AXUIElement) -> CGPoint? {
    if let x = (cmd["x"] as? NSNumber)?.doubleValue, let y = (cmd["y"] as? NSNumber)?.doubleValue {
        return CGPoint(x: x, y: y)
    }
    guard let t = cmd["target"] as? [String: Any], let (_, info) = find(t, in: app), let f = rect(info["frame"]) else { return nil }
    return CGPoint(x: f.midX + ((cmd["dx"] as? NSNumber)?.doubleValue ?? 0),
                   y: f.midY + ((cmd["dy"] as? NSNumber)?.doubleValue ?? 0))
}

let inputOps: Set<String> = ["move", "click", "drag", "scroll", "key", "type"]

send(["hello": true, "trusted": AXIsProcessTrusted()])

while let cmd = nextCommand() {
    let op = cmd["op"] as? String ?? ""
    var r: [String: Any] = ["op": op, "ok": true]
    defer { send(r) }
    if op == "quit" { send(r); exit(0) }
    guard Date() < hardDeadline else { r["ok"] = false; r["error"] = "time limit"; send(r); exit(0) }
    guard AXIsProcessTrusted() else { r["ok"] = false; r["error"] = "not trusted"; continue }
    // Lets NSWorkspace and NSRunningApplication catch up on app launches,
    // quits and activations, which arrive as run loop notifications.
    _ = CFRunLoopRunInMode(.defaultMode, 0, true)
    let running = targetApp()
    r["targetRunning"] = running != nil
    let pid = running?.processIdentifier
    let app = pid.map { AXUIElementCreateApplication($0) }
    if let app { AXUIElementSetMessagingTimeout(app, 3) }
    if inputOps.contains(op) && !personIdle() {
        r["ok"] = false; r["error"] = "interrupted: the mouse moved"; continue
    }
    let needsApp: Set<String> = ["find", "findAll", "wait", "tree", "attributed", "press", "setFocus"]
    if needsApp.contains(op) && app == nil { r["ok"] = false; r["error"] = "test copy not running"; continue }

    switch op {
    case "ping":
        r["pid"] = pid ?? 0
    case "find":
        if let (_, info) = find(spec(cmd), in: app!) { r["el"] = info } else { r["ok"] = false }
    case "findAll":
        r["els"] = findAll(spec(cmd), in: app!).map(\.1)
    case "wait":
        // Polls until the element appears (or with "gone", disappears).
        let gone = cmd["gone"] as? Bool ?? false
        let until = Date().addingTimeInterval((cmd["timeout"] as? NSNumber)?.doubleValue ?? 2)
        var hit = find(spec(cmd), in: app!)
        while (gone ? hit != nil : hit == nil) && Date() < until {
            usleep(80_000)
            hit = find(spec(cmd), in: app!)
        }
        r["ok"] = gone ? hit == nil : hit != nil
        if let (_, info) = hit { r["el"] = info }
    case "tree":
        var budget = cmd["max"] as? Int ?? 4000
        r["tree"] = roots(app!).map { tree($0, depth: cmd["depth"] as? Int ?? 40, budget: &budget) }
    case "attributed":
        if let (el, info) = find(spec(cmd), in: app!) {
            r["el"] = info
            r["runs"] = attributedRuns(el) ?? NSNull()
        } else { r["ok"] = false }
    case "press":
        if let (el, _) = find(spec(cmd), in: app!) {
            let err = AXUIElementPerformAction(el, (cmd["action"] as? String ?? kAXPressAction) as CFString)
            r["ok"] = err == .success; r["axError"] = err.rawValue
        } else { r["ok"] = false; r["error"] = "not found" }
    case "setFocus":
        if let (el, _) = find(spec(cmd), in: app!) {
            r["ok"] = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
        } else { r["ok"] = false }
    case "move":
        if let app, let p = point(cmd, app) {
            glide(to: p, ms: cmd["ms"] as? Int ?? 200); r["at"] = [Int(p.x), Int(p.y)]
        } else if let p = point(cmd, AXUIElementCreateSystemWide()) {
            glide(to: p, ms: cmd["ms"] as? Int ?? 200); r["at"] = [Int(p.x), Int(p.y)]
        } else { r["ok"] = false; r["error"] = "no point" }
    case "click":
        guard let p = app.flatMap({ point(cmd, $0) }) ?? point(cmd, AXUIElementCreateSystemWide()) else {
            r["ok"] = false; r["error"] = "no point"; break
        }
        let right = cmd["button"] as? String == "right"
        let f = flags(cmd["mods"] as? [String] ?? [])
        glide(to: p, ms: cmd["ms"] as? Int ?? 120)
        let count = cmd["count"] as? Int ?? 1
        withModifiers(f) {
            for c in 1...count {
                postMouse(right ? .rightMouseDown : .leftMouseDown, p, button: right ? .right : .left, clicks: c, flags: f)
                usleep(40_000)
                postMouse(right ? .rightMouseUp : .leftMouseUp, p, button: right ? .right : .left, clicks: c, flags: f)
                usleep(40_000)
            }
        }
        r["at"] = [Int(p.x), Int(p.y)]
    case "drag":
        // {"from": {...}, "path": [{"target"|"x","y", "ms", "hold"}], "release": true}
        let from = cmd["from"] as? [String: Any] ?? [:]
        guard let start = app.flatMap({ point(from, $0) }) else { r["ok"] = false; r["error"] = "no start"; break }
        glide(to: start, ms: 120)
        postMouse(.leftMouseDown, start)
        usleep(120_000)
        var at = start
        for leg in cmd["path"] as? [[String: Any]] ?? [] {
            guard let p = app.flatMap({ point(leg, $0) }) else { r["ok"] = false; r["error"] = "no point for a leg"; break }
            glide(to: p, ms: leg["ms"] as? Int ?? 300, dragging: true)
            at = p
            let hold = leg["hold"] as? Int ?? 0
            var held = 0
            while held < hold {
                postMouse(.leftMouseDragged, CGPoint(x: at.x + Double(held / 50 % 2), y: at.y))
                usleep(50_000); held += 50
            }
        }
        if cmd["release"] as? Bool ?? true { postMouse(.leftMouseUp, at) }
        r["at"] = [Int(at.x), Int(at.y)]
    case "release":
        postMouse(.leftMouseUp, cursorLocation())
    case "scroll":
        guard let p = app.flatMap({ point(cmd, $0) }) else { r["ok"] = false; r["error"] = "no point"; break }
        glide(to: p, ms: 120)
        let lines = cmd["lines"] as? Int ?? -3
        for _ in 0..<abs(lines) {
            let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                            wheel1: Int32(lines > 0 ? 1 : -1), wheel2: 0, wheel3: 0)
            e?.location = p
            e?.post(tap: .cghidEventTap)
            usleep(30_000)
        }
    case "key":
        key(CGKeyCode(cmd["code"] as? Int ?? 0), flags(cmd["mods"] as? [String] ?? []))
    case "type":
        typeText(cmd["text"] as? String ?? "")
    case "windows":
        r["windows"] = windows(pid: pid, owners: cmd["owners"] as? [String] ?? [])
    case "screens":
        r["screens"] = screens()
    case "cursor":
        r["cursor"] = cursorInfo()
    case "frontmost":
        // The app with keyboard focus, which is where keys go. Asked of
        // Accessibility: NSWorkspace's answer only updates while a run loop
        // runs, and this loop blocks on the socket.
        var f: NSRunningApplication?
        var focused: CFTypeRef?
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 2)
        if AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &focused) == .success,
           let el = focused, CFGetTypeID(el) == AXUIElementGetTypeID() {
            var fpid: pid_t = 0
            if AXUIElementGetPid(el as! AXUIElement, &fpid) == .success {
                f = NSRunningApplication(processIdentifier: fpid)
            }
        }
        r["bundleID"] = f?.bundleIdentifier ?? NSNull(); r["pid"] = f?.processIdentifier ?? 0
    case "pbSave":
        savedPasteboard = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            var d: [NSPasteboard.PasteboardType: Data] = [:]
            for t in item.types { if let data = item.data(forType: t) { d[t] = data } }
            return d
        }
        r["items"] = savedPasteboard?.count ?? 0
    case "pbRestore":
        if let saved = savedPasteboard {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects(saved.map { d in
                let item = NSPasteboardItem()
                for (t, data) in d { item.setData(data, forType: t) }
                return item
            })
        }
    case "pbRead":
        r["text"] = NSPasteboard.general.string(forType: .string) ?? NSNull()
        r["files"] = (NSPasteboard.general.readObjects(forClasses: [NSURL.self],
                       options: [.urlReadingFileURLsOnly: true]) as? [URL])?.map(\.path) ?? []
    case "pbClear":
        NSPasteboard.general.clearContents()
    default:
        r["ok"] = false; r["error"] = "unknown op"
    }
}
exit(0)
