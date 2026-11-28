import Foundation
import CoreGraphics
import Carbon.HIToolbox
import AppKit
import ApplicationServices

extension KeybindManager {
    /// Finds the closest eligible neighboring window in the specified direction.
    public static func findNeighbor(
        direction: Direction,
        from current: FocusedWindowInfo,
        among candidates: [FocusedWindowInfo]
    ) -> FocusedWindowInfo? {
        let currentRect = current.bounds
        let cx = currentRect.midX
        let cy = currentRect.midY

        var bestCandidate: FocusedWindowInfo? = nil
        var minScore: CGFloat = .infinity

        for cand in candidates {
            guard cand.windowID != current.windowID else { continue }
            let rect = cand.bounds
            let candX = rect.midX
            let candY = rect.midY

            let primaryDist: CGFloat
            let orthogonalDist: CGFloat
            let overlap: CGFloat

            switch direction {
            case .left:
                guard candX < cx else { continue }
                primaryDist = cx - candX
                orthogonalDist = abs(cy - candY)
                overlap = max(0, min(currentRect.maxY, rect.maxY) - max(currentRect.minY, rect.minY))

            case .right:
                guard candX > cx else { continue }
                primaryDist = candX - cx
                orthogonalDist = abs(cy - candY)
                overlap = max(0, min(currentRect.maxY, rect.maxY) - max(currentRect.minY, rect.minY))

            case .up:
                // CoreGraphics Y=0 at top of display
                guard candY < cy else { continue }
                primaryDist = cy - candY
                orthogonalDist = abs(cx - candX)
                overlap = max(0, min(currentRect.maxX, rect.maxX) - max(currentRect.minX, rect.minX))

            case .down:
                guard candY > cy else { continue }
                primaryDist = candY - cy
                orthogonalDist = abs(cx - candX)
                overlap = max(0, min(currentRect.maxX, rect.maxX) - max(currentRect.minX, rect.minX))
            }

            let score: CGFloat
            if overlap > 0 {
                score = primaryDist + (orthogonalDist * 0.5)
            } else {
                score = primaryDist + (orthogonalDist * 2.5) + 1000.0
            }

            if score < minScore {
                minScore = score
                bestCandidate = cand
            }
        }

        return bestCandidate
    }

    /// Focuses the neighboring window in the given direction.
    public func movefocus(direction: Direction) {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let eligible = WindowDetector.shared.getEligibleWindows()
        guard let neighbor = Self.findNeighbor(direction: direction, from: focused, among: eligible) else {
            return
        }
        focusWindow(neighbor)
    }

    /// Focuses the neighboring window in the given direction string (l, r, u, d, left, right, up, down).
    public func movefocus(direction: String) {
        guard let dir = Direction.from(string: direction) else {
            HyprLog.warning(.keybind, "Unknown direction for movefocus: '\(direction)'")
            return
        }
        movefocus(direction: dir)
    }

    /// Activates the application and raises the target window.
    public func focusWindow(_ target: FocusedWindowInfo) {
        // 1. Activate target application (prefer targeted makeKeyWindow to avoid raising other app windows)
        let madeKey = SkyLightBridge.shared.makeKeyWindow(pid: target.processID, windowID: target.windowID)
        if !madeKey {
            if let app = NSRunningApplication(processIdentifier: target.processID) {
                app.activate()
            }
        }

        // 2. Raise window via Accessibility APIs
        let appElement = AXUIElementCreateApplication(target.processID)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        var windowsVal: AnyObject?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsVal) == .success,
           let axWindows = windowsVal as? [AXUIElement] {
            for winElem in axWindows {
                let wid = WindowDetector.shared.getWindowID(for: winElem)
                if wid == target.windowID || (axWindows.count == 1 && wid == nil) {
                    AXUIElementPerformAction(winElem, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(winElem, kAXMainAttribute as CFString, kCFBooleanTrue)
                    AXUIElementSetAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, winElem)
                    break
                }
            }
        }

        // 3. Fallback: order above via SkyLightBridge
        SkyLightBridge.shared.orderWindow(windowID: target.windowID, op: .orderAbove)

