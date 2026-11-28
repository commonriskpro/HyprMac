import Cocoa
import CoreGraphics
import ApplicationServices

extension WorkspaceManager {
    /// Normalizes special workspace name (e.g. "special:scratchpad" -> "scratchpad", "" -> "scratchpad").
    public nonisolated static func normalizeSpecialName(_ raw: String) -> String {
        var str = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if str.lowercased().hasPrefix("special:") {
            str = String(str.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if str.lowercased() == "special" {
            str = ""
        }
        return str.isEmpty ? "scratchpad" : str
    }

    /// Checks if a window belongs to any special workspace.
    public func isInSpecialWorkspace(_ windowID: CGWindowID) -> Bool {
        for (_, wids) in specialWorkspaces {
            if wids.contains(windowID) {
                return true
            }
        }
        return false
    }

    /// Returns the special workspace name a window belongs to, if any.
    public func specialWorkspaceName(for windowID: CGWindowID) -> String? {
        for (name, wids) in specialWorkspaces {
            if wids.contains(windowID) {
                return name
            }
        }
        return nil
    }

    /// Returns all window IDs assigned to the given special workspace in insertion order.
    public func specialWindows(for name: String) -> [CGWindowID] {
        let normName = Self.normalizeSpecialName(name)
        guard let wids = specialWorkspaces[normName] else { return [] }
        return windowOrder.filter { wids.contains($0) }
    }

    /// Moves a window to a special workspace / scratchpad.
    public func moveWindowToSpecialWorkspace(
        _ windowID: CGWindowID,
        name: String = "scratchpad",
        silent: Bool = false,
        screenBounds: CGRect = .zero,
        otherScreens: [CGRect] = [],
        getFrame: (CGWindowID) -> CGRect? = { WindowDetector.shared.getWindowBounds(windowID: $0) },
        setFrame: (CGWindowID, CGRect) -> Void = { WindowDetector.shared.setWindowFrame(windowID: $0, frame: $1) }
    ) {
        guard windowID > 0 else { return }
        let normName = Self.normalizeSpecialName(name)

        // 1. Remove from numbered workspaces 1...9
        stateStore.setWorkspaceID(nil, for: windowID)

        // 2. Remove from any other special workspace
        for (k, _) in specialWorkspaces {
            specialWorkspaces[k]?.remove(windowID)
            if specialWorkspaces[k]?.isEmpty == true {
                specialWorkspaces.removeValue(forKey: k)
            }
        }

        // 3. Add to target special workspace
        specialWorkspaces[normName, default: []].insert(windowID)
        if !windowOrder.contains(windowID) {
            windowOrder.append(windowID)
        }

        // Mark as floating
        stateStore.setFloating(windowID, floating: true)

        let allScreens = otherScreens.isEmpty ? HiddenWindowPlacement.allCGScreens() : otherScreens
        let effectiveScreen: CGRect
        if screenBounds != .zero {
            effectiveScreen = screenBounds
        } else if let provider = boundsProvider, provider() != .zero {
            effectiveScreen = provider()
        } else {
            effectiveScreen = tilingBounds(for: focusedMonitorID)
        }

        let w = effectiveScreen.width * 0.75
        let h = effectiveScreen.height * 0.75
        let cx = effectiveScreen.origin.x + (effectiveScreen.width - w) / 2.0
        let cy = effectiveScreen.origin.y + (effectiveScreen.height - h) / 2.0
        let defaultCenteredFrame = CGRect(x: cx, y: cy, width: w, height: h)

        let cur = getFrame(windowID) ?? stateStore.getStoredFrame(windowID) ?? savedSpecialFrames[windowID]
        if let current = cur, !HiddenWindowPlacement.isParkedOrHidden(current, screens: [effectiveScreen] + allScreens) {
            savedSpecialFrames[windowID] = current
        } else if savedSpecialFrames[windowID] == nil {
            savedSpecialFrames[windowID] = defaultCenteredFrame
        }

        let isOpen = activeSpecialWorkspaces.contains(normName)
        let baseFrame = savedSpecialFrames[windowID] ?? defaultCenteredFrame

        if silent || !isOpen {
            let hiddenRect = HiddenWindowPlacement.calculate(
                screen: effectiveScreen,
                windowSize: baseFrame.size,
                preferredCorner: .bottomRight,
                otherScreens: allScreens.filter { $0 != effectiveScreen }
            )
            setFrame(windowID, hiddenRect)
            SkyLightBridge.shared.orderWindow(windowID: windowID, op: .orderBelow, relativeTo: 0)
        } else {
            setFrame(windowID, baseFrame)
            SkyLightBridge.shared.orderWindow(windowID: windowID, op: .orderAbove, relativeTo: 0)
            focusWindow(wid: windowID)
        }
    }

    /// Toggles the visibility of a special workspace / scratchpad.
    public func toggleSpecialWorkspace(
        name: String = "scratchpad",
        screenBounds: CGRect = .zero,
        otherScreens: [CGRect] = [],
        getFrame: (CGWindowID) -> CGRect? = { WindowDetector.shared.getWindowBounds(windowID: $0) },
        setFrame: (CGWindowID, CGRect) -> Void = { WindowDetector.shared.setWindowFrame(windowID: $0, frame: $1) }
    ) {
        let normName = Self.normalizeSpecialName(name)
        let allScreens = otherScreens.isEmpty ? HiddenWindowPlacement.allCGScreens() : otherScreens
        let effectiveScreen: CGRect
        if screenBounds != .zero {
            effectiveScreen = screenBounds
        } else if let provider = boundsProvider, provider() != .zero {
            effectiveScreen = provider()
        } else {
            effectiveScreen = tilingBounds(for: focusedMonitorID)
        }

        let targetWindows = specialWorkspaces[normName] ?? []

        if activeSpecialWorkspaces.contains(normName) {
            // Hide scratchpad windows
            activeSpecialWorkspaces.remove(normName)

            for wid in targetWindows {
                let cur = getFrame(wid)
                if let curFrame = cur, !HiddenWindowPlacement.isParkedOrHidden(curFrame, screens: [effectiveScreen] + allScreens) {
                    savedSpecialFrames[wid] = curFrame
                }
                let baseFrame = savedSpecialFrames[wid] ?? cur ?? CGRect(x: effectiveScreen.midX - 300, y: effectiveScreen.midY - 200, width: 600, height: 400)
                let hiddenRect = HiddenWindowPlacement.calculate(
                    screen: effectiveScreen,
                    windowSize: baseFrame.size,
                    preferredCorner: .bottomRight,
                    otherScreens: allScreens.filter { $0 != effectiveScreen }
                )
                setFrame(wid, hiddenRect)
                SkyLightBridge.shared.orderWindow(windowID: wid, op: .orderBelow, relativeTo: 0)
            }
        } else {
            // Show scratchpad windows
            activeSpecialWorkspaces.insert(normName)

            let w = effectiveScreen.width * 0.75
            let h = effectiveScreen.height * 0.75
            let cx = effectiveScreen.origin.x + (effectiveScreen.width - w) / 2.0
            let cy = effectiveScreen.origin.y + (effectiveScreen.height - h) / 2.0
            let defaultCentered = CGRect(x: cx, y: cy, width: w, height: h)

            for wid in targetWindows {
                let restoreFrame = savedSpecialFrames[wid] ?? defaultCentered
                savedSpecialFrames[wid] = restoreFrame
                setFrame(wid, restoreFrame)
                SkyLightBridge.shared.orderWindow(windowID: wid, op: .orderAbove, relativeTo: 0)
                focusWindow(wid: wid)

                if AnimationEngine.shared.config.animationsEnabled {
                    AnimationEngine.shared.animateIn(windowID: wid, targetFrame: restoreFrame)
                }
            }
        }
    }
}
