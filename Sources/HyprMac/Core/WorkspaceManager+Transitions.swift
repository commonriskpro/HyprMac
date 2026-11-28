import Cocoa
import CoreGraphics
import ApplicationServices

extension WorkspaceManager {
    /// Moves a window to the 1-pixel anchor offscreen using Accessibility without calling orderOut.
    @discardableResult
    public func hideWindow(wid: CGWindowID, force: Bool = false) -> Bool {
        guard wid > 0, force || !isPinned(wid) else { return false }
        let pid = windowPIDs[wid] ?? getPID(for: wid)
        if let p = pid {
            windowPIDs[wid] = p
        }

        let allScreens = cachedCGScreenFrames()

        // 1. Resolve current frame via storedFrames or SkyLight (avoiding synchronous AX IPC)
        var currentFrame: CGRect? = stateStore.getStoredFrame(wid)
        if currentFrame == nil || HiddenWindowPlacement.isParkedOrHidden(currentFrame!, screens: allScreens) {
            currentFrame = SkyLightBridge.shared.getWindowBounds(windowID: wid)
        }

        // 2. Preserve unhidden frame in storedFrames
        if let frame = currentFrame, !HiddenWindowPlacement.isParkedOrHidden(frame, screens: allScreens) {
            stateStore.setStoredFrame(frame, for: wid)
        }

        // 3. Determine size and screen to calculate the 1-pixel anchor
        let defaultScreen = outputsByDisplayID[focusedMonitorID]?.frame
            ?? allScreens.first
            ?? .zero
        let defaultSize = CGSize(width: max(200.0, defaultScreen.width * 0.5), height: max(200.0, defaultScreen.height * 0.5))
        let fallbackFrame = CGRect(origin: defaultScreen.origin, size: defaultSize)
        let baseFrame = stateStore.getStoredFrame(wid) ?? currentFrame ?? fallbackFrame
        let targetScreen = HiddenWindowPlacement.screen(for: baseFrame, among: allScreens)
        let otherScreens = allScreens.filter { $0 != targetScreen }

        let hiddenRect = HiddenWindowPlacement.calculate(
            screen: targetScreen,
            windowSize: baseFrame.size,
            preferredCorner: .bottomRight,
            otherScreens: otherScreens
        )
        var anchor = hiddenRect.origin

        // 4. Move window to the 1-pixel anchor using kAXPositionAttribute without orderOut
        let moved: Bool
        let winElem = WindowDetector.shared.getWindowAXElement(windowID: wid, pid: pid)
        if let elem = winElem {
            if let posVal = AXValueCreate(.cgPoint, &anchor) {
                AXUIElementSetAttributeValue(elem, kAXPositionAttribute as CFString, posVal)
            }
            moved = true
        } else {
            moved = WindowDetector.shared.setWindowPosition(windowID: wid, point: anchor, pid: pid)
        }

        // 5. Explicitly order outgoing window beneath all incoming workspace windows in WindowServer
        // so it cannot visually bleed or layer in front of active windows.
        SkyLightBridge.shared.orderWindow(windowID: wid, op: .orderBelow, relativeTo: 0)
        return moved
    }

