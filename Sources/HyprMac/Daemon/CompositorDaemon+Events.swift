import Cocoa
import ApplicationServices
import Darwin

extension CompositorDaemon {
    func setupWorkspaceAndSpaceObservers() {
        // Auto-switch workspace on external application activation (Dock, Cmd+Tab, Finder)
        activationObserverHolder.token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            let activatedApp = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedPid = activatedApp?.processIdentifier
            let bundleId = activatedApp?.bundleIdentifier
            let localizedName = activatedApp?.localizedName
            MainActor.assumeIsolated {
                self?.handleApplicationActivated(pid: activatedPid, bundleId: bundleId, localizedName: localizedName)
            }
        }

        activationObserverHolder.activeSpaceToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                if SessionManager.shared.getCurrentMode() == .hyprMac {
                    _ = SkyLightBridge.shared.setMenuBarSuppressed(true)
                }
                self?.syncBarFullscreenState()
            }
        }

        activationObserverHolder.wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // CGEvent taps are frequently disabled across sleep, and AX
                // observers can go stale after the process list changes.
                _ = self.keyManager.restartTap()
                AXProcessObserverPool.shared.stop()
                AXProcessObserverPool.shared.start()
                self.reconcileWindows(forceRetile: false)
            }
        }
    }

    private func handleApplicationActivated(pid activatedPid: pid_t?, bundleId: String?, localizedName: String?) {
        guard let pid = activatedPid, pid > 0, pid != getpid() else { return }

        if SessionManager.shared.getCurrentMode() == .hyprMac {
            _ = SkyLightBridge.shared.setMenuBarSuppressed(true)
        }

        // When Finder activates (e.g. clicking the empty desktop), ensure menubar suppression is active asynchronously without blocking the main thread
        if bundleId == "com.apple.finder" && SessionManager.shared.getCurrentMode() == .hyprMac {
            if !KeybindManager.shared.isMenuBarSuppressed {
                let barWid = UInt32(self.focusedBar?.windowNumber ?? 0)
                DispatchQueue.global(qos: .utility).async {
                    _ = try? HyprServerBridge.shared.setMenuBarSuppression(suppress: true, exemptWid: barWid)
                }
            }
        }

        // Finder Desktop filter: if Finder activated because the desktop was clicked or windows were hidden,
        // check if there is an actual standard window focused. If not, it is the desktop background,
        // so we do NOT auto-switch workspaces.
        if bundleId == "com.apple.finder" {
            let focused = WindowDetector.shared.fastFocusedWindow() ?? WindowDetector.shared.getFocusedWindow()
            if focused == nil || !WindowDetector.shared.isStandardWindow(windowID: focused?.windowID ?? 0, pid: pid) {
                return
            }
        }
        AXProcessObserverPool.shared.observeApplication(pid: pid)
        let rawFocused = WindowDetector.shared.fastFocusedWindow() ?? WindowDetector.shared.getFocusedWindow()
        if let rawFocused = rawFocused,
           let rawDisplayID = workspaceManager.displayID(forWindowFrame: rawFocused.bounds),
           workspaceManager.isSwitchInProgress(on: rawDisplayID) {
            return
        }

        // 1. Check if the activated application's focused window is minimized and needs unminimizing
        if let f = rawFocused, f.processID == pid {
            let wid = f.windowID
            if WindowDetector.shared.minimizedState(windowID: wid, pid: pid) == .minimized {
                _ = WindowDetector.shared.setWindowMinimized(windowID: wid, minimized: false, pid: pid)
                handleUnminimize(wid: wid, pid: pid)
                return
            }
        }

        // Check if any window belonging to the activated application unminimized
        for wid in workspaceManager.windowOrder where workspaceManager.getPID(for: wid) == pid {
            if workspaceManager.isMinimized(wid),
               WindowDetector.shared.minimizedState(windowID: wid, pid: pid) == .visible {
                handleUnminimize(wid: wid, pid: pid)
                return
            }
        }

        // 2. Inspect windows belonging to this activated application PID
        let appWindows = workspaceManager.windowOrder.filter { workspaceManager.getPID(for: $0) == pid }
        guard !appWindows.isEmpty else {
            reconcileWindows(
                forceRetile: false,
                on: workspaceManager.focusedMonitorID
            )
            return
        }
        let activationBounds = rawFocused?.bounds
            ?? appWindows.lazy.compactMap {
                WindowDetector.shared.getWindowBounds(
                    windowID: $0,
                    pid: self.workspaceManager.getPID(for: $0)
                )
            }.first
        if let activationBounds = activationBounds {
            workspaceManager.refreshFocusedMonitor(fromWindowFrame: activationBounds)
        }

        // If ALL windows of this application are minimized:
        // Do NOT auto-switch workspaces to an inactive workspace!
        // Instead, restore/unminimize into the currently active workspace.
        let nonMinimizedAppWindows = appWindows.filter {
            !workspaceManager.isMinimized($0) &&
            WindowDetector.shared.minimizedState(windowID: $0, pid: pid) != .minimized
        }
        if nonMinimizedAppWindows.isEmpty {
            if let minWid = appWindows.first(where: {
                workspaceManager.isMinimized($0) ||
                WindowDetector.shared.minimizedState(windowID: $0, pid: pid) == .minimized
            }) {
                _ = WindowDetector.shared.setWindowMinimized(windowID: minWid, minimized: false, pid: pid)
                handleUnminimize(wid: minWid, pid: pid)
            }
            return
        }

        // If that PID already has an active, non-parked window on activeWorkspace, do NOT switch workspaces.
        let activationDisplayID = activationBounds.flatMap {
            workspaceManager.displayID(forWindowFrame: $0)
        } ?? workspaceManager.focusedMonitorID
        if workspaceManager.isSwitchInProgress(on: activationDisplayID) {
            return
        }
        let activeWorkspaceID = workspaceManager.activeWorkspaceID(for: activationDisplayID)
        let windowsOnCurrentWS = nonMinimizedAppWindows.filter {
            workspaceManager.workspaceID(for: $0) == activeWorkspaceID
        }
        for wid in windowsOnCurrentWS {
            if let bounds = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) {
                if !HiddenWindowPlacement.isParkedOrHidden(bounds) {
                    reconcileWindows(forceRetile: false, on: activationDisplayID)
                    return
                }
            } else {
                reconcileWindows(forceRetile: false, on: activationDisplayID)
                return
            }
        }

        // Only switch if all NON-MINIMIZED windows for that activated PID belong to another workspace targetWS != activeWorkspace
        let targetWorkspaces = Set(nonMinimizedAppWindows.compactMap { workspaceManager.workspaceID(for: $0) })
        guard !targetWorkspaces.isEmpty else {
            reconcileWindows(forceRetile: false, on: activationDisplayID)
            return
        }

        if targetWorkspaces.contains(activeWorkspaceID) {
            reconcileWindows(forceRetile: false, on: activationDisplayID)
            return
        }

        guard targetWorkspaces.count == 1,
              let targetWorkspaceID = targetWorkspaces.first,
              targetWorkspaceID != activeWorkspaceID else {
            return
        }

        // Resolve target window to focus on targetWS
        let targetWid = workspaceManager.lastFocused(for: targetWorkspaceID)
            ?? nonMinimizedAppWindows.first {
                workspaceManager.workspaceID(for: $0) == targetWorkspaceID
            }
            ?? nonMinimizedAppWindows.first
        guard let wid = targetWid else { return }

        let appName = localizedName ?? WindowDetector.shared.getWindowTitle(windowID: wid, pid: pid) ?? "App"
        let title = WindowDetector.shared.getWindowTitle(windowID: wid, pid: pid) ?? ""

        handleAutoSwitchWorkspace(
            wid: wid,
            targetWorkspaceID: targetWorkspaceID,
            appName: appName,
            title: title
        )
    }

    func setupMouseMonitoring() {
        mouseState.global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleMouseEvent(event)
            }
        }
        mouseState.local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handleMouseEvent(event)
            }
            return event
        }
    }

    private func handleMouseEvent(_ event: NSEvent) {
        guard modifierDragWid == nil else { return }

        switch event.type {
        case .leftMouseDown:
            let curPt = NSEvent.mouseLocation
            let cgPoint = currentCGPointerLocation()
            if let hit = hitTestDraggableWindow(at: cgPoint),
               let candidateDisplayID = workspaceManager.displayID(forWindow: hit.windowID),
               workspaceManager.isTiled(hit.windowID, on: candidateDisplayID),
               !keyManager.isFloating(windowID: hit.windowID),
               !keyManager.isFullscreen(windowID: hit.windowID) {
                draggedWid = hit.windowID
                dragStartFrame = hit.frame
                dragStartMousePoint = curPt
                isDragging = false
                AnimationEngine.shared.cancelAnimation(for: hit.windowID)
            } else {
                draggedWid = nil
                dragStartFrame = nil
                dragStartMousePoint = nil
                isDragging = false
            }

        case .leftMouseDragged:
            if draggedWid != nil, let startPt = dragStartMousePoint, !isDragging {
                let curPt = NSEvent.mouseLocation
                if hypot(curPt.x - startPt.x, curPt.y - startPt.y) > 8.0 {
                    isDragging = true
                }
            }

        case .leftMouseUp:
            if let wid = draggedWid {
                let pid = workspaceManager.getPID(for: wid)
                if isDragging {
                    let droppedBounds = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) ?? dragStartFrame ?? .zero
                    if Self.shouldCompleteWindowDrag(startFrame: dragStartFrame, currentFrame: droppedBounds) {
                        let dropAppKitPoint = NSEvent.mouseLocation
                        let dropCGPoint = currentCGPointerLocation()
                        _ = workspaceManager.completeWindowDrag(
                            windowID: wid,
                            dropAppKitPoint: dropAppKitPoint,
                            dropCGPoint: dropCGPoint,
                            currentFrame: droppedBounds
                        )
                        barRegistry.updateAllWorkspaceIndicators()
                    }
                } else {
                    // Window clicked or shifted < 8pt. Check if shifted > 2.0pt and snap back
                    let displayID = workspaceManager.displayID(forWindow: wid)
                        ?? workspaceManager.focusedMonitorID
                    if let targetFrame = workspaceManager.currentFrames(on: displayID)[wid],
                       let currentBounds = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) {
                        let diff = max(
                            abs(currentBounds.origin.x - targetFrame.origin.x),
                            abs(currentBounds.origin.y - targetFrame.origin.y),
                            abs(currentBounds.width - targetFrame.width),
                            abs(currentBounds.height - targetFrame.height)
                        )
                        if diff > 2.0 {
                            _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: targetFrame, pid: pid)
                        }
                    }
                }
                updateFocusAndBorders(forceUpdate: false)
            }
            draggedWid = nil
            dragStartFrame = nil
            dragStartMousePoint = nil
            isDragging = false

        default:
            break
        }
    }

    func setupAccessibilityObservers() {
        let axPool = AXProcessObserverPool.shared
        axPool.onWindowResized = { [weak self] _ in
            self?.syncBarFullscreenState()
        }
        axPool.onTilingLayoutDirty = { [weak self] in
            self?.reconcileWindows(forceRetile: false)
        }
        axPool.onFocusChanged = { [weak self] pid, maybeWid in
            guard let self = self else { return }
            if let wid = maybeWid, wid > 0,
               !self.workspaceManager.isTiled(wid, on: self.displayID(for: wid)),
               !self.keyManager.isFloating(windowID: wid),
               !self.isBarWindow(wid) {
                self.reconcileWindows(forceRetile: false, on: self.displayID(for: wid))
                return
            }
            if let focused = WindowDetector.shared.getFocusedWindow(),
               !self.workspaceManager.isTiled(
                    focused.windowID,
                    on: self.displayID(for: focused.windowID)
               ),
               !self.keyManager.isFloating(windowID: focused.windowID),
               !self.isBarWindow(focused.windowID) {
                self.reconcileWindows(
                    forceRetile: false,
                    on: self.displayID(for: focused.windowID)
                )
            } else {
                self.updateFocusAndBorders(forceUpdate: false)
            }
        }
        axPool.onTitleChangedWithWindow = { [weak self] pid, maybeWid in
            guard let self else { return }
            self.handleReactiveWindowEvent(pid: pid, maybeWid: maybeWid)
            if let focused = WindowDetector.shared.getFocusedWindow() {
                self.applyWindowRules(
                    wid: focused.windowID,
                    pid: focused.processID,
                    appName: focused.appName,
                    bundleID: focused.bundleID,
                    title: focused.title,
                    bounds: focused.bounds,
                    isNewWindow: false
                )
            }
            self.updateFocusAndBorders(forceUpdate: false)
        }
        axPool.onMainWindowChanged = { [weak self] pid, maybeWid in
            self?.handleReactiveWindowEvent(pid: pid, maybeWid: maybeWid)
        }
        axPool.onWindowMiniaturized = { [weak self] pid, maybeWid in
            guard let self = self else { return }
            if let wid = maybeWid, wid > 0 {
                self.workspaceManager.setWindowMinimized(wid, minimized: true)
                let displayID = self.displayID(for: wid)
                if self.workspaceManager.isTiled(wid, on: displayID) {
                    self.workspaceManager.removeWindowFromLayoutEngine(wid, on: displayID)
                    _ = self.retileDisplay(displayID)
                    self.effectsManager.hideOverlay(for: wid)
                }
            }
            let displayID = maybeWid.map { self.displayID(for: $0) }
                ?? self.workspaceManager.focusedMonitorID
            self.reconcileWindows(forceRetile: false, on: displayID)
        }
        axPool.onWindowDeminiaturized = { [weak self] pid, maybeWid in
            guard let self = self else { return }
            if let wid = maybeWid, wid > 0 {
                self.handleUnminimize(wid: wid, pid: pid)
            } else {
                for wid in self.workspaceManager.windowOrder where self.workspaceManager.getPID(for: wid) == pid {
                    if self.workspaceManager.isMinimized(wid),
                       WindowDetector.shared.minimizedState(windowID: wid, pid: pid) == .visible {
                        self.handleUnminimize(wid: wid, pid: pid)
                        break
                    }
                }
            }
            let displayID = maybeWid.map { self.displayID(for: $0) }
                ?? self.workspaceManager.focusedMonitorID
            self.reconcileWindows(forceRetile: false, on: displayID)
        }
        axPool.start()
    }

    private func handleReactiveWindowEvent(pid: pid_t, maybeWid: CGWindowID?) {
        let axPool = AXProcessObserverPool.shared
        if let wid = maybeWid, wid > 0 {
            let displayID = displayID(for: wid)
            let isUnmanagedCandidate = !workspaceManager.isTiled(wid, on: displayID) &&
                                       !keyManager.isFloating(windowID: wid) &&
                                       !isBarWindow(wid) &&
                                       !workspaceManager.isMinimized(wid)
            if isUnmanagedCandidate || axPool.hasPendingEnrollments(for: pid) {
                axPool.schedulePendingEnrollment(pid: pid, windowIDs: [wid])
                axPool.scheduleCoalescedTilingUpdate()
            }
        } else if axPool.hasPendingEnrollments(for: pid) {
            axPool.scheduleCoalescedTilingUpdate()
        }
    }
}
