import Cocoa
import CoreGraphics
import ApplicationServices

extension WorkspaceManager {
    public func hasNoBorder(_ wid: CGWindowID) -> Bool {
        stateStore.hasNoBorder(wid)
    }

    public func setNoBorder(_ wid: CGWindowID, noBorder: Bool) {
        stateStore.setNoBorder(wid, noBorder: noBorder)
    }

    public func opacityOverride(for wid: CGWindowID) -> (active: Double, inactive: Double)? {
        stateStore.opacityOverride(for: wid)
    }

    public func setOpacityOverride(_ override: (active: Double, inactive: Double)?, for wid: CGWindowID) {
        stateStore.setOpacityOverride(override, for: wid)
    }

    public func isRuleEvaluated(_ wid: CGWindowID) -> Bool {
        stateStore.isRuleEvaluated(wid)
    }

    public func setRuleEvaluated(_ wid: CGWindowID, evaluated: Bool) {
        stateStore.setRuleEvaluated(wid, evaluated: evaluated)
    }

    // MARK: - Window Assignment & Lifecycle

    /// Looks up or caches the owning PID for a window ID.
    public func getPID(for wid: CGWindowID) -> pid_t? {
        if let cached = windowPIDs[wid] {
            return cached
        }
        if let pid = WindowDetector.shared.getPID(for: wid) {
            windowPIDs[wid] = pid
            return pid
        }
        return nil
    }

    /// Auto-assigns the window to the currently active workspace if not yet assigned.
    /// Records the owning PID for Accessibility control.
    /// Returns the workspace number the window belongs to.
    @discardableResult
    public func assignWindowIfNeeded(wid: CGWindowID, pid: pid_t? = nil) -> Int {
        assignWindowIfNeeded(wid: wid, pid: pid, on: focusedMonitorID)
    }

    /// Assigns a newly discovered window to the active workspace on its display.
    @discardableResult
    public func assignWindowIfNeeded(
        wid: CGWindowID,
        pid: pid_t? = nil,
        on displayID: CGDirectDisplayID
    ) -> Int {
        let workspaceID = activeWorkspaceID(for: displayID)
        guard wid > 0 else { return workspaceID.number }
        if let p = pid ?? getPID(for: wid) {
            windowPIDs[wid] = p
        }
        if let existing = stateStore.workspaceID(for: wid) {
            return existing.number
        }
        stateStore.setWorkspaceID(workspaceID, for: wid)
        if !windowOrder.contains(wid) {
            windowOrder.append(wid)
        }
        return workspaceID.number
    }

    /// Legacy convenience for topologies where no monitor ambiguity is possible.
    /// With multiple registered displays this intentionally does nothing.
    @available(*, deprecated, message: "Specify the target display or WorkspaceID")
    public func assignWindow(wid: CGWindowID, to workspace: Int, pid: pid_t? = nil) {
        let registeredDisplays = Array(outputsByDisplayID.keys)
        guard registeredDisplays.count <= 1 else { return }
        let displayID = registeredDisplays.first ?? focusedMonitorID
        assignWindow(wid: wid, to: workspace, on: displayID, pid: pid)
    }

    /// Explicit legacy entry point for callers that intentionally target the
    /// currently focused display.
    public func assignWindowOnFocusedMonitor(
        wid: CGWindowID,
        to workspace: Int,
        pid: pid_t? = nil
    ) {
        assignWindow(
            wid: wid,
            to: workspace,
            on: focusedMonitorID,
            pid: pid
        )
    }

    /// Explicitly assigns a window to a monitor-local workspace (1..9).
    public func assignWindow(
        wid: CGWindowID,
        to workspace: Int,
        on displayID: CGDirectDisplayID,
        pid: pid_t? = nil
    ) {
        guard wid > 0, workspace >= 1 && workspace <= 9 else { return }
        assignWindow(
            wid: wid,
            to: WorkspaceID(displayID: displayID, number: workspace),
            pid: pid
        )
    }

    public func assignWindow(
        wid: CGWindowID,
        to workspaceID: WorkspaceID,
        pid: pid_t? = nil
    ) {
        guard wid > 0, workspaceID.isValid else { return }
        if let p = pid ?? getPID(for: wid) {
            windowPIDs[wid] = p
        }
        for (k, _) in specialWorkspaces {
            specialWorkspaces[k]?.remove(wid)
            if specialWorkspaces[k]?.isEmpty == true {
                specialWorkspaces.removeValue(forKey: k)
            }
        }
        stateStore.setWorkspaceID(workspaceID, for: wid)
        if !windowOrder.contains(wid) {
            windowOrder.append(wid)
        }
    }

