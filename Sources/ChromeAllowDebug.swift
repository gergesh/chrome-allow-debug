import AppKit
import ApplicationServices

// ChromeAllowDebug — auto-approves ONLY the native "Allow remote debugging?"
// consent dialog that Chromium browsers show when an external app attaches over
// the DevTools/CDP protocol. It presses that dialog's "Allow" button via the
// macOS Accessibility API.
//
// Chromium shows the dialog in one of two forms:
//   - a modal AXSheet attached to a browser window, or
//   - a standalone top-level window titled "Allow remote debugging?" (e.g. when
//     the CDP client isn't tied to a particular browser window). Chrome may leave
//     this window out of the app's AXWindows list, so it is also found by
//     hit-testing the centre of the app's small on-screen windows.
//
// Safety: it only presses a button whose accessible label is exactly "Allow",
// and only inside either (a) an AXSheet whose own text contains "debug", or (b)
// a window whose title contains "remote debugging". Web content is never
// searched, so page text and page buttons can't satisfy either guard. Web
// permission bubbles (location/notifications/camera) are neither sheets nor
// titled that way, and other native sheets (print/save/etc.) don't contain that
// text — so nothing else is touched.

// Chromium-family browsers that show the "Allow remote debugging?" sheet.
let targetBundleIDs: Set<String> = [
    "com.google.Chrome",
    "com.google.Chrome.beta",
    "com.google.Chrome.canary",
    "com.google.Chrome.dev",
    "org.chromium.Chromium",
    "com.brave.Browser",
    "com.brave.Browser.beta",
    "com.brave.Browser.nightly",
    "com.microsoft.edgemac",
    "com.microsoft.edgemac.Beta",
    "com.vivaldi.Vivaldi",
    "com.operasoftware.Opera",
]

let pollInterval: TimeInterval = 1.0

@inline(__always)
func copyAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}

func strAttr(_ el: AXUIElement, _ attr: String) -> String? { copyAttr(el, attr) as? String }

func elArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
    guard let v = copyAttr(el, attr), CFGetTypeID(v) == CFArrayGetTypeID(),
          let arr = v as? [AXUIElement] else { return [] }
    return arr
}

func role(_ el: AXUIElement) -> String { strAttr(el, kAXRoleAttribute as String) ?? "" }

func children(_ el: AXUIElement) -> [AXUIElement] { elArray(el, kAXChildrenAttribute as String) }

// Bounded depth-first collection of descendants. Web areas are collected (so
// callers can tell a browser window apart) but never descended into: page text
// and page buttons must not be able to satisfy the guards.
func collect(_ el: AXUIElement, depth: Int, maxDepth: Int, into acc: inout [AXUIElement]) {
    if depth >= maxDepth { return }
    for c in children(el) {
        acc.append(c)
        if role(c) == "AXWebArea" { continue }
        collect(c, depth: depth + 1, maxDepth: maxDepth, into: &acc)
    }
}

func parent(_ el: AXUIElement) -> AXUIElement? {
    guard let v = copyAttr(el, kAXParentAttribute as String),
          CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

let logDF: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ msg: String) {
    let line = "[\(logDF.string(from: Date()))] \(msg)\n"
    FileHandle.standardOutput.write(line.data(using: .utf8)!)
}

struct TargetApp {
    let name: String
    let pid: pid_t
    let el: AXUIElement
}

func targetApps() -> [TargetApp] {
    NSWorkspace.shared.runningApplications
        .filter { targetBundleIDs.contains($0.bundleIdentifier ?? "") }
        .map { TargetApp(name: $0.localizedName ?? $0.bundleIdentifier ?? "?",
                         pid: $0.processIdentifier,
                         el: AXUIElementCreateApplication($0.processIdentifier)) }
}

// Walks up from any element to the AXWindow that contains it.
func enclosingWindow(_ el: AXUIElement) -> AXUIElement? {
    var cur: AXUIElement? = el
    for _ in 0..<40 {
        guard let c = cur else { return nil }
        if role(c) == "AXWindow" { return c }
        cur = parent(c)
    }
    return nil
}