        // 4. Notify hook & notification center
        onFocusWindow?(target)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacFocusWindow"),
            object: self,
            userInfo: ["windowID": target.windowID]
        )
    }

    /// Swaps the focused window with its neighbor in the tiling tree in the given direction.
    public func swapwindow(direction: Direction) {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let eligible = WindowDetector.shared.getEligibleWindows()
        guard let neighbor = Self.findNeighbor(direction: direction, from: focused, among: eligible) else {
            return
        }
        swapWindows(windowA: focused, windowB: neighbor)
    }

    /// Swaps the focused window with its neighbor using a direction string.
    public func swapwindow(direction: String) {
        guard let dir = Direction.from(string: direction) else {
            HyprLog.warning(.keybind, "Unknown direction for swapwindow: '\(direction)'")
            return
        }
        swapwindow(direction: dir)
    }

    /// Swaps frames between two windows and invokes the swap hook.
    public func swapWindows(windowA: FocusedWindowInfo, windowB: FocusedWindowInfo) {
        let frameA = windowA.bounds
        let frameB = windowB.bounds
        guard WorkspaceManager.framesShareDisplay(
            frameA,
            frameB,
            displays: HiddenWindowPlacement.allCGScreens()
        ) else {
            return
        }

        // Client window movement is owned exclusively by Accessibility (eliminates Double-Move Conflict)
        _ = WindowDetector.shared.setWindowFrame(windowID: windowA.windowID, frame: frameB)
        _ = WindowDetector.shared.setWindowFrame(windowID: windowB.windowID, frame: frameA)

        onSwapWindow?(windowA.windowID, windowB.windowID)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacSwapWindow"),
            object: self,
            userInfo: ["windowA": windowA.windowID, "windowB": windowB.windowID]
        )
    }

    /// Toggles the floating state of the active focused window.
    public func togglefloating() {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let wid = focused.windowID

        let wasFloating = stateStore.isFloating(wid)
        stateStore.setFloating(wid, floating: !wasFloating)
        let nowFloating = !wasFloating

        if nowFloating {
            _ = SkyLightBridge.shared.setWindowTags(windowID: wid, tag0: WindowTags.floating.rawValue)
        } else {
            _ = SkyLightBridge.shared.clearWindowTags(windowID: wid, tag0: WindowTags.floating.rawValue)
        }

        onToggleFloating?(wid, nowFloating)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacToggleFloating"),
            object: self,
            userInfo: ["windowID": wid, "isFloating": nowFloating]
        )
    }

    /// Toggles fullscreen state for the active focused window.
    public func fullscreen() {
        guard let focused = WindowDetector.shared.fastFocusedWindow() ?? WindowDetector.shared.getFocusedWindow() else { return }
        let wid = focused.windowID

        let savedRect = stateStore.getFullscreenFrame(wid)
        let wasFullscreen = (savedRect != nil)
        if wasFullscreen {
            stateStore.setFullscreen(wid, fullscreen: false)
        } else {
            stateStore.setFullscreen(wid, fullscreen: true, restoreFrame: focused.bounds)
        }

        let nowFullscreen = !wasFullscreen
        let targetFrame = wasFullscreen ? savedRect : focused.bounds

        self.onFullscreenToggle?(wid, nowFullscreen, targetFrame)

        NotificationCenter.default.post(
            name: Notification.Name("HyprMacToggleFullscreen"),
            object: self,
            userInfo: ["windowID": wid, "isFullscreen": nowFullscreen]
        )
    }

    /// Moves the focused window to the target workspace (1..9), anchored to
    /// the display under the pointer when the workspace is not already owned.
    public func movetoworkspace(
        number: Int,
        follow: Bool = true,
        pointerLocation: CGPoint? = nil,
        focusedWindow: FocusedWindowInfo? = nil
    ) {
        guard number >= 1 && number <= 9 else { return }
        guard let focused = focusedWindow ?? WindowDetector.shared.fastFocusedWindow() else { return }
        let wid = focused.windowID
        let restoreSourceFocus = !follow
        movetoworkspace(
            windowID: wid,
            number: number,
            follow: follow,
            pointerLocation: pointerLocation,
            restoreSourceFocus: restoreSourceFocus
        )
    }

    /// Toggles the special workspace / scratchpad.
    public func togglespecialworkspace(name: String = "scratchpad") {
        runOnMainActor {
            let bounds = WorkspaceManager.shared.tilingBounds(
                for: WorkspaceManager.shared.focusedMonitorID
            )
            WorkspaceManager.shared.toggleSpecialWorkspace(name: name, screenBounds: bounds)
        }
    }

    /// Moves the focused window to a special workspace / scratchpad.
    public func movetospecialworkspace(name: String = "scratchpad", silent: Bool = false) {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let wid = focused.windowID
        movetospecialworkspace(windowID: wid, name: name, silent: silent)
    }

    /// Moves a specific window to a special workspace / scratchpad.
    public func movetospecialworkspace(windowID: CGWindowID, name: String = "scratchpad", silent: Bool = false) {
        guard windowID > 0 else { return }
        runOnMainActor {
            self.setFloating(windowID: windowID, floating: true)
            let displayID = WorkspaceManager.shared.displayID(forWindow: windowID)
                ?? WorkspaceManager.shared.focusedMonitorID
            let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
            WorkspaceManager.shared.moveWindowToSpecialWorkspace(windowID, name: name, silent: silent, screenBounds: bounds)
            WorkspaceManager.shared.removeWindowFromLayoutEngine(windowID, on: displayID)
            WorkspaceManager.shared.applyCurrentFrames(on: displayID)
        }
    }

    /// Moves a specific window to the target workspace (1..9), optionally following focus.
    public func movetoworkspace(
        windowID: CGWindowID,
        number: Int,
        follow: Bool = true,
        pointerLocation: CGPoint? = nil,
        restoreSourceFocus: Bool = false
    ) {
        guard windowID > 0, number >= 1 && number <= 9 else { return }
        let pointerPoint = pointerLocation ?? pointerLocationProvider()

        runOnMainActor {
            let targetDisplayID = WorkspaceManager.shared.moveWindowToWorkspaceUsingPointer(
                windowID: windowID,
                targetWorkspace: number,
                follow: follow,
                at: pointerPoint,
                restoreSourceFocus: restoreSourceFocus
            )
            if let targetDisplayID {
                let workspaceID = WorkspaceID(
                    displayID: targetDisplayID,
                    number: number
                )
                self.onMoveToWorkspace?(windowID, number)
                self.onMoveToWorkspaceID?(windowID, workspaceID)
            }
        }
    }

    /// Dispatches a layout message to the active layout engine (e.g. MasterEngine).
    public func layoutmsg(_ args: String) {
        if let onLayoutMsg = onLayoutMsg {
            onLayoutMsg(args)
            return
        }
        runOnMainActor {
            let focusedWid = WindowDetector.shared.fastFocusedWindow()?.windowID
            WorkspaceManager.shared.refreshFocusedMonitor(
                fromWindowFrame: focusedWid.flatMap {
                    WindowDetector.shared.getWindowBounds(windowID: $0)
                }
            )
            let displayID = WorkspaceManager.shared.focusedMonitorID
            let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
            if WorkspaceManager.shared.layoutTarget(for: displayID) == .master,
               let master = WorkspaceManager.shared.resolvedMasterEngine(on: displayID) {
                let result = master.handleLayoutMsg(args, activeWindowID: focusedWid, in: bounds)
                master.applyToSystem(windowFrames: result.frames, bridge: SkyLightBridge.shared)
                if let target = result.focusTarget {
                    WorkspaceManager.shared.focusWindow(wid: target)
                }
            }
        }
    }

    /// Focuses the specified monitor using an index ("0", "1"), relative ("+1", "-1"), or direction ("l", "r", "u", "d").
    public func focusmonitor(_ spec: String, pointerLocation: CGPoint? = nil) {
        let normalized = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pointerPoint = pointerLocation ?? pointerLocationProvider()
        if normalized == "mouse" {
            runOnMainActor {
                guard let target = WorkspaceManager.shared.focusMonitorUsingPointer(
                    at: pointerPoint
                ) else {
                    return
                }
                let targetWS = WorkspaceManager.shared.activeWorkspace(for: target)
                WorkspaceManager.shared.onWorkspaceChange?(targetWS)
                WorkspaceManager.shared.onWorkspaceIDChange?(
                    WorkspaceID(displayID: target, number: targetWS)
                )
            }
            return
        }

        if let onFocusMonitor = onFocusMonitor {
            onFocusMonitor(spec)
            return
        }
        runOnMainActor {
            let outputs = DisplayOutput.currentDisplays()
            let displays = outputs.map { (id: $0.displayID, frame: $0.frame) }
            let curID = WorkspaceManager.shared.focusedMonitorID
            if let target = WorkspaceManager.resolveTargetMonitor(from: curID, spec: spec, displays: displays) {
                let targetWS = WorkspaceManager.shared.activeWorkspace(for: target)
                WorkspaceManager.shared.setFocusedMonitor(target)
                WorkspaceManager.shared.onWorkspaceChange?(targetWS)
                WorkspaceManager.shared.onWorkspaceIDChange?(
                    WorkspaceID(displayID: target, number: targetWS)
                )
                WorkspaceManager.shared.focusBestWindow(on: target)
            }
        }
    }

    /// Moves the active focused window to the target monitor and follows focus.
    public func movewindowToMonitor(
        _ spec: String,
        focusedWindow: FocusedWindowInfo? = nil,
        pointerLocation: CGPoint? = nil
    ) {
        let pointerPoint = pointerLocation ?? pointerLocationProvider()
        guard let focused = focusedWindow ?? WindowDetector.shared.fastFocusedWindow() else { return }
        let wid = focused.windowID
        let normalized = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized == "mouse" {
            runOnMainActor {
                WorkspaceManager.shared.moveWindowToPointerMonitor(
                    windowID: wid,
                    follow: true,
                    at: pointerPoint
                )
            }
            return
        }

        runOnMainActor {
            let outputs = DisplayOutput.currentDisplays()
            let displays = outputs.map { (id: $0.displayID, frame: $0.frame) }
            let curID = WorkspaceManager.shared.displayID(forWindowFrame: focused.bounds)
                ?? WorkspaceManager.shared.focusedMonitorID
            if let target = WorkspaceManager.resolveTargetMonitor(from: curID, spec: spec, displays: displays) {
                let targetWS = WorkspaceManager.shared.activeWorkspace(for: target)
                WorkspaceManager.shared.moveWindowToWorkspace(
                    windowID: wid,
                    targetWorkspace: targetWS,
                    follow: true,
                    on: target
                )
            }
        }
    }

    /// Gracefully exits the HyprMac session.
    public func exitDispatcher() {
        onExit?()
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacExit"),
            object: self
        )
        DispatchQueue.main.async {
            NSApplication.shared.terminate(nil)
        }
    }
}