    /// Removes a window completely from tracking when it is closed or destroyed.
    public func removeWindow(wid: CGWindowID) {
        stateStore.removeWindow(wid)
        windowPIDs.removeValue(forKey: wid)
        windowOrder.removeAll(where: { $0 == wid })
        for (k, _) in specialWorkspaces {
            specialWorkspaces[k]?.remove(wid)
            if specialWorkspaces[k]?.isEmpty == true {
                specialWorkspaces.removeValue(forKey: k)
            }
        }
        savedSpecialFrames.removeValue(forKey: wid)
        for (ws, focusedWid) in lastFocusedPerWorkspace where focusedWid == wid {
            lastFocusedPerWorkspace.removeValue(forKey: ws)
        }
        WindowDetector.shared.invalidateWindow(windowID: wid)
    }

    /// Clears all tracking state and resets the active workspace to 1.
    public func reset() {
        activeWorkspace = 1
        previousWorkspace = 1
        manualSwitchInProgress = false
        lastWorkspaceSwitchTime = 0
        stateStore.reset()
        workspaceMonitorBindings.removeAll()
        activeWorkspaceByMonitor.removeAll()
        previousWorkspaceByMonitor.removeAll()
        outputsByDisplayID.removeAll()
        displayOrder.removeAll()
        tilingBoundsByMonitor.removeAll()
        fullscreenBoundsByMonitor.removeAll()
        layoutTargetByMonitor.removeAll()
        dwindleEnginesByWorkspace.removeAll()
        masterEnginesByWorkspace.removeAll()
        fullscreenFramesByWorkspace.removeAll()
        detachedWorkspaceByMonitor.removeAll()
        detachedPreviousWorkspaceByMonitor.removeAll()
        detachedLayoutTargetByMonitor.removeAll()
        manualSwitchInProgressByMonitor.removeAll()
        lastWorkspaceSwitchTimeByMonitor.removeAll()
        focusedMonitorID = CGMainDisplayID()
        specialWorkspaces.removeAll()
        activeSpecialWorkspaces.removeAll()
        savedSpecialFrames.removeAll()
        lastFocusedPerWorkspace.removeAll()
        windowPIDs.removeAll()
        windowOrder.removeAll()
        isFloating = nil
        isFullscreen = nil
        WindowDetector.shared.clearCache()
        pointerTopology.update(outputs: [])
    }

    // MARK: - Window Queries

    /// Legacy query. Returns workspaces with this number on the focused monitor.
    /// It must not be used to resolve a cross-monitor workspace target.
    public func windows(for workspace: Int) -> [CGWindowID] {
        windows(in: WorkspaceID(displayID: focusedMonitorID, number: workspace))
    }

    public func windows(for workspace: Int, on displayID: CGDirectDisplayID) -> [CGWindowID] {
        windows(in: WorkspaceID(displayID: displayID, number: workspace))
    }

    public func windows(in workspaceID: WorkspaceID) -> [CGWindowID] {
        guard workspaceID.isValid else { return [] }
        return windowOrder.filter { stateStore.workspaceID(for: $0) == workspaceID }
    }

    /// Returns all window IDs assigned to the currently active workspace, plus any pinned windows.
    public func activeWindowIDs() -> [CGWindowID] {
        var result: [CGWindowID] = []
        var seen = Set<CGWindowID>()
        for displayID in orderedDisplayIDs() {
            for wid in activeWindowIDs(on: displayID) where seen.insert(wid).inserted {
                result.append(wid)
            }
        }

        // Preserve compatibility before the first topology has been reconciled.
        if activeWorkspaceByMonitor.isEmpty {
            for wid in windows(in: activeWorkspaceID(for: focusedMonitorID)) where !isMinimized(wid) {
                if seen.insert(wid).inserted {
                    result.append(wid)
                }
            }
            for wid in windowOrder where isPinned(wid) && !isMinimized(wid) {
                if seen.insert(wid).inserted {
                    result.append(wid)
                }
            }
        }

        for name in activeSpecialWorkspaces {
            guard let wids = specialWorkspaces[name] else { continue }
            for wid in windowOrder where wids.contains(wid) && !isMinimized(wid) {
                if seen.insert(wid).inserted {
                    result.append(wid)
                }
            }
        }
        return result
    }

