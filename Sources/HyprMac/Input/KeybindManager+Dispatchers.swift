import Foundation
import CoreGraphics
import Carbon.HIToolbox
import AppKit
import ApplicationServices

extension KeybindManager {
    /// Closes the active focused window using Accessibility APIs or SkyLight fallback,
    /// synchronized with windowsOut animation.
    public func killactive(requestedKey: String = "w") {
        // Strategy 1: Use WindowDetector to locate the exact active focused window
        if let info = WindowDetector.shared.getFocusedWindow() {
            let wid = info.windowID
            let pid = info.processID
            let appName = info.appName.lowercased()
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() ?? ""
            let isFinder = appName.contains("finder") || bundleID == "com.apple.finder"

            let isQuit = requestedKey.lowercased() == "q"

            let closeAction: @MainActor () -> Void = {
                if isFinder {
                    if !WindowCommandActions.pressCloseButton(pid: pid, windowID: wid) {
                        WindowCommandActions.closeFinderWindow(windowID: wid)
                    }
                    return
                }

                // If user pressed Q (Alt+Q / Cmd+Q -> Quit / Terminate active app):
                if isQuit {
                    if NSRunningApplication(processIdentifier: pid)?.terminate() == true { return }
                    WindowCommandActions.quitViaKeystroke(pid: pid)
                    return
                }

                // For window close (Alt+W / Cmd+W):
                // 1. Focused window's close button, when it is the window we resolved.
                let appElement = WindowCommandActions.applicationElement(pid: pid)
                var winVal: AnyObject?
                if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
                   let win = winVal,
                   WindowCommandActions.pressCloseButton(of: win as! AXUIElement) {
                    return
                }

                // 2. The app window matching wid.
                if WindowCommandActions.pressCloseButton(pid: pid, windowID: wid) { return }

                // 3. Fallback: "Close Window" / "Close" menu item, then Cmd+W, off the main thread.
                WindowCommandActions.closeViaMenuOrKeystroke(pid: pid)
            }

            runOnMainActor { [weak self] in
                // 1. Immediately trigger the close action on the target application
                closeAction()

                // 2. Notify layout to retile remaining sibling windows
                self?.onWindowClose?(wid)
                MainActor.assumeIsolated {
                    WorkspaceManager.shared.removeWindow(wid: wid)
                }

                // 3. Play visual windowsOut animation concurrently if enabled
                if AnimationEngine.shared.config.animationsEnabled {
                    let curBounds = AnimationEngine.shared.currentVisualFrame(windowID: wid)
                        ?? WindowDetector.shared.getWindowBounds(windowID: wid)
                        ?? info.bounds

                    AnimationEngine.shared.animateOut(
                        windowID: wid,
                        startFrame: curBounds,
                        borderWindowID: nil,
                        onComplete: nil
                    )
                }
            }
            return
        }

        // Strategy 2: Fallback to NSWorkspace frontmost application
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let isFinder = frontApp.bundleIdentifier?.lowercased() == "com.apple.finder" || frontApp.localizedName?.lowercased() == "finder"
            if isFinder {
                WindowCommandActions.closeFinderWindow(windowID: nil)
            } else if requestedKey.lowercased() == "q" {
                WindowCommandActions.quitViaKeystroke(pid: frontApp.processIdentifier)
            } else {
                WindowCommandActions.closeViaMenuOrKeystroke(pid: frontApp.processIdentifier)
            }
            return
        }
    }

    /// Minimizes the active focused window using Accessibility APIs and animation.
    public func minimizeactive() {
        guard let info = WindowDetector.shared.getFocusedWindow() else { return }
        let wid = info.windowID

        runOnMainActor { [weak self] in
            let bounds = WindowDetector.shared.getWindowBounds(windowID: wid) ?? info.bounds
            let displayID = WorkspaceManager.shared.displayID(forWindowFrame: bounds)
                ?? WorkspaceManager.shared.focusedMonitorID
            let screen = WorkspaceManager.shared.fullscreenBounds(for: displayID)

            let performDirectMin = {
                var minimized = WindowDetector.shared.setWindowMinimized(windowID: wid, minimized: true, pid: info.processID)
                if !minimized {
                    let appElement = AXUIElementCreateApplication(info.processID)
                    AXUIElementSetMessagingTimeout(appElement, 0.05)
                    var winVal: AnyObject?
                    if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
                       let win = winVal {
                        let axWindow = win as! AXUIElement
                        minimized = (AXUIElementSetAttributeValue(axWindow, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success)
                    }
                }
                if !minimized {
                    WindowCommandActions.minimizeViaMenuOrKeystroke(pid: info.processID)
                }
                self?.onWindowMinimize?(wid)
                MainActor.assumeIsolated {
                    // Request-time intent: Accessibility reports the window as visible for a few
                    // frames after a successful minimize request, so the layout must already
                    // know the window is leaving. Reconcilers converge only in the opposite
                    // direction (confirmed minimized => out of layout) and never treat that
                    // transient .visible reading as a user restore.
                    WorkspaceManager.shared.setWindowMinimized(wid, minimized: true)
                }
            }

            if AnimationEngine.shared.config.animationsEnabled {
                AnimationEngine.shared.animateMinimize(
                    windowID: wid,
                    currentFrame: bounds,
                    screenBounds: screen
                ) { _ in
                    performDirectMin()
                }
            } else {
                performDirectMin()
            }
        }
    }

    /// Restores a minimized window with unminimize animation.
    public func unminimizeWindow(windowID: CGWindowID, targetFrame: CGRect) {
        runOnMainActor {
            let displayID = WorkspaceManager.shared.displayID(forWindowFrame: targetFrame)
                ?? WorkspaceManager.shared.focusedMonitorID
            let screen = WorkspaceManager.shared.fullscreenBounds(for: displayID)
            AnimationEngine.shared.animateUnminimize(
                windowID: windowID,
                targetFrame: targetFrame,
                screenBounds: screen
            )
        }
    }

    func runOnMainActor(_ block: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                block()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    block()
                }
            }
        }
    }

    /// Emits a workspace change event and executes the virtual workspace switch.
    public func workspace(number: Int, pointerLocation: CGPoint? = nil) {
        guard number >= 1 && number <= 9 else { return }
        let pointerPoint = pointerLocation ?? pointerLocationProvider()

        // Perform virtual workspace transition via WorkspaceManager (SSOT)
        runOnMainActor {
            if let target = WorkspaceManager.shared.switchToWorkspaceUsingPointer(
                number: number,
                at: pointerPoint
            ) {
                let workspaceID = WorkspaceID(displayID: target, number: number)
                self.onWorkspaceChange?(number)
                self.onWorkspaceIDChange?(workspaceID)
            }
        }
    }

    /// Switches to the previously active workspace (1..9).
    public func switchToLastWorkspace(pointerLocation: CGPoint? = nil) {
        let pointerPoint = pointerLocation ?? pointerLocationProvider()
        onSwitchToLastWorkspace?()
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacSwitchToLastWorkspace"),
            object: self
        )
        runOnMainActor {
            WorkspaceManager.shared.switchToLastWorkspaceUsingPointer(at: pointerPoint)
        }
    }

    /// Toggles the split orientation in DwindleEngine and reapplies to system.
    public func togglesplit() {
        if let onToggleSplit = onToggleSplit {
            onToggleSplit()
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let displayID = WorkspaceManager.shared.focusedMonitorID
                guard WorkspaceManager.shared.layoutTarget(for: displayID) == .dwindle,
                      let dwindle = WorkspaceManager.shared.resolvedDwindleEngine(on: displayID) else {
                    return
                }
                let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
                let frames = dwindle.toggleSplit(in: bounds)
                dwindle.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
            }
        }
    }

    /// Adjusts the split ratio by delta (+/- 0.05) in DwindleEngine and reapplies to system.
    public func resizeWindow(delta: CGFloat) {
        if let onResizeWindow = onResizeWindow {
            onResizeWindow(delta)
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let displayID = WorkspaceManager.shared.focusedMonitorID
                guard WorkspaceManager.shared.layoutTarget(for: displayID) == .dwindle,
                      let dwindle = WorkspaceManager.shared.resolvedDwindleEngine(on: displayID) else {
                    return
                }
                let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
                let frames = dwindle.adjustSplitRatio(delta: delta, in: bounds)
                dwindle.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
            }
        }
    }

    /// Reloads the HyprMac configuration.
    public func reloadConfig() {
        onReloadConfig?()
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacReloadConfig"),
            object: self
        )
    }

    /// Launches applications via NSWorkspace.shared.openApplication or executes shell commands via Process.
    public func exec(command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // 1. Check if path points directly to an application bundle
        if trimmed.hasSuffix(".app") || FileManager.default.fileExists(atPath: trimmed) {
            let appURL = URL(fileURLWithPath: trimmed)
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
            return
        }

        // 2. Check standard macOS Application folders
        let searchPaths = [
            "/Applications/\(trimmed).app",
            "/System/Applications/\(trimmed).app",
            "/System/Applications/Utilities/\(trimmed).app",
            "\(NSHomeDirectory())/Applications/\(trimmed).app"
        ]
        for path in searchPaths {
            if FileManager.default.fileExists(atPath: path) {
                let appURL = URL(fileURLWithPath: path)
                let config = NSWorkspace.OpenConfiguration()
                NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
                return
            }
        }

        // 3. Check bundle identifier resolution
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
            return
        }

        // 4. In-daemon fast dispatch for internal desktop components
        let lower = trimmed.lowercased()
        if lower == "hyprmac wallpaper" || lower == "hyprmac gallery" || lower.hasSuffix("/hyprmac wallpaper") || lower.hasSuffix("/hyprmac gallery") {
            runOnMainActor { [weak self] in
                self?.onBuiltinShellAction?(.wallpaperGallery)
            }
            return
        }

        if lower == "hyprmac launcher" || lower == "hyprmac rofi" || lower.hasSuffix("/hyprmac launcher") || lower.hasSuffix("/hyprmac rofi") {
            runOnMainActor { [weak self] in
                self?.onBuiltinShellAction?(.launcher)
            }
            return
        }

        if lower == "hyprmac powermenu" || lower == "hyprmac wlogout" || lower.hasSuffix("/hyprmac powermenu") || lower.hasSuffix("/hyprmac wlogout") {
            runOnMainActor { [weak self] in
                self?.onBuiltinShellAction?(.powerMenu)
            }
            return
        }

        // 5. Launch shell command via Process with pre-resolved PATH
        var env = ProcessInfo.processInfo.environment
        let standardPaths = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existingPath = env["PATH"], !existingPath.isEmpty {
            env["PATH"] = "\(standardPaths):\(existingPath)"
        } else {
            env["PATH"] = standardPaths
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", trimmed]
        process.environment = env
        do {
            try process.run()
        } catch {
            let fallback = Process()
            fallback.executableURL = URL(fileURLWithPath: "/bin/sh")
            fallback.arguments = ["-c", trimmed]
            fallback.environment = env
            try? fallback.run()
        }
    }
}
