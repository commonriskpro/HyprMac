import Cocoa
import CoreGraphics
import ApplicationServices

extension WorkspaceManager {
    /// Moves a window to workspace N on the display under the pointer. The
    /// target is always local to that display, even if another display already
    /// has workspace N active.
    @discardableResult
    public func moveWindowToWorkspaceUsingPointer(
        windowID: CGWindowID,
        targetWorkspace: Int,
        follow: Bool,
        at appKitPoint: CGPoint,
        restoreSourceFocus: Bool = false
    ) -> CGDirectDisplayID? {
        guard windowID > 0,
              targetWorkspace >= 1 && targetWorkspace <= 9,
              let pointer = pointerDisplayResolution(at: appKitPoint),
              let targetDisplayID = targetDisplayForWorkspaceCommand(
                targetWorkspace,
                pointerResolution: pointer
              ) else {
            return nil
        }

        moveWindowToWorkspace(
            windowID: windowID,
            targetWorkspace: targetWorkspace,
            follow: follow,
            on: targetDisplayID,
            restoreSourceFocus: restoreSourceFocus
        )
        return targetDisplayID
    }

    /// Moves a window to the active workspace of the display under the pointer.
    @discardableResult
    public func moveWindowToPointerMonitor(
        windowID: CGWindowID,
        follow: Bool,
        at appKitPoint: CGPoint
    ) -> CGDirectDisplayID? {
        guard windowID > 0,
              let pointer = pointerDisplayResolution(at: appKitPoint),
              pointer.source == .pointer else {
            return nil
        }
        let targetWorkspace = activeWorkspace(for: pointer.displayID)
        moveWindowToWorkspace(
            windowID: windowID,
            targetWorkspace: targetWorkspace,
            follow: follow,
            on: pointer.displayID
        )
        return pointer.displayID
    }

    /// Moves a window to the target workspace (1..9), optionally following focus.
    public func moveWindowToWorkspace(
        windowID: CGWindowID,
        targetWorkspace: Int,
        follow: Bool,
        in bounds: CGRect? = nil,
        dwindle: DwindleEngine? = nil,
        master: MasterEngine? = nil,
        borderManager: BorderManager? = nil,
        on targetDisplayID: CGDirectDisplayID? = nil,
        restoreSourceFocus: Bool = false
    ) {
        guard windowID > 0, targetWorkspace >= 1 && targetWorkspace <= 9 else { return }

        let sourceDisplayID = displayID(forWindow: windowID) ?? focusedMonitorID
        let targetDisplay = targetDisplayID
            ?? sourceDisplayID
        let hasRegisteredTopology = !outputsByDisplayID.isEmpty
        if hasRegisteredTopology &&
            (!isDisplayRegistered(sourceDisplayID) || !isDisplayRegistered(targetDisplay)) {
            return
        }
        let sourceActiveWorkspace = activeWorkspace(for: sourceDisplayID)
        let sourceWorkspaceID = WorkspaceID(
            displayID: sourceDisplayID,
            number: sourceActiveWorkspace
        )
        let targetWorkspaceID = WorkspaceID(
            displayID: targetDisplay,
            number: targetWorkspace
        )
        let oldWorkspaceID = stateStore.workspaceID(for: windowID)
            ?? sourceWorkspaceID
        let wasFloating = isFloating?(windowID) ?? stateStore.isFloating(windowID)
        let wasFullscreen = isFullscreen?(windowID) ?? stateStore.isFullscreen(windowID)
        for (k, _) in specialWorkspaces {
            specialWorkspaces[k]?.remove(windowID)
            if specialWorkspaces[k]?.isEmpty == true {
                specialWorkspaces.removeValue(forKey: k)
            }
        }
        stateStore.setWorkspaceID(targetWorkspaceID, for: windowID)
        if !windowOrder.contains(windowID) {
            windowOrder.append(windowID)
        }

        onMoveToWorkspace?(windowID, targetWorkspace)
        onMoveToWorkspaceID?(windowID, targetWorkspaceID)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacMoveToWorkspace"),
            object: self,
            userInfo: [
                "windowID": windowID,
                "workspace": targetWorkspace,
                "oldWorkspace": oldWorkspaceID.number,
                "displayID": targetDisplay,
                "workspaceID": targetWorkspaceID
            ]
        )

        let bMgr = borderManager ?? self.borderManager
        let targetIsActive = targetWorkspaceID == activeWorkspaceID(for: targetDisplay)
        let targetWillBeVisible = targetIsActive || follow
        let sourceBounds = bounds ?? tilingBounds(for: sourceDisplayID)
        let resolvedTargetBounds = tilingBounds(for: targetDisplay)
        let targetBounds = resolvedTargetBounds == .zero
            ? (sourceBounds == .zero ? tilingBounds(for: targetDisplay) : sourceBounds)
            : resolvedTargetBounds

        if oldWorkspaceID != targetWorkspaceID {
            _ = retileMonitor(
                sourceDisplayID,
                in: sourceBounds,
                dwindle: dwindle,
                master: master
            )
        }

