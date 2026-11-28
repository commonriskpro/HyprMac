import Cocoa
import CoreGraphics
import ApplicationServices

extension WorkspaceManager {
    public func layoutTarget(for displayID: CGDirectDisplayID) -> MonitorLayoutTarget {
        layoutTargetByMonitor[displayID] ?? (masterEngine != nil ? .master : .dwindle)
    }

    public func hasLayoutTarget(for displayID: CGDirectDisplayID) -> Bool {
        layoutTargetByMonitor[displayID] != nil
    }

    public func setLayoutTarget(_ target: MonitorLayoutTarget, on displayID: CGDirectDisplayID) {
        layoutTargetByMonitor[displayID] = target
    }

    public func registerDwindleEngine(_ engine: DwindleEngine, on displayID: CGDirectDisplayID) {
        registerDwindleEngine(engine, for: activeWorkspaceID(for: displayID))
    }

    public func registerMasterEngine(_ engine: MasterEngine, on displayID: CGDirectDisplayID) {
        registerMasterEngine(engine, for: activeWorkspaceID(for: displayID))
    }

    public func registerDwindleEngine(_ engine: DwindleEngine, for workspaceID: WorkspaceID) {
        guard workspaceID.isValid else { return }
        dwindleEnginesByWorkspace[workspaceID] = engine
    }

    public func registerMasterEngine(_ engine: MasterEngine, for workspaceID: WorkspaceID) {
        guard workspaceID.isValid else { return }
        masterEnginesByWorkspace[workspaceID] = engine
    }

    public func resolvedDwindleEngine(on displayID: CGDirectDisplayID) -> DwindleEngine? {
        resolvedDwindleEngine(for: activeWorkspaceID(for: displayID))
    }

    public func resolvedDwindleEngine(for workspaceID: WorkspaceID) -> DwindleEngine? {
        let hasRegisteredTopology = !outputsByDisplayID.isEmpty
        if hasRegisteredTopology {
            guard isDisplayRegistered(workspaceID.displayID) else { return nil }
            if let engine = dwindleEnginesByWorkspace[workspaceID] {
                return engine
            }
            let template = dwindleEnginesByWorkspace.first {
                $0.key.displayID == workspaceID.displayID
            }?.value ?? dwindleEngine
            guard let template else { return nil }
            let engine = DwindleEngine(gapsIn: template.gapsIn, gapsOut: template.gapsOut)
            engine.isFullscreen = template.isFullscreen
            dwindleEnginesByWorkspace[workspaceID] = engine
            return engine
        }
        if workspaceID.displayID == focusedMonitorID { return dwindleEngine }
        return dwindleEngine
    }

    public func resolvedMasterEngine(on displayID: CGDirectDisplayID) -> MasterEngine? {
        resolvedMasterEngine(for: activeWorkspaceID(for: displayID))
    }

    public func resolvedMasterEngine(for workspaceID: WorkspaceID) -> MasterEngine? {
        let hasRegisteredTopology = !outputsByDisplayID.isEmpty
        if hasRegisteredTopology {
            guard isDisplayRegistered(workspaceID.displayID) else { return nil }
            if let engine = masterEnginesByWorkspace[workspaceID] {
                return engine
            }
            let template = masterEnginesByWorkspace.first {
                $0.key.displayID == workspaceID.displayID
            }?.value ?? masterEngine
            guard let template else { return nil }
            let engine = MasterEngine(
                gapsIn: template.gapsIn,
                gapsOut: template.gapsOut,
                mfact: template.mfact,
                numMaster: template.numMaster,
                orientation: template.orientation,
                newOnTop: template.newOnTop
            )
            engine.isFullscreen = template.isFullscreen
            masterEnginesByWorkspace[workspaceID] = engine
            return engine
        }
        return masterEngine
    }

    /// Clears all per-display layout trees and transient state for a display that
    /// has already disappeared from the output catalog.
    @discardableResult
    public func removeDisconnectedDisplayLayoutState(
        _ displayID: CGDirectDisplayID
    ) -> Bool {
        guard !isDisplayRegistered(displayID) else { return false }
        removeDisplayLayoutState(displayID)
        return true
    }

