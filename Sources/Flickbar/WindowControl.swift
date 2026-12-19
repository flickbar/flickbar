import AppKit
import ApplicationServices
import FlickbarCore

/// A window found through the Accessibility API. Coordinates are global, top-left origin.
@MainActor
struct AXWindow {
    let element: AXUIElement
    let app: AXUIElement

    private static let systemWide = AXUIElementCreateSystemWide()
    private static let fallbackTitlebarHeight: CGFloat = 28
    /// No title bar is taller, so a close button lower than this is hidden somewhere else.
    private static let maxTitlebarHeight: CGFloat = 100

    /// The Accessibility element under `point` (one round trip to the app there, so look it up once per gesture).
    static func element(at point: CGPoint) -> AXUIElement? {
        var hit: AXUIElement?
        return AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success ? hit : nil
    }

    /// The window `hit` belongs to, if any; with `titleBarOnly`, only when `point` is on its title bar.
    static func of(_ hit: AXUIElement, at point: CGPoint, titleBarOnly: Bool) -> AXWindow? {
        let window: AXUIElement? = hit.string(kAXRoleAttribute) == kAXWindowRole ? hit : hit.element(kAXWindowAttribute)
        guard let window, window.string(kAXSubroleAttribute) == kAXStandardWindowSubrole else { return nil }

        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid != getpid(),
              !GestureTap.excludedApps.contains(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""),
              let frame = window.frame else { return nil }
        let candidate = AXWindow(element: window, app: AXUIElementCreateApplication(pid))
        guard titleBarOnly else { return candidate }
        let height = candidate.titlebarHeight(windowTop: frame.minY)
        return point.y - frame.minY <= height ? candidate : nil
    }

    /// The frontmost app's focused window, for keyboard shortcuts. When Flickbar itself is frontmost (its Settings
    /// window, where a shortcut was just recorded and gets tried out), the app whose window is right behind it.
    static func focused() -> AXWindow? {
        let me = getpid()
        var pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if pid == nil || pid == me {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            pid = WindowOrder.frontmostOwner(in: windows, excluding: me)
        }
        guard let pid else { return nil }
        let element = AXUIElementCreateApplication(pid)
        guard let window = element.element(kAXFocusedWindowAttribute),
              window.string(kAXSubroleAttribute) == kAXStandardWindowSubrole else { return nil }
        return AXWindow(element: window, app: element)
    }

    /// The traffic-light buttons sit vertically centred in the title bar (also in tall unified toolbars),
    /// so mirror the close button's top padding below it. In full screen some apps park the hidden button
    /// far outside the title bar (Claude puts it at the bottom of the screen), so trust it only near the top.
    private func titlebarHeight(windowTop: CGFloat) -> CGFloat {
        guard let close = element.element(kAXCloseButtonAttribute)?.frame,
              close.minY >= windowTop - 1, close.maxY <= windowTop + Self.maxTitlebarHeight else { return Self.fallbackTitlebarHeight }
        return max(Self.fallbackTitlebarHeight, close.maxY + (close.minY - windowTop) - windowTop)
    }

    var frame: CGRect? { element.frame }

    /// Where `action` would put the window, for actions that move it. Shared by the preview and `perform`.
    func targetFrame(for action: WindowAction, gap: CGFloat = 0) -> CGRect? {
        guard let current = frame, let source = Self.visibleFrame(containing: current) else { return nil }
        switch action {
        case .snap(let target):
            let target = SnapGeometry.cycled(target, in: source, current: current, gap: gap)
            return SnapGeometry.frame(for: target, in: source, current: current, gap: gap)
        case .moveToDisplay(let direction):
            guard let destination = SnapGeometry.neighbor(of: source, in: Self.visibleFrames(), toward: direction) else { return nil }
            return SnapGeometry.relocate(current, from: source, to: destination)
        default:
            return nil
        }
    }