        if targetWillBeVisible {
            let currentFrame = stateStore.getStoredFrame(windowID)
                ?? WindowDetector.shared.getWindowBounds(windowID: windowID, pid: getPID(for: windowID))
            if wasFullscreen {
                let fullFrame = fullscreenBounds(for: targetDisplay)
                if targetIsActive {
                    _ = retileMonitor(
                        targetDisplay,
                        in: targetBounds,
                        dwindle: dwindle,
                        master: master
                    )
                }
                let restoreFrame = fullscreenRestoreFrame(
                    for: windowID,
                    wasFloating: wasFloating,
                    sourceDisplayID: sourceDisplayID,
                    targetDisplayID: targetDisplay,
                    targetWorkspaceID: targetWorkspaceID
                )
                stateStore.setFullscreen(
                    windowID,
                    fullscreen: true,
                    restoreFrame: restoreFrame
                )
                stateStore.setStoredFrame(restoreFrame, for: windowID)
                fullscreenFramesByWorkspace[targetWorkspaceID, default: [:]][windowID] = fullFrame
                _ = WindowDetector.shared.setWindowFrame(windowID: windowID, frame: fullFrame)
            } else if wasFloating {
                let floatingFrame = transferredFloatingFrame(
                    currentFrame,
                    from: sourceDisplayID,
                    to: targetDisplay
                )
                stateStore.setStoredFrame(floatingFrame, for: windowID)
                fullscreenFramesByWorkspace[targetWorkspaceID]?.removeValue(forKey: windowID)
                _ = WindowDetector.shared.setWindowFrame(windowID: windowID, frame: floatingFrame)
                SkyLightBridge.shared.orderWindow(windowID: windowID, op: .orderAbove, relativeTo: 0)
            } else {
                fullscreenFramesByWorkspace[targetWorkspaceID]?.removeValue(forKey: windowID)
                if targetIsActive {
                    _ = retileMonitor(
                        targetDisplay,
                        in: targetBounds,
                        dwindle: dwindle,
                        master: master
                    )
                }
                if let frame = currentFrames(on: targetDisplay)[windowID], targetIsActive {
                    stateStore.setStoredFrame(frame, for: windowID)
                }
            }
        } else if targetWorkspaceID != sourceWorkspaceID {
            hideWindow(wid: windowID)
            bMgr?.hideOverlay(for: windowID)
        }

        lastFocusedPerWorkspace[targetWorkspaceID] = windowID

        if follow && !targetIsActive {
            setFocusedMonitor(targetDisplay)
            switchToWorkspace(
                number: targetWorkspace,
                on: targetDisplay,
                in: targetBounds,
                dwindle: dwindle,
                master: master,
                borderManager: bMgr
            )
            if wasFullscreen {
                let fullFrame = fullscreenBounds(for: targetDisplay)
                let restoreFrame = fullscreenRestoreFrame(
                    for: windowID,
                    wasFloating: wasFloating,
                    sourceDisplayID: sourceDisplayID,
                    targetDisplayID: targetDisplay,
                    targetWorkspaceID: targetWorkspaceID
                )
                stateStore.setFullscreen(
                    windowID,
                    fullscreen: true,
                    restoreFrame: restoreFrame
                )
                stateStore.setStoredFrame(restoreFrame, for: windowID)
                fullscreenFramesByWorkspace[targetWorkspaceID, default: [:]][windowID] = fullFrame
                _ = WindowDetector.shared.setWindowFrame(windowID: windowID, frame: fullFrame)
            } else if wasFloating {
                let floatingFrame = transferredFloatingFrame(
                    stateStore.getStoredFrame(windowID),
                    from: sourceDisplayID,
                    to: targetDisplay
                )
                stateStore.setStoredFrame(floatingFrame, for: windowID)
                _ = WindowDetector.shared.setWindowFrame(windowID: windowID, frame: floatingFrame)
            }
        }

        if follow {
            setFocusedMonitor(targetDisplay)
            focusWindow(wid: windowID)
        } else if restoreSourceFocus ||
                    lastFocusedPerWorkspace[sourceWorkspaceID] == windowID {
            lastFocusedPerWorkspace[sourceWorkspaceID] = activeWindowIDs(on: sourceDisplayID).first
            if let newFocus = lastFocusedPerWorkspace[sourceWorkspaceID] {
                focusWindow(wid: newFocus)
            } else {
                _ = setFocusedMonitor(sourceDisplayID)
            }
        }
    }

    private func transferredFloatingFrame(
        _ currentFrame: CGRect?,
        from sourceDisplayID: CGDirectDisplayID,
        to targetDisplayID: CGDirectDisplayID
    ) -> CGRect {
        let targetBounds = tilingBounds(for: targetDisplayID)
        guard targetBounds != .zero else {
            return currentFrame ?? .zero
        }
        let requestedSize = currentFrame?.size ?? CGSize(width: 800, height: 600)
        let width = min(requestedSize.width, targetBounds.width)
        let height = min(requestedSize.height, targetBounds.height)
        if let current = currentFrame,
           sourceDisplayID == targetDisplayID,
           targetBounds.intersects(current) {
            return current
        }
        return CGRect(
            x: targetBounds.midX - width / 2.0,
            y: targetBounds.midY - height / 2.0,
            width: width,
            height: height
        )
    }

    private func fullscreenRestoreFrame(
        for windowID: CGWindowID,
        wasFloating: Bool,
        sourceDisplayID: CGDirectDisplayID,
        targetDisplayID: CGDirectDisplayID,
        targetWorkspaceID: WorkspaceID
    ) -> CGRect {
        if wasFloating {
            let current = stateStore.getFullscreenFrame(windowID)
                ?? stateStore.getStoredFrame(windowID)
                ?? WindowDetector.shared.getWindowBounds(
                    windowID: windowID,
                    pid: getPID(for: windowID)
                )
            return transferredFloatingFrame(
                current,
                from: sourceDisplayID,
                to: targetDisplayID
            )
        }
        return layoutFramesWithoutFullscreenOverrides(for: targetWorkspaceID)[windowID]
            ?? tilingBounds(for: targetDisplayID)
    }
}