    private func removeDisplayLayoutState(_ displayID: CGDirectDisplayID) {
        for key in Array(dwindleEnginesByWorkspace.keys) where key.displayID == displayID {
            dwindleEnginesByWorkspace.removeValue(forKey: key)
        }
        for key in Array(masterEnginesByWorkspace.keys) where key.displayID == displayID {
            masterEnginesByWorkspace.removeValue(forKey: key)
        }
        for key in Array(fullscreenFramesByWorkspace.keys) where key.displayID == displayID {
            fullscreenFramesByWorkspace.removeValue(forKey: key)
        }
        manualSwitchInProgressByMonitor.removeValue(forKey: displayID)
        lastWorkspaceSwitchTimeByMonitor.removeValue(forKey: displayID)
    }

    public func currentFrames(on displayID: CGDirectDisplayID) -> [CGWindowID: CGRect] {
        currentFrames(for: activeWorkspaceID(for: displayID))
    }

    public func currentFrames(for workspaceID: WorkspaceID) -> [CGWindowID: CGRect] {
        var frames = layoutFramesWithoutFullscreenOverrides(for: workspaceID)
        for (wid, frame) in fullscreenFramesByWorkspace[workspaceID] ?? [:] {
            frames[wid] = frame
        }
        return frames
    }

    public func layoutFramesWithoutFullscreenOverrides(
        on displayID: CGDirectDisplayID
    ) -> [CGWindowID: CGRect] {
        layoutFramesWithoutFullscreenOverrides(for: activeWorkspaceID(for: displayID))
    }

    public func layoutFramesWithoutFullscreenOverrides(
        for workspaceID: WorkspaceID
    ) -> [CGWindowID: CGRect] {
        guard isDisplayRegistered(workspaceID.displayID) || outputsByDisplayID.isEmpty else {
            return [:]
        }
        var frames: [CGWindowID: CGRect] = [:]
        switch layoutTarget(for: workspaceID.displayID) {
        case .dwindle:
            frames = resolvedDwindleEngine(for: workspaceID)?.currentFrames() ?? [:]
        case .master:
            frames = resolvedMasterEngine(for: workspaceID)?.currentFrames() ?? [:]
        }
        return frames
    }

    public func currentFramesAll() -> [CGWindowID: CGRect] {
        var result: [CGWindowID: CGRect] = [:]
        for displayID in orderedDisplayIDs() {
            result.merge(currentFrames(on: displayID)) { _, new in new }
        }
        return result
    }

    public func managedWindowIDs(on displayID: CGDirectDisplayID) -> Set<CGWindowID> {
        managedWindowIDs(for: activeWorkspaceID(for: displayID))
    }

    public func managedWindowIDs(for workspaceID: WorkspaceID) -> Set<CGWindowID> {
        switch layoutTarget(for: workspaceID.displayID) {
        case .dwindle:
            return resolvedDwindleEngine(for: workspaceID)?.managedWindowSet ?? []
        case .master:
            return resolvedMasterEngine(for: workspaceID)?.managedWindowSet ?? []
        }
    }

    public func isTiled(_ windowID: CGWindowID, on displayID: CGDirectDisplayID) -> Bool {
        guard let workspaceID = workspaceID(for: windowID),
              workspaceID.displayID == displayID else {
            return false
        }
        return isTiled(windowID, in: workspaceID)
    }

    public func isTiled(_ windowID: CGWindowID, in workspaceID: WorkspaceID) -> Bool {
        switch layoutTarget(for: workspaceID.displayID) {
        case .dwindle:
            return resolvedDwindleEngine(for: workspaceID)?.isTiled(windowID: windowID) ?? false
        case .master:
            return resolvedMasterEngine(for: workspaceID)?.managedWindowSet.contains(windowID) ?? false
        }
    }

    public func supportsDwindleSplitResize(on displayID: CGDirectDisplayID) -> Bool {
        if !outputsByDisplayID.isEmpty && !isDisplayRegistered(displayID) {
            return false
        }
        return layoutTarget(for: displayID) == .dwindle &&
            resolvedDwindleEngine(on: displayID) != nil
    }