// Chrome can omit the standalone consent window from AXWindows, but its
// elements are still reachable by hit-testing. Only small on-screen windows are
// probed: the dialog is a few hundred points wide, browser windows are not.
func hitTestedWindows(_ app: TargetApp) -> [AXUIElement] {
    guard let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] else { return [] }
    var out: [AXUIElement] = []
    for info in infos {
        guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.pid,
              (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let b = info[kCGWindowBounds as String],
              let r = CGRect(dictionaryRepresentation: b as! CFDictionary),
              (120...900).contains(r.width), (80...700).contains(r.height) else { continue }
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app.el, Float(r.midX), Float(r.midY), &hit) == .success,
              let hit, let w = enclosingWindow(hit) else { continue }
        out.append(w)
    }
    return out
}

// Every window we can reach for this app, deduplicated.
func candidateWindows(_ app: TargetApp) -> [AXUIElement] {
    var out: [AXUIElement] = []
    let found = elArray(app.el, kAXWindowsAttribute as String)
              + children(app.el).filter { role($0) == "AXWindow" }
              + hitTestedWindows(app)
    for w in found where !out.contains(where: { CFEqual($0, w) }) {
        out.append(w)
    }
    return out
}

func pressAllow(among desc: [AXUIElement], app: TargetApp, form: String) -> Bool {
    var pressed = false
    for el in desc where role(el) == "AXButton" {
        let title = strAttr(el, kAXTitleAttribute as String) ?? ""
        let adesc = strAttr(el, kAXDescriptionAttribute as String) ?? ""
        guard title == "Allow" || adesc == "Allow" else { continue }
        let r = AXUIElementPerformAction(el, kAXPressAction as CFString)
        if r == .success {
            log("Approved remote-debugging dialog (\(form)) in \(app.name).")
            pressed = true
        } else {
            log("Found Allow button (\(form)) in \(app.name) but AXPress failed (code \(r.rawValue)).")
        }
    }
    return pressed
}

// Returns true if it pressed an Allow button this pass.
func tryApproveOnce() -> Bool {
    var pressed = false
    for app in targetApps() {
        for w in candidateWindows(app) {
            // Standalone form: the window itself is the dialog. Its title is
            // the guard; a browser window (which has a web area) never counts,
            // even if the page happens to be titled that way.
            let title = (strAttr(w, kAXTitleAttribute as String) ?? "").lowercased()
            if title.contains("remote debugging") {
                var desc: [AXUIElement] = []
                collect(w, depth: 0, maxDepth: 12, into: &desc)
                if !desc.contains(where: { role($0) == "AXWebArea" }) {
                    pressed = pressAllow(among: desc, app: app, form: "window") || pressed
                    continue
                }
            }

            // Sheet form: sheets are shallow children of the browser window.
            var shallow: [AXUIElement] = []
            collect(w, depth: 0, maxDepth: 3, into: &shallow)
            for sheet in shallow where role(sheet) == "AXSheet" {
                var desc: [AXUIElement] = []
                collect(sheet, depth: 0, maxDepth: 12, into: &desc)

                // Guard: only the remote-debugging sheet mentions "debug".
                let looksLikeDebug = desc.contains { el in
                    guard role(el) == "AXStaticText" else { return false }
                    let text = (strAttr(el, kAXValueAttribute as String) ?? "") + " "
                             + (strAttr(el, kAXTitleAttribute as String) ?? "")
                    return text.lowercased().contains("debug")
                }
                guard looksLikeDebug else { continue }
                pressed = pressAllow(among: desc, app: app, form: "sheet") || pressed
            }
        }
    }
    return pressed
}

// Register with / prompt for Accessibility so the app appears in the list.
let trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
log("ChromeAllowDebug started. Accessibility trusted = \(trusted). Watching every \(pollInterval)s.")
if !trusted {
    log("NOT trusted for Accessibility yet — enable ChromeAllowDebug in "
      + "System Settings › Privacy & Security › Accessibility.")
}

// A process never sees an Accessibility grant (or revocation) made while it is
// running: AXIsProcessTrusted() keeps returning the value from launch. macOS
// broadcasts this notification whenever the Accessibility list changes, so exit
// then and let launchd (KeepAlive) start a fresh process that sees the change.
DistributedNotificationCenter.default().addObserver(
    forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main
) { _ in
    log("Accessibility permissions changed — restarting to pick them up.")
    exit(0)
}

if trusted {
    Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { _ in
        _ = tryApproveOnce()
    }
}
RunLoop.main.run()