    /// Restores a window back on screen from the 1-pixel anchor using Accessibility.
    /// Enforces Rift 1:1 growing vs. shrinking write order and position_only optimization.
    @discardableResult
    public func restoreWindow(wid: CGWindowID, targetFrame: CGRect? = nil) -> Bool {
        guard wid > 0 else { return false }
        let pid = windowPIDs[wid] ?? getPID(for: wid)
        if let p = pid {
            windowPIDs[wid] = p
        }

        if let target = targetFrame {
            stateStore.setStoredFrame(target, for: wid)
        }

        let defaultScreen = DisplayOutput.currentDisplays()
            .first(where: { $0.displayID == focusedMonitorID })?
            .frame ?? DisplayOutput.currentDisplays().first?.frame ?? .zero
        let defaultSize = CGSize(width: max(200.0, defaultScreen.width * 0.5), height: max(200.0, defaultScreen.height * 0.5))
        let fallbackFrame = CGRect(origin: defaultScreen.origin, size: defaultSize)
        let frame = targetFrame ?? stateStore.getStoredFrame(wid) ?? fallbackFrame

        if let winElem = WindowDetector.shared.getWindowAXElement(windowID: wid, pid: pid) {
            // Determine current size from stored frame or SkyLight (avoiding AX IPC)
            let curSz = stateStore.getStoredFrame(wid)?.size ?? SkyLightBridge.shared.getWindowBounds(windowID: wid)?.size ?? .zero

            var pt = frame.origin
            let posVal = AXValueCreate(.cgPoint, &pt)
            let sizeChanged = (curSz != .zero) && (abs(curSz.width - frame.size.width) > 0.5 || abs(curSz.height - frame.size.height) > 0.5)

            if !sizeChanged {
                // If size is unchanged: set ONLY Position (position_only: true). Do not write kAXSizeAttribute.
                if let pv = posVal {
                    AXUIElementSetAttributeValue(winElem, kAXPositionAttribute as CFString, pv)
                }
            } else {
                var sz = frame.size
                let newSizeVal = AXValueCreate(.cgSize, &sz)
                let grows = frame.size.width > curSz.width + 0.5 || frame.size.height > curSz.height + 0.5

                if grows {
                    // If size grows: set Position first, then Size.
                    if let pv = posVal {
                        AXUIElementSetAttributeValue(winElem, kAXPositionAttribute as CFString, pv)
                    }
                    if let sv = newSizeVal {
                        AXUIElementSetAttributeValue(winElem, kAXSizeAttribute as CFString, sv)
                    }
                } else {
                    // If size shrinks: set Size first, then Position.
                    if let sv = newSizeVal {
                        AXUIElementSetAttributeValue(winElem, kAXSizeAttribute as CFString, sv)
                    }
                    if let pv = posVal {
                        AXUIElementSetAttributeValue(winElem, kAXPositionAttribute as CFString, pv)
                    }
                    // Two-pass safeguard: re-apply size after position in case offscreen clamping occurred
                    if let sv = newSizeVal {
                        AXUIElementSetAttributeValue(winElem, kAXSizeAttribute as CFString, sv)
                    }
                }
            }

            AXUIElementPerformAction(winElem, kAXRaiseAction as CFString)
            SkyLightBridge.shared.orderWindow(windowID: wid, op: .orderAbove, relativeTo: 0)
            return true
        } else {
            _ = WindowDetector.shared.setWindowPosition(windowID: wid, point: frame.origin, pid: pid)
            SkyLightBridge.shared.orderWindow(windowID: wid, op: .orderAbove, relativeTo: 0)
            return false
        }
    }

    // MARK: - Workspace Transitions