    func perform(_ action: WindowAction, gap: CGFloat = 0) {
        switch action {
        case .snap, .moveToDisplay:
            if let target = targetFrame(for: action, gap: gap) { place(target) }
        case .minimize, .restoreOrMinimize:
            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
        case .close:
            if let button = element.element(kAXCloseButtonAttribute) {
                AXUIElementPerformAction(button, kAXPressAction as CFString)
            }
        case .toggleFullscreen:
            let isFull = element.bool("AXFullScreen") ?? false
            AXUIElementSetAttributeValue(element, "AXFullScreen" as CFString, (!isFull) as CFBoolean)
        case .nextWindow, .appWindows, .hideApp, .quitApp:
            var pid: pid_t = 0
            guard AXUIElementGetPid(app, &pid) == .success, let running = NSRunningApplication(processIdentifier: pid) else { return }
            AppControl.perform(action, on: running)
        case .sendKeys(let key, let modifiers):
            var pid: pid_t = 0
            guard AXUIElementGetPid(app, &pid) == .success else { return }
            // Keys go to the app's key window: make it this one, in front. AX calls return once the app has
            // handled them, so the keys posted after arrive after the switch.
            AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(element, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            // A private source, so a held ⌥ or ⌃ (gesturing anywhere in a window) doesn't join the combination.
            let source = CGEventSource(stateID: .privateState)
            for down in [true, false] {
                guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(key), keyDown: down) else { return }
                event.flags = eventFlags(carbonModifiers: modifiers)
                event.postToPid(pid)
            }
        }
    }

    /// Moves the window to `target`. Apps with a minimum or maximum size keep their own; line it up with the target instead.
    func place(_ target: CGRect) {
        setFrame(target)
        if let actual = frame, !actual.isClose(to: target, tolerance: 2), let visible = Self.visibleFrame(containing: target) {
            setFrame(SnapGeometry.anchored(actual.size, to: target, in: visible))
        }
    }

    /// Visible frame of the screen the window is mostly on.
    var screen: CGRect? { frame.flatMap(Self.visibleFrame(containing:)) }

    func setFrame(_ rect: CGRect) {
        // Apps with enhanced UI on (set by assistive tools) animate and ignore frame changes.
        let enhanced = app.bool("AXEnhancedUserInterface") ?? false
        if enhanced { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        defer { if enhanced { AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) } }

        var size = rect.size, origin = rect.origin
        let axSize = AXValueCreate(.cgSize, &size)!, axOrigin = AXValueCreate(.cgPoint, &origin)!
        // Size first so the move isn't clamped by the old screen, then again in case the move clamped it.
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, axSize)
        AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, axOrigin)
        AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, axSize)
    }

    /// Visible frames (minus menu bar and Dock) of all screens, in AX coordinates.
    private static func visibleFrames() -> [CGRect] {
        guard let primary = NSScreen.screens.first else { return [] }
        return NSScreen.screens.map { s in
            let r = s.visibleFrame
            return CGRect(x: r.minX, y: primary.frame.maxY - r.maxY, width: r.width, height: r.height)
        }
    }

    /// Visible frame of the screen holding most of `rect`.
    private static func visibleFrame(containing rect: CGRect) -> CGRect? {
        visibleFrames().max { $0.intersection(rect).area < $1.intersection(rect).area }
    }
}