    /// Returns visible window IDs for one monitor only.
    public func activeWindowIDs(on displayID: CGDirectDisplayID) -> [CGWindowID] {
        let workspaceID = activeWorkspaceID(for: displayID)
        var result: [CGWindowID] = []
        var seen = Set<CGWindowID>()

        for wid in windows(in: workspaceID) where !isMinimized(wid) {
            if seen.insert(wid).inserted {
                result.append(wid)
            }
        }
        let monitorID = displayID
        for wid in windowOrder where isPinned(wid) && !isMinimized(wid) {
            let pinnedDisplayID = self.displayID(forWindow: wid) ?? focusedMonitorID
            if pinnedDisplayID == monitorID && seen.insert(wid).inserted {
                result.append(wid)
            }
        }
        if displayID == focusedMonitorID {
            for name in activeSpecialWorkspaces {
                guard let wids = specialWorkspaces[name] else { continue }
                for wid in windowOrder where wids.contains(wid) && !isMinimized(wid) {
                    if seen.insert(wid).inserted {
                        result.append(wid)
                    }
                }
            }
        }
        return result
    }

    /// Returns the workspace number for a specific window, if known.
    public func workspace(for wid: CGWindowID) -> Int? {
        stateStore.workspace(for: wid)
    }

    /// Updates minimized status of a window while preserving its workspace assignment.
    public func setWindowMinimized(_ wid: CGWindowID, minimized: Bool) {
        stateStore.setMinimized(wid, minimized: minimized)
    }

    /// Checks if a window is currently marked minimized.
    public func isMinimized(_ wid: CGWindowID) -> Bool {
        stateStore.isMinimized(wid)
    }

    /// Unminimizes a window and reassigns it to the currently active workspace,
    /// clearing its minimized status. Returns the active workspace.
    @discardableResult
    public func unminimizeWindow(wid: CGWindowID, pid: pid_t? = nil) -> Int {
        unminimizeWindow(wid: wid, on: focusedMonitorID, pid: pid).number
    }

    @discardableResult
    public func unminimizeWindow(
        wid: CGWindowID,
        on displayID: CGDirectDisplayID,
        pid: pid_t? = nil
    ) -> WorkspaceID {
        let workspaceID = activeWorkspaceID(for: displayID)
        assignWindow(wid: wid, to: workspaceID, pid: pid)
        setWindowMinimized(wid, minimized: false)
        return workspaceID
    }

    /// Determines the target workspace for an external or Dock activation of a window.
    /// If the window is currently minimized, returns the currently active workspace so it
    /// restores in the caller's active context. Otherwise returns the window's designated workspace,
    /// by owning process ID if the window is unassigned.
    public func targetWorkspaceForActivation(windowID wid: CGWindowID, pid: pid_t? = nil) -> Int? {
        targetWorkspaceIDForActivation(windowID: wid, pid: pid)?.number
    }

    public func targetWorkspaceIDForActivation(
        windowID wid: CGWindowID,
        pid: pid_t? = nil
    ) -> WorkspaceID? {
        if isMinimized(wid) {
            return activeWorkspaceID(for: focusedMonitorID)
        }
        if let workspaceID = workspaceID(for: wid) {
            return workspaceID
        }
        if let pid = pid ?? getPID(for: wid) {
            if let assignedWid = windowOrder.last(where: {
                windowPIDs[$0] == pid &&
                stateStore.workspaceID(for: $0) != nil &&
                !isMinimized($0)
            }) {
                return stateStore.workspaceID(for: assignedWid)
            }
        }
        return nil
    }

    /// Legacy query for the monitor currently focused.
    public func lastFocused(for workspace: Int) -> CGWindowID? {
        lastFocused(
            for: WorkspaceID(displayID: focusedMonitorID, number: workspace)
        )
    }

    public func lastFocused(for workspaceID: WorkspaceID) -> CGWindowID? {
        lastFocusedPerWorkspace[workspaceID]
    }

    /// Legacy setter for the monitor currently focused.
    public func setLastFocused(_ wid: CGWindowID?, for workspace: Int) {
        setLastFocused(
            wid,
            for: WorkspaceID(displayID: focusedMonitorID, number: workspace)
        )
    }

    public func setLastFocused(_ wid: CGWindowID?, for workspaceID: WorkspaceID) {
        guard workspaceID.isValid else { return }
        if let wid = wid {
            lastFocusedPerWorkspace[workspaceID] = wid
        } else {
            lastFocusedPerWorkspace.removeValue(forKey: workspaceID)
        }
    }

    /// Returns the stored offscreen frame for a window, if any.
    public func storedFrame(for wid: CGWindowID) -> CGRect? {
        stateStore.getStoredFrame(wid)
    }

    /// Explicitly updates the preserved frame for a window.
    public func setStoredFrame(_ frame: CGRect, for wid: CGWindowID) {
        stateStore.setStoredFrame(frame, for: wid)
    }
}