    /// Rebuilds only the selected monitor's active layout state and applies its frames.
    @discardableResult
    public func retileMonitor(
        _ displayID: CGDirectDisplayID,
        in bounds: CGRect? = nil,
        apply: Bool = true,
        animated: Bool = true,
        newlyAddedWindows: Set<CGWindowID> = [],
        dwindle: DwindleEngine? = nil,
        master: MasterEngine? = nil
    ) -> [CGWindowID: CGRect] {
        retileWorkspace(
            activeWorkspaceID(for: displayID),
            in: bounds,
            apply: apply,
            animated: animated,
            newlyAddedWindows: newlyAddedWindows,
            dwindle: dwindle,
            master: master
        )
    }

    @discardableResult
    public func retileWorkspace(
        _ workspaceID: WorkspaceID,
        in bounds: CGRect? = nil,
        apply: Bool = true,
        animated: Bool = true,
        newlyAddedWindows: Set<CGWindowID> = [],
        dwindle: DwindleEngine? = nil,
        master: MasterEngine? = nil
    ) -> [CGWindowID: CGRect] {
        guard workspaceID.isValid else { return [:] }
        if !outputsByDisplayID.isEmpty && !isDisplayRegistered(workspaceID.displayID) {
            return [:]
        }
        let effectiveBounds = bounds ?? tilingBounds(for: workspaceID.displayID)
        guard effectiveBounds != .zero else { return [:] }
        let workspaceIDs = windows(in: workspaceID).filter { !isMinimized($0) }
        let tiledIDs = workspaceIDs.filter {
            !isPinned($0) &&
            !isInSpecialWorkspace($0) &&
            !(isFloating?($0) ?? stateStore.isFloating($0))
        }
        var frames: [CGWindowID: CGRect] = [:]
        let target = layoutTarget(for: workspaceID.displayID)
        switch target {
        case .dwindle:
            if let engine = dwindle ?? resolvedDwindleEngine(for: workspaceID) {
                frames = engine.tileWindows(windowIDs: tiledIDs, in: effectiveBounds)
            }
        case .master:
            if let engine = master ?? resolvedMasterEngine(for: workspaceID) {
                frames = engine.tileWindows(windowIDs: tiledIDs, in: effectiveBounds)
            }
        }

        var fullscreenFrames: [CGWindowID: CGRect] = [:]
        let fullscreenBounds = fullscreenBounds(for: workspaceID.displayID)
        for wid in workspaceIDs where self.isFullscreen?(wid) == true || stateStore.isFullscreen(wid) {
            frames[wid] = fullscreenBounds
            fullscreenFrames[wid] = fullscreenBounds
        }
        fullscreenFramesByWorkspace[workspaceID] = fullscreenFrames

        if apply {
            switch target {
            case .dwindle:
                (dwindle ?? resolvedDwindleEngine(for: workspaceID))?.applyToSystem(
                    windowFrames: frames,
                    newlyAddedWindows: newlyAddedWindows,
                    animated: animated,
                    bridge: SkyLightBridge.shared
                )
            case .master:
                (master ?? resolvedMasterEngine(for: workspaceID))?.applyToSystem(
                    windowFrames: frames,
                    newlyAddedWindows: newlyAddedWindows,
                    animated: animated,
                    bridge: SkyLightBridge.shared
                )
            }
        }
        return frames
    }

    /// Removes a window from only the engine associated with its workspace display.
    public func removeWindowFromLayoutEngine(
        _ windowID: CGWindowID,
        on displayID: CGDirectDisplayID
    ) {
        let keys = workspaceID(for: windowID).map { [$0] }
            ?? (1...9).compactMap { workspaceID(for: $0, on: displayID) }
        let bounds = tilingBounds(for: displayID)
        for key in keys {
            resolvedDwindleEngine(for: key)?.removeWindow(windowID: windowID, in: bounds)
            resolvedMasterEngine(for: key)?.removeWindow(windowID: windowID, in: bounds)
            fullscreenFramesByWorkspace[key]?.removeValue(forKey: windowID)
        }
    }

    public func applyCurrentFrames(
        on displayID: CGDirectDisplayID,
        animated: Bool = true
    ) {
        let frames = currentFrames(on: displayID)
        switch layoutTarget(for: displayID) {
        case .dwindle:
            resolvedDwindleEngine(on: displayID)?.applyToSystem(
                windowFrames: frames,
                animated: animated,
                bridge: SkyLightBridge.shared
            )
        case .master:
            resolvedMasterEngine(on: displayID)?.applyToSystem(
                windowFrames: frames,
                animated: animated,
                bridge: SkyLightBridge.shared
            )
        }
    }

