import Cocoa
import ApplicationServices
import Darwin

extension CompositorDaemon {
    func hitTestDraggableWindow(at cgPoint: CGPoint) -> (windowID: CGWindowID, frame: CGRect)? {
        // 1. Check active tiled windows across all displays first (zero IPC).
        for (wid, frame) in workspaceManager.currentFramesAll() {
            if !isBarWindow(wid) && frame.contains(cgPoint) {
                return (wid, frame)
            }
        }
        // 2. Fallback to eligible windows (covers floating windows).
        if let displayID = workspaceManager.displayID(containing: cgPoint) {
            let eligible = Self.getEligibleUserWindows(in: workspaceManager.fullscreenBounds(for: displayID))
            if let hit = eligible.first(where: { !isBarWindow($0.windowID) && $0.bounds.contains(cgPoint) }) {
                return (hit.windowID, hit.bounds)
            }
        }
        return nil
    }

    func beginModifierDrag(cgPoint: CGPoint, appKitPoint: CGPoint) {
        guard let hit = hitTestDraggableWindow(at: cgPoint) else {
            modifierDragWid = nil
            return
        }
        let wid = hit.windowID
        guard !keyManager.isFullscreen(windowID: wid),
              !stateStore.isFullscreen(wid) else {
            return
        }
        let pid = workspaceManager.getPID(for: wid)
        let startFrame = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) ?? hit.frame
        modifierDragWid = wid
        AnimationEngine.shared.cancelAnimation(for: wid)
        effectsManager.hideOverlay(for: wid)
        SkyLightBridge.shared.orderWindow(windowID: wid, op: .orderAbove, relativeTo: 0)
        // The click is swallowed by the event tap, so request focus explicitly.
        workspaceManager.focusWindow(wid: wid)
        smoothDragController.begin(
            windowID: wid,
            pid: pid,
            startCGPoint: cgPoint,
            startFrame: startFrame,
            useGPUTransform: HyprServerBridge.shared.isAvailable,
            dragAlpha: 0.88,
            restoredAlpha: Float(config.windowOpacity)
        )
    }

    func endModifierDrag(cgPoint: CGPoint, appKitPoint: CGPoint) {
        let completed = smoothDragController.end(finalCGPoint: cgPoint)
        guard let wid = completed?.windowID ?? modifierDragWid else {
            modifierDragWid = nil
            return
        }
        modifierDragWid = nil

        let pid = completed?.pid ?? workspaceManager.getPID(for: wid)
        let droppedFrame = completed?.droppedFrame
            ?? WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid)
        let isFloating = keyManager.isFloating(windowID: wid) || stateStore.isFloating(wid)

        SkyLightBridge.shared.disableUpdate()
        defer { SkyLightBridge.shared.reenableUpdate() }

        if let completed, completed.usedGPUTransform {
            if isFloating {
                _ = WindowDetector.shared.setWindowPosition(
                    windowID: wid,
                    point: completed.droppedFrame.origin,
                    pid: pid
                )
            }
            smoothDragController.resetVisualState(
                windowID: wid,
                restoredAlpha: completed.restoredAlpha
            )
        }

        _ = workspaceManager.completeWindowDrag(
            windowID: wid,
            dropAppKitPoint: appKitPoint,
            dropCGPoint: cgPoint,
            currentFrame: droppedFrame
        )
        barRegistry.updateAllWorkspaceIndicators()
        updateFocusAndBorders(forceUpdate: true)
    }

    /// Only treat a left-button drag as a window move when the window frame
    /// actually changed; in-window drags (e.g. dragging a screenshot or file
    /// into another app) leave the source window frame stationary.
    nonisolated static func shouldCompleteWindowDrag(
        startFrame: CGRect?,
        currentFrame: CGRect?,
        tolerance: CGFloat = 2.0
    ) -> Bool {
        guard let startFrame, let currentFrame else { return false }
        return abs(currentFrame.origin.x - startFrame.origin.x) > tolerance ||
            abs(currentFrame.origin.y - startFrame.origin.y) > tolerance ||
            abs(currentFrame.width - startFrame.width) > tolerance ||
            abs(currentFrame.height - startFrame.height) > tolerance
    }
}