    /// Switches one monitor to the specified workspace (1..9). Only windows active
    /// on this output are hidden, revealed, or retiled.
    public func switchToWorkspace(
        number: Int,
        on displayID: CGDirectDisplayID,
        in bounds: CGRect? = nil,
        dwindle: DwindleEngine? = nil,
        master: MasterEngine? = nil,
        borderManager: BorderManager? = nil,
        layout: MonitorLayoutTarget? = nil
    ) {
        guard number >= 1 && number <= 9 else { return }
        if !outputsByDisplayID.isEmpty && !isDisplayRegistered(displayID) {
            return
        }
        let oldWorkspace = activeWorkspace(for: displayID)
        let oldWorkspaceID = WorkspaceID(displayID: displayID, number: oldWorkspace)
        let targetWorkspaceID = WorkspaceID(displayID: displayID, number: number)
        guard number != oldWorkspace else {
            setFocusedMonitor(displayID)
            onWorkspaceChange?(number)
            onWorkspaceIDChange?(targetWorkspaceID)
            focusBestWindow(on: displayID)
            return
        }

        let effectiveBounds = bounds ?? tilingBounds(for: displayID)
        guard effectiveBounds != .zero else { return }
        let isFocusedMonitor = displayID == focusedMonitorID
        let oldActiveIDs = activeWindowIDs(on: displayID)

        manualSwitchInProgress = true
        manualSwitchInProgressByMonitor[displayID] = true
        defer {
            manualSwitchInProgressByMonitor[displayID] = false
            manualSwitchInProgress = manualSwitchInProgressByMonitor.values.contains(true)
        }

        // 1. Record currently focused window for the old active workspace
        let currentWid = WindowDetector.shared.fastFocusedWindow()?.windowID
            ?? lastFocusedPerWorkspace[oldWorkspaceID]
        if let current = currentWid, stateStore.workspaceID(for: current) == oldWorkspaceID {
            lastFocusedPerWorkspace[oldWorkspaceID] = current
        }

        activeWorkspaceByMonitor[displayID] = number
        previousWorkspaceByMonitor[displayID] = oldWorkspace
        setBounds(effectiveBounds, on: displayID)
        if let layout = layout {
            layoutTargetByMonitor[displayID] = layout
        }
        if isFocusedMonitor {
            previousWorkspace = oldWorkspace
            activeWorkspace = number
        }
        let switchTime = ProcessInfo.processInfo.systemUptime
        lastWorkspaceSwitchTimeByMonitor[displayID] = switchTime
        lastWorkspaceSwitchTime = switchTime

        // Step 1: Pre-calculate the new layout upfront using Master or Dwindle BEFORE moving any window
        let newActiveIDs = activeWindowIDs(on: displayID)
        let newActiveSet = Set(newActiveIDs)
        let outgoingIDs = oldActiveIDs.filter {
            !newActiveSet.contains($0) && !isPinned($0) && !isInSpecialWorkspace($0)
        }
        let incomingIDs = newActiveIDs.filter {
            !isPinned($0) && !isInSpecialWorkspace($0)
        }
        let tiledIDs = newActiveIDs.filter {
            !isPinned($0) &&
            !isInSpecialWorkspace($0) &&
            !(isFloating?($0) ?? stateStore.isFloating($0))
        }
        let targetLayout = layoutTarget(for: displayID)
        let effectiveMaster: MasterEngine?
        let effectiveDwindle: DwindleEngine?
        if targetLayout == .master {
            effectiveMaster = master ?? resolvedMasterEngine(for: targetWorkspaceID)
            effectiveDwindle = nil
            if let master { registerMasterEngine(master, for: targetWorkspaceID) }
        } else {
            effectiveMaster = nil
            effectiveDwindle = dwindle ?? resolvedDwindleEngine(for: targetWorkspaceID)
            if let dwindle { registerDwindleEngine(dwindle, for: targetWorkspaceID) }
        }
        var targetFrames: [CGWindowID: CGRect] = [:]
        if let m = effectiveMaster {
            targetFrames = Set(m.managedWindowOrder) == Set(tiledIDs)
                ? m.currentFrames()
                : m.tileWindows(windowIDs: tiledIDs, in: effectiveBounds)
        } else if let d = effectiveDwindle {
            targetFrames = Set(d.managedWindowOrder) == Set(tiledIDs)
                ? d.currentFrames()
                : d.tileWindows(windowIDs: tiledIDs, in: effectiveBounds)
        }
        let fullscreenBounds = fullscreenBounds(for: displayID)
        var fullscreenFrames: [CGWindowID: CGRect] = [:]
        for wid in newActiveIDs where (isFullscreen?(wid) == true || stateStore.isFullscreen(wid)) {
            targetFrames[wid] = fullscreenBounds
            fullscreenFrames[wid] = fullscreenBounds
        }
        fullscreenFramesByWorkspace[targetWorkspaceID] = fullscreenFrames

        let targetFocusWid = [lastFocusedPerWorkspace[targetWorkspaceID], newActiveIDs.first]
            .compactMap { $0 }
            .first(where: { newActiveSet.contains($0) })

        let allScreens = cachedCGScreenFrames()
        let defaultScreen = outputsByDisplayID[displayID]?.frame ?? effectiveBounds
        let defaultSize = CGSize(width: max(200.0, defaultScreen.width * 0.5), height: max(200.0, defaultScreen.height * 0.5))
        let fallbackFrame = CGRect(origin: defaultScreen.origin, size: defaultSize)

        struct WindowMoveItem: Sendable {
            let wid: CGWindowID
            let pid: pid_t
            let targetOrigin: CGPoint
            let finalFrame: CGRect
            let isHidden: Bool
        }

        var perApp: [pid_t: [WindowMoveItem]] = [:]

        // 1. Outgoing windows from this output only: pre-calculate offscreen geometry
        for wid in outgoingIDs {
            let pid = windowPIDs[wid] ?? getPID(for: wid) ?? 0
            if pid > 0 { windowPIDs[wid] = pid }

            let baseFrame = stateStore.getStoredFrame(wid) ?? fallbackFrame
            if stateStore.getStoredFrame(wid) == nil {
                stateStore.setStoredFrame(baseFrame, for: wid)
            }
            let targetScreen = HiddenWindowPlacement.screen(for: baseFrame, among: allScreens)
            let otherScreens = allScreens.filter { $0 != targetScreen }

            let hiddenRect = HiddenWindowPlacement.calculate(
                screen: targetScreen,
                windowSize: baseFrame.size,
                preferredCorner: .bottomRight,
                otherScreens: otherScreens
            )
            perApp[pid, default: []].append(WindowMoveItem(
                wid: wid,
                pid: pid,
                targetOrigin: hiddenRect.origin,
                finalFrame: hiddenRect,
                isHidden: true
            ))
        }

        // 2. Incoming windows for this output only: pre-calculate layout frames
        for wid in incomingIDs {
            let pid = windowPIDs[wid] ?? getPID(for: wid) ?? 0
            if pid > 0 { windowPIDs[wid] = pid }

            let targetFrame = targetFrames[wid] ?? stateStore.getStoredFrame(wid) ?? fallbackFrame
            stateStore.setStoredFrame(targetFrame, for: wid)

            perApp[pid, default: []].append(WindowMoveItem(
                wid: wid,
                pid: pid,
                targetOrigin: targetFrame.origin,
                finalFrame: targetFrame,
                isHidden: false
            ))
        }

        // Atomic Display Update Freezing (SLSDisableUpdate / SLSReenableUpdate)
        SkyLightBridge.shared.disableUpdate()
        defer {
            SkyLightBridge.shared.reenableUpdate()
        }

        // 3. Dispatch parallel per-app window movement (exact Rift AppActor concurrency model)
        let appBatches = Array(perApp.values)
        if !appBatches.isEmpty {
            DispatchQueue.concurrentPerform(iterations: appBatches.count) { index in
                let batch = appBatches[index]
                // Within the same application, move outgoing windows offscreen before positioning incoming windows
                let sortedMoves = batch.sorted { $0.isHidden && !$1.isHidden }
                for move in sortedMoves {
                    if move.isHidden {
                        _ = WindowDetector.shared.setWindowPosition(windowID: move.wid, point: move.targetOrigin, pid: move.pid)
                    } else {
                        _ = WindowDetector.shared.setWindowFrame(windowID: move.wid, frame: move.finalFrame, pid: move.pid)
                    }
                }
            }
        }

        // 4. Clean up overlays only for windows leaving this output
        if let borderMgr = borderManager {
            for wid in outgoingIDs {
                borderMgr.hideOverlay(for: wid)
            }
        } else {
            for wid in outgoingIDs {
                hideWindow(wid: wid)
            }
        }

        // 5. Synchronously update the focused bar and monitor observers.
        if isFocusedMonitor {
            onWorkspaceChange?(number)
        }
        onWorkspaceIDChange?(targetWorkspaceID)
        onMonitorWorkspaceChange?(displayID, number)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacWorkspaceDidChange"),
            object: self,
            userInfo: [
                "workspace": number,
                "oldWorkspace": oldWorkspace,
                "displayID": displayID,
                "workspaceID": targetWorkspaceID
            ]
        )