/// App-wide actions, for a window's app or an app's Dock icon.
@MainActor
enum AppControl {
    private static var dock: AXUIElement? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
            .map { AXUIElementCreateApplication($0.processIdentifier) }
    }

    /// The running app whose Dock icon `hit` is, if any.
    static func app(ofDockItem hit: AXUIElement) -> NSRunningApplication? {
        guard hit.string(kAXSubroleAttribute) == kAXApplicationDockItemSubrole,
              let url = hit.value("AXURL") as? URL, let id = bundleID(at: url) else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first
    }

    /// Read from disk each time: `Bundle(url:)` caches by path, and Safari gives a web app a new identifier when
    /// it's re-created, so a cached one stops matching the running app. Bundles laid out differently (iPhone and
    /// iPad apps' wrappers) still go through `Bundle`.
    private static func bundleID(at url: URL) -> String? {
        NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"] as? String
            ?? Bundle(url: url)?.bundleIdentifier
    }

    /// `hit` if it's the Dock tile of a minimized window (shown when windows don't minimize into their app's icon).
    static func minimizedWindowTile(_ hit: AXUIElement) -> AXUIElement? {
        hit.string(kAXSubroleAttribute) == "AXMinimizedWindowDockItem" ? hit : nil
    }

    /// Brings back the window a minimized-window tile stands for, then runs `action` on it.
    static func restore(_ tile: AXUIElement, then action: WindowAction?) {
        guard let title = tile.string(kAXTitleAttribute), let (window, app) = minimizedWindow(titled: title) else {
            // Pressing the tile restores it too, just without a window to run `action` on.
            AXUIElementPerformAction(tile, kAXPressAction as CFString)
            return
        }
        unminimize(window.element)
        app.activate()
        guard let action else { return }
        // shortcut: waits out the restore animation (about half a second), during which the window ignores
        // frame changes; watch for the animation's end instead if half a second proves wrong somewhere.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { WindowActions.run(action, on: window) }
    }

    /// The tile only has the window's title, so look for a minimized window with that title.
    /// shortcut: with two minimized windows of the same title in different apps, either may come back; match on more if that bites.
    private static func minimizedWindow(titled title: String) -> (AXWindow, NSRunningApplication)? {
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let element = AXUIElementCreateApplication(app.processIdentifier)
            // An app that's hung would otherwise stall this for seconds.
            AXUIElementSetMessagingTimeout(element, 0.25)
            if let window = standardWindows(of: element).first(where: { $0.bool(kAXMinimizedAttribute) == true && $0.string(kAXTitleAttribute) == title }) {
                return (AXWindow(element: window, app: element), app)
            }
        }
        return nil
    }

    /// Minimized windows report the dialog subrole, so they count whatever their subrole.
    private static func standardWindows(of app: AXUIElement) -> [AXUIElement] {
        (app.value(kAXWindowsAttribute) as? [AXUIElement] ?? []).filter {
            $0.string(kAXSubroleAttribute) == kAXStandardWindowSubrole || $0.bool(kAXMinimizedAttribute) == true
        }
    }

    private static func unminimize(_ window: AXUIElement) {
        AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    static func perform(_ action: WindowAction, on app: NSRunningApplication) {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        let windows = standardWindows(of: element)
        switch action {
        case .toggleFullscreen:
            let focused = element.element(kAXFocusedWindowAttribute)
            guard let window = windows.first(where: { $0 == focused }) ?? windows.first else { return }
            let target = AXWindow(element: window, app: element)
            let minimized = window.bool(kAXMinimizedAttribute) == true
            app.unhide()
            unminimize(window)
            app.activate()
            if minimized {
                // Wait out the restore animation, as when restoring a minimized window's Dock tile.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { WindowActions.run(action, on: target) }
            } else {
                WindowActions.run(action, on: target)
            }
        case .nextWindow:
            // Windows are listed front to back with minimized ones last, so raising the last one cycles through
            // all of them, bringing minimized ones back on the way.
            if let back = windows.count > 1 ? windows.last : windows.first(where: { $0.bool(kAXMinimizedAttribute) == true }) {
                unminimize(back)
            }
            app.activate()
        case .appWindows:
            app.unhide()
            // App Exposé leaves minimized windows out, so with all of them minimized it would show nothing.
            if !windows.isEmpty, windows.allSatisfy({ $0.bool(kAXMinimizedAttribute) == true }) {
                windows.forEach(unminimize)
                app.activate()
            } else if let item = dockItem(for: app) {
                // The Dock offers App Exposé as an accessibility action on a running app's icon.
                AXUIElementPerformAction(item, "AXShowExpose" as CFString)
            }
        case .hideApp:
            app.hide()
        case .quitApp:
            app.terminate()
        default:
            break
        }
    }

    private static func dockItem(for app: NSRunningApplication) -> AXUIElement? {
        let lists = dock?.value(kAXChildrenAttribute) as? [AXUIElement] ?? []
        let items = lists.flatMap { $0.value(kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        return items.first { (($0.value("AXURL") as? URL).flatMap(bundleID(at:))) == app.bundleIdentifier }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

private extension AXUIElement {
    func value(_ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, attribute as CFString, &value) == .success ? value : nil
    }

    func string(_ attribute: String) -> String? { value(attribute) as? String }
    func bool(_ attribute: String) -> Bool? { (value(attribute) as? NSNumber)?.boolValue }

    func element(_ attribute: String) -> AXUIElement? {
        guard let v = value(attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    var frame: CGRect? {
        guard let p = value(kAXPositionAttribute), let s = value(kAXSizeAttribute) else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