    /// Propagates reloaded layout parameters to every instantiated workspace
    /// engine and retiles active monitors.
    public func updateLayoutConfig(
        gapsIn: CGFloat,
        gapsOut: CGFloat,
        masterMfact: CGFloat,
        masterOrientation: MasterOrientation,
        masterNewOnTop: Bool,
        retileActiveMonitors: Bool = true
    ) {
        if let defaultDwindle = dwindleEngine {
            defaultDwindle.gapsIn = gapsIn
            defaultDwindle.gapsOut = gapsOut
            defaultDwindle.invalidateCachedFrames()
        }
        for engine in dwindleEnginesByWorkspace.values {
            engine.gapsIn = gapsIn
            engine.gapsOut = gapsOut
            engine.invalidateCachedFrames()
        }

        if let defaultMaster = masterEngine {
            defaultMaster.gapsIn = gapsIn
            defaultMaster.gapsOut = gapsOut
            defaultMaster.mfact = masterMfact
            defaultMaster.orientation = masterOrientation
            defaultMaster.newOnTop = masterNewOnTop
            defaultMaster.invalidateCachedFrames()
        }
        for engine in masterEnginesByWorkspace.values {
            engine.gapsIn = gapsIn
            engine.gapsOut = gapsOut
            engine.mfact = masterMfact
            engine.orientation = masterOrientation
            engine.newOnTop = masterNewOnTop
            engine.invalidateCachedFrames()
        }

        if retileActiveMonitors {
            for displayID in orderedDisplayIDs() {
                _ = retileMonitor(displayID, apply: true, animated: false)
            }
        }
    }

    /// Returns the cached CoreGraphics display frames from the registered
    /// topology when available, falling back to `CGGetActiveDisplayList`.
    public func cachedCGScreenFrames() -> [CGRect] {
        let cached = orderedDisplayIDs().compactMap { outputsByDisplayID[$0]?.frame }
        return cached.isEmpty ? HiddenWindowPlacement.allCGScreens() : cached
    }

    /// Finds a tiled window on `displayID` whose active layout frame contains `cgPoint`.
    public func findTiledWindow(
        at cgPoint: CGPoint,
        on displayID: CGDirectDisplayID,
        excluding: CGWindowID? = nil
    ) -> CGWindowID? {
        switch layoutTarget(for: displayID) {
        case .dwindle:
            return resolvedDwindleEngine(on: displayID)?.findWindow(at: cgPoint, excluding: excluding)
        case .master:
            return resolvedMasterEngine(on: displayID)?.findWindow(at: cgPoint, excluding: excluding)
        }
    }

    /// Swaps two tiled windows in the active layout engine of `displayID`.
    @discardableResult
    public func swapWindows(
        windowA: CGWindowID,
        windowB: CGWindowID,
        on displayID: CGDirectDisplayID,
        apply: Bool = true,
        animated: Bool = true
    ) -> [CGWindowID: CGRect] {
        guard windowA != windowB else { return currentFrames(on: displayID) }
        let bounds = tilingBounds(for: displayID)
        guard bounds != .zero else { return [:] }

        switch layoutTarget(for: displayID) {
        case .dwindle:
            guard let engine = resolvedDwindleEngine(on: displayID) else { return [:] }
            let frames = engine.swapWindows(windowA: windowA, windowB: windowB, in: bounds)
            if apply {
                engine.applyToSystem(windowFrames: frames, animated: animated, bridge: SkyLightBridge.shared)
            }
            return frames
        case .master:
            guard let engine = resolvedMasterEngine(on: displayID) else { return [:] }
            let frames = engine.swapWindows(windowA: windowA, windowB: windowB, in: bounds)
            if apply {
                engine.applyToSystem(windowFrames: frames, animated: animated, bridge: SkyLightBridge.shared)
            }
            return frames
        }
    }