        // 6. Focus only when the switched output owns focus already.
        if isFocusedMonitor, let wid = targetFocusWid {
            focusWindow(wid: wid)
        }

        // 7. Trigger workspace switch animation if enabled
        if AnimationEngine.shared.config.animationsEnabled {
            AnimationEngine.shared.animateWorkspaceSwitch(
                oldWorkspace: oldWorkspace,
                newWorkspace: number,
                outgoingWindowIDs: outgoingIDs,
                incomingWindowIDs: incomingIDs,
                screenWidth: effectiveBounds.width
            )
        }
    }

    /// Compatibility wrapper: switch the focused monitor.
    public func switchToWorkspace(
        number: Int,
        in bounds: CGRect,
        dwindle: DwindleEngine? = nil,
        master: MasterEngine? = nil,
        borderManager: BorderManager? = nil
    ) {
        switchToWorkspace(
            number: number,
            on: focusedMonitorID,
            in: bounds,
            dwindle: dwindle,
            master: master,
            borderManager: borderManager
        )
    }

    /// Convenience overload using configured dependencies.
    public func switchToWorkspace(_ number: Int) {
        switchToWorkspace(
            number: number,
            on: focusedMonitorID,
            in: tilingBounds(for: focusedMonitorID),
            borderManager: borderManager
        )
    }

    /// Computes default tiling bounds for the focused monitor.
    public func defaultTilingBounds() -> CGRect {
        tilingBounds(for: focusedMonitorID)
    }

    /// Switches back to the previously active workspace (1..9).
    public func switchToLastWorkspace(
        in bounds: CGRect,
        dwindle: DwindleEngine,
        borderManager: BorderManager
    ) {
        switchToWorkspace(
            number: previousWorkspace(on: focusedMonitorID),
            on: focusedMonitorID,
            in: bounds,
            dwindle: dwindle,
            borderManager: borderManager
        )
    }

    /// Convenience overload using configured dependencies to switch to the last workspace.
    public func switchToLastWorkspace() {
        switchToWorkspace(number: previousWorkspace(on: focusedMonitorID), on: focusedMonitorID)
    }
}
