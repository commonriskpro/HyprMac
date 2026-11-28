import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// In-process replacements for the `osascript` fallbacks used when closing, quitting or
/// minimizing a window: Accessibility for buttons and menus, and keystrokes posted straight
/// to the target process (they never pass through the global event tap, so they cannot
/// re-trigger a HyprMac binding).
enum WindowCommandActions {
    /// AX messaging timeout per call. Fallbacks run off the main thread, so this bounds
    /// latency without blocking the compositor.
    static let messagingTimeout: Float = 0.05

    private static let fallbackQueue = DispatchQueue(
        label: "com.hyprmac.window-command-fallback",
        qos: .userInitiated
    )

    /// Menu paths tried, in order, to close a window.
    static let closeMenuPaths: [(menu: String, item: String)] = [
        ("File", "Close Window"), ("File", "Close"),
        ("Window", "Close Window"), ("Window", "Close")
    ]

    static let minimizeMenuPaths: [(menu: String, item: String)] = [
        ("Window", "Minimize")
    ]

    // MARK: - Accessibility

    static func applicationElement(pid: pid_t) -> AXUIElement {
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, messagingTimeout)
        return element
    }

    private static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        copyAttribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private static func isEnabled(_ element: AXUIElement) -> Bool {
        copyAttribute(element, kAXEnabledAttribute) as? Bool ?? false
    }

    /// Presses the close button of `window` when it exists and is enabled.
    static func pressCloseButton(of window: AXUIElement) -> Bool {
        guard let value = copyAttribute(window, kAXCloseButtonAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return false
        }
        let button = value as! AXUIElement
        guard isEnabled(button) else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    /// Presses the close button of the app's window whose CGWindowID is `windowID`.
    static func pressCloseButton(pid: pid_t, windowID: CGWindowID) -> Bool {
        let app = applicationElement(pid: pid)
        guard let windows = copyAttribute(app, kAXWindowsAttribute) as? [AXUIElement] else {
            return false
        }
        for window in windows where WindowDetector.shared.getWindowID(for: window) == windowID {
            if pressCloseButton(of: window) { return true }
        }
        return false
    }

    /// Presses the first enabled menu item matching one of `paths` in the app's menu bar.
    static func pressMenuItem(pid: pid_t, paths: [(menu: String, item: String)]) -> Bool {
        let app = applicationElement(pid: pid)
        guard let value = copyAttribute(app, kAXMenuBarAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return false
        }
        let menuBar = value as! AXUIElement

        var menusByTitle: [String: AXUIElement] = [:]
        for barItem in children(of: menuBar) {
            if let title = copyAttribute(barItem, kAXTitleAttribute) as? String,
               menusByTitle[title] == nil {
                menusByTitle[title] = barItem
            }
        }

        var itemsByMenu: [String: [AXUIElement]] = [:]
        for path in paths {
            guard let barItem = menusByTitle[path.menu] else { continue }
            let items: [AXUIElement]
            if let cached = itemsByMenu[path.menu] {
                items = cached
            } else {
                // A menu bar item has a single AXMenu child holding the actual items.
                items = children(of: barItem).flatMap { children(of: $0) }
                itemsByMenu[path.menu] = items
            }
            for item in items {
                guard copyAttribute(item, kAXTitleAttribute) as? String == path.item,
                      isEnabled(item) else { continue }
                if AXUIElementPerformAction(item, kAXPressAction as CFString) == .success {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Keystrokes

    /// Posts Cmd+`keyCode` directly to `pid`, bypassing the session event tap.
    @discardableResult
    static func postCommandKey(_ keyCode: Int, to pid: pid_t) -> Bool {
        guard pid > 0,
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: false) else {
            return false
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(pid)
        up.postToPid(pid)
        return true
    }

    // MARK: - Fallback chains (off the main thread)

    /// Menu item first, then Cmd+W.
    static func closeViaMenuOrKeystroke(pid: pid_t) {
        fallbackQueue.async {
            if pressMenuItem(pid: pid, paths: closeMenuPaths) { return }
            postCommandKey(kVK_ANSI_W, to: pid)
        }
    }

    /// Menu item first, then Cmd+M.
    static func minimizeViaMenuOrKeystroke(pid: pid_t) {
        fallbackQueue.async {
            if pressMenuItem(pid: pid, paths: minimizeMenuPaths) { return }
            postCommandKey(kVK_ANSI_M, to: pid)
        }
    }

    static func quitViaKeystroke(pid: pid_t) {
        postCommandKey(kVK_ANSI_Q, to: pid)
    }

    // MARK: - Finder

    /// Finder windows are closed by ID through Apple Events when Accessibility cannot do it
    /// (its close button is not always exposed once decorations are stripped).
    static func closeFinderWindow(windowID: CGWindowID?) {
        let target = windowID.map { "(first window whose id is \($0))" } ?? "front window"
        runAppleScript("tell application \"Finder\" to close \(target)")
    }

    private static func runAppleScript(_ source: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        try? process.run()
    }
}