    /// Completes a user window drag (modifier+drag or titlebar drag) across the
    /// same monitor's tiling tree or onto another monitor.
    @discardableResult
    public func completeWindowDrag(
        windowID: CGWindowID,
        dropAppKitPoint: CGPoint,
        dropCGPoint: CGPoint,
        currentFrame: CGRect? = nil,
        setFrame: ((CGWindowID, CGRect) -> Void)? = nil
    ) -> WindowDragOutcome {
        guard windowID > 0 else { return .ignored }
        let wasFullscreen = isFullscreen?(windowID) ?? stateStore.isFullscreen(windowID)
        if wasFullscreen { return .ignored }

        let sourceDisplayID = displayID(forWindow: windowID) ?? focusedMonitorID
        let resolvedTargetDisplayID: CGDirectDisplayID
        if let pointer = pointerDisplayResolution(at: dropAppKitPoint),
           pointer.source == .pointer {
            resolvedTargetDisplayID = pointer.displayID
        } else if let cgDisplayID = displayID(containing: dropCGPoint) {
            resolvedTargetDisplayID = cgDisplayID
        } else {
            resolvedTargetDisplayID = sourceDisplayID
        }

        let wasFloating = isFloating?(windowID) ?? stateStore.isFloating(windowID)
        let applyFrame: (CGWindowID, CGRect) -> Void = setFrame ?? { wid, frame in
            let pid = self.getPID(for: wid)
            _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: frame, pid: pid)
        }

        // Cross-monitor drop: transfer to the target display's active workspace,
        // and if dropped onto a specific tiled window there, swap into its slot.
        if resolvedTargetDisplayID != sourceDisplayID {
            let targetSlotWid = wasFloating
                ? nil
                : findTiledWindow(at: dropCGPoint, on: resolvedTargetDisplayID, excluding: windowID)
            // Place the transferred window at the end of `windowOrder` so existing
            // windows on the destination monitor keep their slots and an optional
            // swap deterministically lands `windowID` into `targetSlotWid`'s slot.
            if let idx = windowOrder.firstIndex(of: windowID) {
                windowOrder.remove(at: idx)
                windowOrder.append(windowID)
            }
            let targetWorkspace = activeWorkspace(for: resolvedTargetDisplayID)
            moveWindowToWorkspace(
                windowID: windowID,
                targetWorkspace: targetWorkspace,
                follow: true,
                on: resolvedTargetDisplayID
            )
            if !wasFloating,
               let slotWid = targetSlotWid,
               isTiled(windowID, on: resolvedTargetDisplayID),
               isTiled(slotWid, on: resolvedTargetDisplayID) {
                _ = swapWindows(
                    windowA: windowID,
                    windowB: slotWid,
                    on: resolvedTargetDisplayID,
                    apply: true
                )
                return .movedToDisplay(
                    windowID: windowID,
                    from: sourceDisplayID,
                    to: resolvedTargetDisplayID,
                    swappedWith: slotWid
                )
            }
            if wasFloating, let currentFrame {
                stateStore.setStoredFrame(currentFrame, for: windowID)
                applyFrame(windowID, currentFrame)
            }
            return .movedToDisplay(
                windowID: windowID,
                from: sourceDisplayID,
                to: resolvedTargetDisplayID,
                swappedWith: nil
            )
        }

        // Same-monitor drop for floating windows: preserve the user's chosen frame.
        if wasFloating {
            if let frame = currentFrame ?? WindowDetector.shared.getWindowBounds(windowID: windowID, pid: getPID(for: windowID)) {
                stateStore.setStoredFrame(frame, for: windowID)
            }
            return .movedFloating(windowID: windowID, displayID: sourceDisplayID)
        }

        // Same-monitor drop for tiled windows: swap with target tile or snap back.
        if let otherWid = findTiledWindow(at: dropCGPoint, on: sourceDisplayID, excluding: windowID) {
            _ = swapWindows(windowA: windowID, windowB: otherWid, on: sourceDisplayID, apply: true)
            return .swapped(windowA: windowID, windowB: otherWid, displayID: sourceDisplayID)
        }

        if let targetFrame = currentFrames(on: sourceDisplayID)[windowID] {
            applyFrame(windowID, targetFrame)
        }
        return .snappedBack(windowID: windowID, displayID: sourceDisplayID)
    }
}
