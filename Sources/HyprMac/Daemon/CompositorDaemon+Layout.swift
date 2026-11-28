import Cocoa
import ApplicationServices
import Darwin

extension CompositorDaemon {
    func applyWindowRules(
        wid: CGWindowID,
        pid: pid_t,
        appName: String,
        bundleID: String,
        title: String,
        bounds: CGRect,
        isNewWindow: Bool
    ) {
        let ruleContext = workspaceManager.ruleContext(forWindow: wid, bounds: bounds)
        let ruleDisplayID = ruleContext.displayID
        let isFloating = keyManager.isFloating(windowID: wid) || workspaceManager.isPinned(wid)
        let currentWs = ruleContext.workspace
        let tilingBounds = self.workspaceManager.tilingBounds(for: ruleDisplayID)

        for rule in config.windowRules {
            guard rule.matches(
                bundleID: bundleID,
                appName: appName,
                title: title,
                isFloating: isFloating,
                workspace: currentWs
            ) else { continue }

            switch rule.action {
            case .float:
                keyManager.setFloating(windowID: wid, floating: true)
                _ = SkyLightBridge.shared.setWindowTags(windowID: wid, tag0: WindowTags.floating.rawValue)
                if workspaceManager.isTiled(wid, on: ruleDisplayID) {
                    workspaceManager.removeWindowFromLayoutEngine(wid, on: ruleDisplayID)
                    effectsManager.hideOverlay(for: wid)
                    _ = retileDisplay(ruleDisplayID)
                }

            case .tile:
                keyManager.setFloating(windowID: wid, floating: false)
                _ = SkyLightBridge.shared.clearWindowTags(windowID: wid, tag0: WindowTags.floating.rawValue)
                if !workspaceManager.isTiled(wid, on: ruleDisplayID) &&
                    workspaceManager.workspaceID(for: wid) == workspaceManager.activeWorkspaceID(for: ruleDisplayID) {
                    _ = retileDisplay(ruleDisplayID)
                }

            case .workspace(let num, let silent):
                if num > 0 && num <= 9 && isNewWindow {
                    let targetDisplayID = workspaceManager.targetDisplayForWorkspaceAssignment(
                        num,
                        resolvedDisplayID: ruleDisplayID
                    ) ?? ruleDisplayID
                    workspaceManager.assignWindow(
                        wid: wid,
                        to: num,
                        on: targetDisplayID,
                        pid: pid
                    )
                    if !silent && num != workspaceManager.activeWorkspace(for: targetDisplayID) {
                        workspaceManager.setFocusedMonitor(targetDisplayID)
                        workspaceManager.switchToWorkspace(number: num, on: targetDisplayID)
                        barRegistry.updateAllWorkspaceIndicators()
                    } else if silent && num != workspaceManager.activeWorkspace(for: targetDisplayID) {
                        workspaceManager.hideWindow(wid: wid)
                        effectsManager.hideOverlay(for: wid)
                    }
                }

            case .specialWorkspace(let name, let silent):
                if isNewWindow {
                    keyManager.setFloating(windowID: wid, floating: true)
                    workspaceManager.moveWindowToSpecialWorkspace(wid, name: name, silent: silent, screenBounds: tilingBounds)
                    if workspaceManager.isTiled(wid, on: ruleDisplayID) {
                        workspaceManager.removeWindowFromLayoutEngine(wid, on: ruleDisplayID)
                        effectsManager.hideOverlay(for: wid)
                        _ = retileDisplay(ruleDisplayID)
                    }
                }

            case .size(let w, let h):
                let curBounds = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) ?? bounds
                let newFrame = CGRect(x: curBounds.origin.x, y: curBounds.origin.y, width: w, height: h)
                _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: newFrame, pid: pid)
                workspaceManager.setStoredFrame(newFrame, for: wid)

            case .center:
                let curBounds = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) ?? bounds
                let displayID = ruleDisplayID
                let screen = workspaceManager.outputsByDisplayID[displayID]?.visibleFrame ?? tilingBounds
                let x = screen.origin.x + max(0, (screen.width - curBounds.width) / 2.0)
                let y = screen.origin.y + max(0, (screen.height - curBounds.height) / 2.0)
                let newFrame = CGRect(x: x, y: y, width: curBounds.width, height: curBounds.height)
                _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: newFrame, pid: pid)
                workspaceManager.setStoredFrame(newFrame, for: wid)

            case .opacity(let active, let inactive):
                let inact = inactive ?? active
                stateStore.setOpacityOverride((active: active, inactive: inact), for: wid)
                let isFocused = WindowDetector.shared.fastFocusedWindow()?.windowID == wid
                let alpha = Float(isFocused ? active : inact)
                _ = SkyLightBridge.shared.setWindowAlpha(windowID: wid, alpha: alpha)

            case .noborder:
                stateStore.setNoBorder(wid, noBorder: true)
                effectsManager.hideOverlay(for: wid)
                _ = SkyLightBridge.shared.setBorder(windowID: wid, width: 0.0, activeColor: 0, inactiveColor: 0)

            case .noshadow:
                _ = HyprServerBridge.shared.setShadow(windowId: wid, enabled: false)

            case .rounding(let r):
                _ = HyprServerBridge.shared.setCornerRadius(windowId: wid, radius: Float(r))

            case .pin:
                workspaceManager.pinWindow(wid)
                keyManager.setFloating(windowID: wid, floating: true)
            }
        }
        stateStore.setRuleEvaluated(wid, evaluated: true)
    }

    func applyDecorations(wid: CGWindowID) {
        guard wid > 0 else { return }
        guard !stateStore.isStripped(wid) else { return }
        stateStore.setStripped(wid, stripped: true)
        if config.stripDecorations {
            _ = SkyLightBridge.shared.stripTitlebar(windowID: wid)
            if let pid = workspaceManager.getPID(for: wid) {
                let app = NSRunningApplication(processIdentifier: pid)
                let name = app?.localizedName ?? ""
                let bundle = app?.bundleIdentifier ?? ""
                if !ClientDecorationLoader.shared.isIgnored(appName: name, bundleId: bundle) {
                    ClientDecorationLoader.shared.attachIfNeeded(pid: pid)
                }
            }
        }
        if config.rounding == 0 {
            _ = SkyLightBridge.shared.setCornerRadius(windowID: wid, radius: 0.0)
        }
        if config.blurEnabled {
            _ = SkyLightBridge.shared.setWindowBackgroundBlurRadius(windowID: wid, radius: config.blurRadius)
        }
    }

    func handleUnminimize(wid: CGWindowID, pid: pid_t?) {
        guard wid > 0 else { return }
        let currentBounds = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid)
            ?? workspaceManager.storedFrame(for: wid)
        let targetDisplayID = currentBounds.flatMap { workspaceManager.displayID(forWindowFrame: $0) }
            ?? workspaceManager.focusedMonitorID
        let tilingBounds = workspaceManager.tilingBounds(for: targetDisplayID)
        _ = workspaceManager.unminimizeWindow(
            wid: wid,
            on: targetDisplayID,
            pid: pid
        )
        if !keyManager.isFloating(windowID: wid) {
            _ = retileDisplay(targetDisplayID, bounds: tilingBounds)
            if !stateStore.isStripped(wid) {
                applyDecorations(wid: wid)
            }
        } else {
            let cur = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) ?? .zero
            if HiddenWindowPlacement.isParkedOrHidden(cur) || cur.width < 100 || cur.height < 100 {
                let defaultFrame = CGRect(
                    x: tilingBounds.midX - 400,
                    y: tilingBounds.midY - 300,
                    width: 800,
                    height: 600
                )
                _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: defaultFrame, pid: pid)
            }
        }
        workspaceManager.focusWindow(wid: wid)
        let f = WindowDetector.shared.getFocusedWindow()
        effectsManager.update(
            focused: f,
            managedFrames: workspaceManager.currentFramesAll(),
            config: config
        )
        if let focused = f {
            let focusedDisplayID = displayID(for: focused.windowID)
            barRegistry.updateActiveWindow(
                for: focusedDisplayID,
                content: BarWindowContent(
                    title: focused.title,
                    appName: focused.appName,
                    windowID: focused.windowID,
                    bounds: focused.bounds
                )
            )
        }
    }

    func handleAutoSwitchWorkspace(
        wid: CGWindowID,
        targetWorkspaceID: WorkspaceID,
        appName: String,
        title: String
    ) {
        guard wid > 0, targetWorkspaceID.isValid else { return }
        let targetDisplayID = targetWorkspaceID.displayID
        workspaceManager.setFocusedMonitor(targetDisplayID)
        workspaceManager.switchToWorkspace(
            number: targetWorkspaceID.number,
            on: targetDisplayID
        )
        workspaceManager.focusWindow(wid: wid)
        barRegistry.updateAllWorkspaceIndicators()
        if !title.isEmpty {
            barRegistry.updateActiveWindow(
                for: targetDisplayID,
                content: BarWindowContent(
                    title: title,
                    appName: appName,
                    windowID: wid,
                    bounds: WindowDetector.shared.getWindowBounds(
                        windowID: wid,
                        pid: workspaceManager.getPID(for: wid)
                    )
                )
            )
        }
    }

    /// Coalesces bursts of AX/space notifications into one fullscreen pass.
    func syncBarFullscreenState() {
        guard !fullscreenSyncScheduled else { return }
        fullscreenSyncScheduled = true
        let elapsed = ProcessInfo.processInfo.systemUptime - lastBarFullscreenSync
        let delay = max(0, barFullscreenSyncInterval - elapsed)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.fullscreenSyncScheduled = false
            self.lastBarFullscreenSync = ProcessInfo.processInfo.systemUptime
            self.performBarFullscreenSync()
        }
    }

    private func performBarFullscreenSync() {
        guard !barRegistry.allBars.isEmpty else { return }
        let focused = WindowDetector.shared.fastFocusedWindow()
        let focusedDisplayID = focused.flatMap {
            workspaceManager.displayID(forWindowFrame: $0.bounds)
        }
        let aliveWindowIDs = WindowDetector.shared.getAllAliveWindowIDs()
        let displayBounds = WindowDetector.shared.activeDisplayBounds()
        if SkyLightBridge.shared.trackingEntryCount > 512 {
            SkyLightBridge.shared.pruneTracking(aliveWindowIDs: aliveWindowIDs)
        }

        for displayID in workspaceManager.orderedDisplayIDs() {
            let activeWorkspaceID = workspaceManager.activeWorkspaceID(for: displayID)
            let activeWindows = workspaceManager.windowOrder.filter {
                workspaceManager.workspaceID(for: $0) == activeWorkspaceID &&
                !workspaceManager.isMinimized($0) &&
                aliveWindowIDs.contains($0)
            }

            var isActiveFullscreen = activeWindows.contains { wid in
                keyManager.isFullscreen(windowID: wid) ||
                WindowDetector.shared.isWindowNativeFullscreen(
                    windowID: wid,
                    pid: workspaceManager.getPID(for: wid),
                    displayBounds: displayBounds
                )
            }

            if !isActiveFullscreen,
               focusedDisplayID == displayID,
               let focused,
               !isBarWindow(focused.windowID) {
                isActiveFullscreen = WindowDetector.shared.isWindowNativeFullscreen(
                    windowID: focused.windowID,
                    pid: focused.processID,
                    displayBounds: displayBounds
                )
            }

            barRegistry.setFullscreenAutoHide(
                isActiveFullscreen,
                on: displayID,
                animated: true
            )
        }
    }

    func updateFocusAndBorders(forceUpdate: Bool) {
        guard !barRegistry.allBars.isEmpty else { return }
        let rawFocused = WindowDetector.shared.getFocusedWindow()
        let isBarOrBorder = rawFocused.map { isBarWindow($0.windowID) } ?? false
        let isParked = rawFocused != nil && HiddenWindowPlacement.isParkedOrHidden(rawFocused!.bounds)
        let focusedCandidate = (isBarOrBorder || isParked) ? nil : rawFocused

        let focusResolution = focusedCandidate.flatMap {
            workspaceManager.resolveFocus(
                windowID: $0.windowID,
                bounds: $0.bounds,
                pid: $0.processID
            )
        }
        if let resolution = focusResolution {
            let previousMonitorID = workspaceManager.focusedMonitorID
            _ = workspaceManager.setFocusedMonitor(resolution.displayID)
            if workspaceManager.focusedMonitorID != previousMonitorID {
                barRegistry.updateAllWorkspaceIndicators()
                syncBarFullscreenState()
            }
        }

        let focusedForEffects: FocusedWindowInfo?
        if let realFocused = focusedCandidate,
           let resolution = focusResolution,
           let tiledWindowID = resolution.tiledWindowID {
            if tiledWindowID == realFocused.windowID {
                focusedForEffects = realFocused
            } else if let bounds = WindowDetector.shared.getWindowBounds(
                windowID: tiledWindowID,
                pid: realFocused.processID
            ) {
                focusedForEffects = FocusedWindowInfo(
                    windowID: tiledWindowID,
                    processID: realFocused.processID,
                    appName: realFocused.appName,
                    title: realFocused.title,
                    bounds: bounds,
                    appkitFrame: WindowDetector.shared.convertToAppKitFrame(cgRect: bounds),
                    bundleID: realFocused.bundleID
                )
            } else {
                focusedForEffects = nil
            }
        } else {
            focusedForEffects = nil
        }

        let currentFocusedWid = focusedForEffects?.windowID ?? 0
        let currentFocusedFrame = focusedForEffects?.appkitFrame ?? .zero

        if currentFocusedWid != lastWid || currentFocusedFrame != lastFrame || forceUpdate {
            lastWid = currentFocusedWid
            lastFrame = currentFocusedFrame
            effectsManager.update(
                focused: focusedForEffects,
                managedFrames: workspaceManager.currentFramesAll(),
                config: config
            )
        }

        if let realFocused = focusedCandidate,
           let resolution = focusResolution {
            let focusedDisplayID = resolution.displayID
            if let focusedWorkspaceID = workspaceManager.workspaceID(for: realFocused.windowID) {
                workspaceManager.setLastFocused(realFocused.windowID, for: focusedWorkspaceID)
            }
            barRegistry.updateActiveWindow(
                for: focusedDisplayID,
                content: BarWindowContent(
                    title: realFocused.title,
                    appName: realFocused.appName,
                    windowID: realFocused.windowID,
                    bounds: realFocused.bounds
                )
            )
        }
        syncBarFullscreenState()
    }

    func reconcileWindows(
        forceRetile: Bool,
        on affectedDisplayID: CGDirectDisplayID? = nil
    ) {
        // AX reports every intermediate window move. Reconciling mid-gesture
        // would immediately snap the dragged window back into its tiled slot.
        if Self.shouldDeferReconciliation(
            forceRetile: forceRetile,
            activeDragWindowID: activeDragWindowID
        ) {
            return
        }

        let snapshot = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]
        let pendingEnrollments = AXProcessObserverPool.shared.pendingEnrollmentSnapshot()
        let pendingWindowIDs = Set(pendingEnrollments.map(\.windowID))

        AXProcessObserverPool.shared.isSuppressingTilingEvents = true
        defer { AXProcessObserverPool.shared.isSuppressingTilingEvents = false }

        var framesChanged = false

        // Unpark any orphaned windows alive in WindowServer that are not tracked in an inactive workspace
        let allScreens = workspaceManager.cachedCGScreenFrames()
        if let windowList = snapshot {
            for item in windowList {
                guard let wid = item[kCGWindowNumber as String] as? CGWindowID, wid > 0,
                      let pid = item[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                      let layer = item[kCGWindowLayer as String] as? Int, layer == 0,
                      let boundsDict = item[kCGWindowBounds as String] as? [String: Any],
                      let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
                if HiddenWindowPlacement.isParkedOrHidden(rect, screens: allScreens) {
                    let workspaceID = workspaceManager.workspaceID(for: wid)
                    let fallbackDisplayID = workspaceID?.displayID
                        ?? workspaceManager.displayID(forWindowFrame: rect)
                        ?? workspaceManager.focusedMonitorID
                    if let targetBounds = workspaceManager.unparkFrame(
                        forHiddenWindow: wid,
                        fallbackDisplayID: fallbackDisplayID
                    ) {
                        _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: targetBounds, pid: pid)
                    }
                }
            }
        }
        let eligibleWindows = eligibleWindowsAcrossDisplays(
            windowListSnapshot: snapshot,
            pendingWindowIDs: pendingWindowIDs
        )

        // Auto-assign any newly discovered window to active workspace with PID
        for w in eligibleWindows {
            let isNew = !stateStore.isRuleEvaluated(w.windowID)
            if isNew {
                applyWindowRules(wid: w.windowID, pid: w.pid, appName: w.appName, bundleID: w.bundleID, title: w.title, bounds: w.bounds, isNewWindow: true)
            }
            if workspaceManager.workspaceID(for: w.windowID) == nil {
                let displayID = workspaceManager.displayID(forWindowFrame: w.bounds)
                    ?? workspaceManager.focusedMonitorID
                workspaceManager.assignWindow(
                    wid: w.windowID,
                    to: workspaceManager.activeWorkspace(for: displayID),
                    on: displayID,
                    pid: w.pid
                )
            } else {
                workspaceManager.assignWindowIfNeeded(
                    wid: w.windowID,
                    pid: w.pid,
                    on: workspaceManager.displayID(forWindowFrame: w.bounds)
                        ?? workspaceManager.focusedMonitorID
                )
            }
            if !stateStore.isStripped(w.windowID) {
                applyDecorations(wid: w.windowID)
            }
        }
        let eligibleWindowIDs = Set(eligibleWindows.map(\.windowID))
        AXProcessObserverPool.shared.completePendingEnrollment(
            pendingEnrollments.filter { eligibleWindowIDs.contains($0.windowID) }
        )

        var displaysNeedingRetile = Set<CGDirectDisplayID>()
        let activeDisplaysForMinimizeCheck = affectedDisplayID.map { [$0] } ?? workspaceManager.orderedDisplayIDs()
        for displayID in activeDisplaysForMinimizeCheck {
            for wid in workspaceManager.activeWindowIDs(on: displayID) {
                let pid = workspaceManager.getPID(for: wid)
                if WindowDetector.shared.minimizedState(windowID: wid, pid: pid) == .minimized {
                    workspaceManager.setWindowMinimized(wid, minimized: true)
                    if workspaceManager.managedWindowIDs(on: displayID).contains(wid) {
                        workspaceManager.removeWindowFromLayoutEngine(wid, on: displayID)
                        effectsManager.hideOverlay(for: wid)
                        displaysNeedingRetile.insert(displayID)
                    }
                }
            }
        }

        let allAliveWindowIDs = WindowDetector.shared.getAllAliveWindowIDs(fromSnapshot: snapshot)
        WindowDetector.shared.pruneCache(aliveWindowIDs: allAliveWindowIDs)
        stateStore.prune(aliveWindowIDs: allAliveWindowIDs)
        AXProcessObserverPool.shared.prunePendingEnrollments(aliveWindowIDs: allAliveWindowIDs)

        for wid in workspaceManager.windowOrder {
            if !allAliveWindowIDs.contains(wid) {
                let displayID = workspaceManager.displayID(forWindow: wid)
                    ?? workspaceManager.focusedMonitorID
                workspaceManager.removeWindowFromLayoutEngine(wid, on: displayID)
                workspaceManager.removeWindow(wid: wid)
                effectsManager.hideOverlay(for: wid)
                WindowDetector.shared.invalidateWindow(windowID: wid)
            }
        }

        if forceRetile {
            _ = workspaceManager.convergeWindowVisibilityForCurrentTopology()
        }

        let displayIDs = affectedDisplayID.map { [$0] } ?? workspaceManager.orderedDisplayIDs()
        for displayID in displayIDs {
            if !forceRetile && workspaceManager.isSwitchInProgress(on: displayID) {
                continue
            }

            let activeIDs = workspaceManager.activeWindowIDs(on: displayID)
            let activeTiledIDs = activeIDs.filter {
                !keyManager.isFloating(windowID: $0) &&
                !workspaceManager.isPinned($0) &&
                !workspaceManager.isInSpecialWorkspace($0)
            }
            let desiredSet = Set(activeTiledIDs)
            let currentSet = workspaceManager.managedWindowIDs(on: displayID)
            let mustRetile = forceRetile
                || displaysNeedingRetile.contains(displayID)
                || desiredSet != currentSet

            if mustRetile {
                let closedWindows = currentSet.subtracting(desiredSet)
                let openedWindows = desiredSet.subtracting(currentSet)
                for wid in closedWindows {
                    effectsManager.hideOverlay(for: wid)
                    AnimationEngine.shared.cancelAnimation(for: wid)
                }
                for wid in activeTiledIDs where openedWindows.contains(wid) {
                    if !stateStore.isStripped(wid) {
                        applyDecorations(wid: wid)
                    }
                }
                _ = workspaceManager.retileMonitor(
                    displayID,
                    apply: true,
                    animated: false,
                    newlyAddedWindows: openedWindows
                )
                framesChanged = true
            }

            let isFloating: (CGWindowID) -> Bool = {
                self.activeDragWindowID == $0 ||
                self.keyManager.isFloating(windowID: $0) ||
                self.keyManager.isFullscreen(windowID: $0) ||
                self.stateStore.isFullscreen($0) ||
                WindowDetector.shared.isWindowNativeFullscreen(
                    windowID: $0,
                    pid: self.workspaceManager.getPID(for: $0)
                )
            }
            let boundsProvider: (CGWindowID) -> CGRect? = {
                WindowDetector.shared.getWindowBounds(
                    windowID: $0,
                    pid: self.workspaceManager.getPID(for: $0)
                )
            }
            let frameSetter: (CGWindowID, CGRect) -> Void = { wid, frame in
                let pid = self.workspaceManager.getPID(for: wid)
                _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: frame, pid: pid)
            }
            let snapped: [CGWindowID]
            switch workspaceManager.layoutTarget(for: displayID) {
            case .dwindle:
                snapped = dwindleEngine(for: displayID)?.reconcileFrames(
                    threshold: 2.0,
                    isFloating: isFloating,
                    boundsProvider: boundsProvider,
                    frameSetter: frameSetter
                ) ?? []
            case .master:
                snapped = masterEngine(for: displayID)?.reconcileFrames(
                    threshold: 2.0,
                    isFloating: isFloating,
                    boundsProvider: boundsProvider,
                    frameSetter: frameSetter
                ) ?? []
            }
            if !snapped.isEmpty {
                framesChanged = true
            }
        }

        updateFocusAndBorders(forceUpdate: framesChanged)
    }
}
