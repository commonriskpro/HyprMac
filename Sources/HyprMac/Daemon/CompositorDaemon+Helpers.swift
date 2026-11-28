import Cocoa
import ApplicationServices
import Darwin

extension CompositorDaemon {
    @MainActor
    public static func getEligibleUserWindows(
        in screenBounds: CGRect,
        excludingPIDs: Set<pid_t> = [getpid()],
        windowListSnapshot: [[String: Any]]? = nil,
        pendingWindowIDs: Set<CGWindowID> = []
    ) -> [(windowID: CGWindowID, pid: pid_t, appName: String, title: String, bounds: CGRect, bundleID: String)] {
        return WindowDetector.shared.getEligibleWindows(
            in: screenBounds,
            excludingPIDs: excludingPIDs,
            windowListSnapshot: windowListSnapshot,
            pendingWindowIDs: pendingWindowIDs
        ).map {
            ($0.windowID, $0.processID, $0.appName, $0.title, $0.bounds, $0.bundleID)
        }
    }

    func displayID(for windowID: CGWindowID) -> CGDirectDisplayID {
        workspaceManager.displayID(forWindow: windowID)
            ?? WindowDetector.shared.getWindowBounds(windowID: windowID, pid: workspaceManager.getPID(for: windowID))
                .flatMap { workspaceManager.displayID(forWindowFrame: $0) }
            ?? workspaceManager.focusedMonitorID
    }

    var focusedBar: HyprBarWindow? {
        barRegistry.focusedOrPrimaryBar
    }

    func isBarWindow(_ windowID: CGWindowID) -> Bool {
        barRegistry.isBarWindow(windowID)
    }

    func tilingBounds(for windowID: CGWindowID) -> CGRect {
        let displayID = displayID(for: windowID)
        return workspaceManager.tilingBounds(for: displayID)
    }

    func fullscreenBounds(for windowID: CGWindowID) -> CGRect {
        let displayID = displayID(for: windowID)
        return workspaceManager.fullscreenBounds(for: displayID)
    }

    func eligibleWindowsAcrossDisplays(
        excludingPIDs: Set<pid_t> = [getpid()],
        windowListSnapshot: [[String: Any]]? = nil,
        pendingWindowIDs: Set<CGWindowID> = []
    ) -> [(windowID: CGWindowID, pid: pid_t, appName: String, title: String, bounds: CGRect, bundleID: String)] {
        var displayIDs = workspaceManager.orderedDisplayIDs()
        if displayIDs.isEmpty {
            displayIDs = [workspaceManager.focusedMonitorID]
        }
        var seen = Set<CGWindowID>()
        var result: [(CGWindowID, pid_t, String, String, CGRect, String)] = []
        for displayID in displayIDs {
            let windows = Self.getEligibleUserWindows(
                in: workspaceManager.tilingBounds(for: displayID),
                excludingPIDs: excludingPIDs,
                windowListSnapshot: windowListSnapshot,
                pendingWindowIDs: pendingWindowIDs
            )
            for window in windows where seen.insert(window.windowID).inserted {
                result.append(window)
            }
        }
        return result
    }

    @MainActor
    public static func tilingBounds(
        for display: DisplayOutput,
        barBottomY: CGFloat = 37.0
    ) -> CGRect {
        let menuBarHeight = max(0.0, display.appKitFrame.maxY - display.appKitVisibleFrame.maxY)
        let topOrigin = max(menuBarHeight, barBottomY)
        return CGRect(
            x: display.frame.origin.x,
            y: display.frame.origin.y + topOrigin,
            width: display.frame.width,
            height: max(0.0, display.frame.height - topOrigin)
        )
    }

    @MainActor
    public static func fullscreenBounds(for display: DisplayOutput) -> CGRect {
        display.frame
    }

    @MainActor
    public static func computeTilingBounds(
        displayID: CGDirectDisplayID? = nil,
        bar: HyprBarWindow? = nil
    ) -> CGRect {
        let resolvedID = displayID ?? WorkspaceManager.shared.focusedMonitorID
        let display: DisplayOutput?
        if let cached = WorkspaceManager.shared.outputsByDisplayID[resolvedID] {
            display = cached
        } else {
            let displays = DisplayOutput.currentDisplays()
            display = displays.first(where: { $0.displayID == resolvedID })
                ?? (displayID == nil ? displays.first : nil)
        }
        guard let display = display else {
            return .zero
        }
        let sharedBar = HyprBarWindow.shared
        let effectiveBar = bar ?? (
            sharedBar?.displayID == display.displayID ? sharedBar : nil
        )
        let rawBarBottomY = effectiveBar?.barBottomY ?? 0.0
        let barBottomY = rawBarBottomY > 0.0 ? rawBarBottomY : 37.0
        return tilingBounds(for: display, barBottomY: barBottomY)
    }

    @MainActor
    public static func computeFullscreenBounds(
        displayID: CGDirectDisplayID? = nil,
        bar: HyprBarWindow? = nil
    ) -> CGRect {
        let resolvedID = displayID ?? WorkspaceManager.shared.focusedMonitorID
        let display: DisplayOutput?
        if let cached = WorkspaceManager.shared.outputsByDisplayID[resolvedID] {
            display = cached
        } else {
            let displays = DisplayOutput.currentDisplays()
            display = displays.first(where: { $0.displayID == resolvedID })
                ?? (displayID == nil ? displays.first : nil)
        }
        guard let display = display else {
            return .zero
        }
        return fullscreenBounds(for: display)
    }
}
