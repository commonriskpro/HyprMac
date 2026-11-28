import Cocoa
import CoreGraphics
import ApplicationServices

extension WorkspaceManager {
    public func bindWorkspace(_ workspace: Int, toDisplay displayID: CGDirectDisplayID) {
        guard workspace >= 1 && workspace <= 9 else { return }
        workspaceMonitorBindings[workspace] = displayID
    }

    public func workspaceID(
        for number: Int,
        on displayID: CGDirectDisplayID
    ) -> WorkspaceID? {
        guard number >= 1 && number <= 9 else { return nil }
        return WorkspaceID(displayID: displayID, number: number)
    }

    public func activeWorkspaceID(for displayID: CGDirectDisplayID) -> WorkspaceID {
        WorkspaceID(displayID: displayID, number: activeWorkspace(for: displayID))
    }

    public func workspaceID(for windowID: CGWindowID) -> WorkspaceID? {
        stateStore.workspaceID(for: windowID)
    }

    public func activeWorkspace(for displayID: CGDirectDisplayID) -> Int {
        if let ws = activeWorkspaceByMonitor[displayID] {
            return ws
        }
        if displayID == focusedMonitorID {
            return activeWorkspace
        }
        if let bound = workspaceMonitorBindings.first(where: { $0.value == displayID })?.key {
            return bound
        }
        return 1
    }

    public func previousWorkspace(on displayID: CGDirectDisplayID) -> Int {
        if let ws = previousWorkspaceByMonitor[displayID] {
            return ws
        }
        if displayID == focusedMonitorID {
            return previousWorkspace
        }
        return activeWorkspace(for: displayID)
    }

    public func setActiveWorkspace(_ workspace: Int, for displayID: CGDirectDisplayID) {
        guard workspace >= 1 && workspace <= 9 else { return }
        let oldWorkspace = activeWorkspaceByMonitor[displayID]
        activeWorkspaceByMonitor[displayID] = workspace
        if let oldWorkspace = oldWorkspace, oldWorkspace != workspace {
            previousWorkspaceByMonitor[displayID] = oldWorkspace
        } else if previousWorkspaceByMonitor[displayID] == nil {
            previousWorkspaceByMonitor[displayID] = workspace
        }
        if displayID == focusedMonitorID {
            activeWorkspace = workspace
            previousWorkspace = previousWorkspace(on: displayID)
        }
    }

    public func setPreviousWorkspace(_ workspace: Int, on displayID: CGDirectDisplayID) {
        guard workspace >= 1 && workspace <= 9 else { return }
        previousWorkspaceByMonitor[displayID] = workspace
        if displayID == focusedMonitorID {
            previousWorkspace = workspace
        }
    }

    /// Registers the current output catalog without changing workspace state.
    public func registerOutputs(_ outputs: [DisplayOutput]) {
        for output in outputs {
            let previousOutput = outputsByDisplayID[output.displayID]
            outputsByDisplayID[output.displayID] = output
            if !displayOrder.contains(output.displayID) {
                displayOrder.append(output.displayID)
            }
            if previousOutput == nil
                || previousOutput?.frame != output.frame
                || previousOutput?.visibleFrame != output.visibleFrame {
                tilingBoundsByMonitor[output.displayID] = output.visibleFrame
                fullscreenBoundsByMonitor[output.displayID] = output.frame
            }
        }

        let available = Set(outputs.map(\.displayID))
        displayOrder.removeAll { !available.contains($0) || outputsByDisplayID[$0] == nil }
        for displayID in Array(outputsByDisplayID.keys) where !available.contains(displayID) {
            outputsByDisplayID.removeValue(forKey: displayID)
        }
        pointerTopology.update(outputs: registeredOutputsInOrder())
    }

    /// Updates the cached tiling/fullscreen geometry for one monitor.
    public func setBounds(
        _ tilingBounds: CGRect,
        fullscreenBounds: CGRect? = nil,
        on displayID: CGDirectDisplayID
    ) {
        tilingBoundsByMonitor[displayID] = tilingBounds
        if let fullscreenBounds = fullscreenBounds {
            fullscreenBoundsByMonitor[displayID] = fullscreenBounds
        }
    }

    public func isDisplayRegistered(_ displayID: CGDirectDisplayID) -> Bool {
        outputsByDisplayID[displayID] != nil
    }

    public func tilingBounds(for displayID: CGDirectDisplayID) -> CGRect {
        let hasRegisteredTopology = !outputsByDisplayID.isEmpty
        if hasRegisteredTopology && !isDisplayRegistered(displayID) {
            return .zero
        }
        if let provider = boundsProviderForDisplay {
            let bounds = provider(displayID)
            if bounds != .zero {
                tilingBoundsByMonitor[displayID] = bounds
                return bounds
            }
        }
        if let bounds = tilingBoundsByMonitor[displayID], bounds != .zero {
            return bounds
        }
        if let output = outputsByDisplayID[displayID] {
            return output.visibleFrame
        }
        if !hasRegisteredTopology, let provider = boundsProvider {
            return provider()
        }
        return .zero
    }

    public func fullscreenBounds(for displayID: CGDirectDisplayID) -> CGRect {
        let hasRegisteredTopology = !outputsByDisplayID.isEmpty
        if hasRegisteredTopology && !isDisplayRegistered(displayID) {
            return .zero
        }
        if let provider = fullscreenBoundsProviderForDisplay {
            let bounds = provider(displayID)
            if bounds != .zero {
                fullscreenBoundsByMonitor[displayID] = bounds
                return bounds
            }
        }
        if let bounds = fullscreenBoundsByMonitor[displayID], bounds != .zero {
            return bounds
        }
        if let output = outputsByDisplayID[displayID] {
            return output.frame
        }
        if !hasRegisteredTopology, let provider = fullscreenBoundsProvider {
            return provider()
        }
        return tilingBounds(for: displayID)
    }

    public func monitorContext(for displayID: CGDirectDisplayID) -> MonitorContext {
        let workspace = activeWorkspace(for: displayID)
        return MonitorContext(
            displayID: displayID,
            display: outputsByDisplayID[displayID],
            activeWorkspace: workspace,
            previousWorkspace: previousWorkspace(on: displayID),
            tilingBounds: tilingBounds(for: displayID),
            fullscreenBounds: fullscreenBounds(for: displayID),
            layoutTarget: layoutTarget(for: displayID),
            lastWorkspaceSwitchTime: lastWorkspaceSwitchTimeByMonitor[displayID] ?? 0
        )
    }

    public func orderedDisplayIDs(availableDisplays: [CGDirectDisplayID]? = nil) -> [CGDirectDisplayID] {
        let defaults = outputsByDisplayID.isEmpty
            ? Array(activeWorkspaceByMonitor.keys)
            : Array(outputsByDisplayID.keys)
        let available = Set(availableDisplays ?? defaults)
        var ordered = displayOrder.filter { available.contains($0) }
        for displayID in available.sorted() where !ordered.contains(displayID) {
            ordered.append(displayID)
        }
        return ordered
    }

    public func displayID(forWorkspace workspace: Int) -> CGDirectDisplayID? {
        // Ambiguous when multiple monitors own the same number. Kept only for
        // legacy queries; routing must use `workspaceID(for:on:)`.
        if let active = orderedDisplayIDs().first(where: {
            activeWorkspaceByMonitor[$0] == workspace
        }) {
            return active
        }
        if let bound = workspaceMonitorBindings[workspace],
           isDisplayRegistered(bound) {
            return bound
        }
        return nil
    }

    public func displayID(forWindow windowID: CGWindowID) -> CGDirectDisplayID? {
        workspaceID(for: windowID)?.displayID
    }

    public func targetDisplayForWorkspaceAssignment(
        _ workspace: Int,
        resolvedDisplayID: CGDirectDisplayID
    ) -> CGDirectDisplayID? {
        guard workspace >= 1 && workspace <= 9,
              isDisplayRegistered(resolvedDisplayID) else {
            return outputsByDisplayID.isEmpty ? resolvedDisplayID : nil
        }
        return resolvedDisplayID
    }

    /// Resolves the full-frame AppKit pointer hit against the registered topology.
    public func pointerDisplayResolution(at appKitPoint: CGPoint) -> PointerDisplayResolution? {
        let displays = registeredOutputsInOrder()
        return DisplayOutput.resolveAppKitPointer(
            point: appKitPoint,
            displays: displays,
            focusedDisplayID: focusedMonitorID
        )
    }

    public func displayIDUnderPointer(at appKitPoint: CGPoint) -> CGDirectDisplayID? {
        pointerDisplayResolution(at: appKitPoint)?.displayID
    }

    /// Pointer commands require a real pointer hit. A same-numbered workspace
    /// on another monitor never wins ownership.
    public func targetDisplayForWorkspaceCommand(
        _ workspace: Int,
        pointerResolution: PointerDisplayResolution
    ) -> CGDirectDisplayID? {
        guard workspace >= 1 && workspace <= 9,
              pointerResolution.source == .pointer,
              isDisplayRegistered(pointerResolution.displayID) else {
            return nil
        }
        return pointerResolution.displayID
    }

    @discardableResult
    public func switchToWorkspaceUsingPointer(
        number: Int,
        at appKitPoint: CGPoint
    ) -> CGDirectDisplayID? {
        guard number >= 1 && number <= 9,
              let pointer = pointerDisplayResolution(at: appKitPoint),
              let target = targetDisplayForWorkspaceCommand(
                number,
                pointerResolution: pointer
              ),
              setFocusedMonitor(target) else {
            return nil
        }

        switchToWorkspace(number: number, on: target)
        return target
    }

    @discardableResult
    public func switchToLastWorkspaceUsingPointer(
        at appKitPoint: CGPoint
    ) -> CGDirectDisplayID? {
        guard let pointer = pointerDisplayResolution(at: appKitPoint) else { return nil }
        let targetWorkspace = previousWorkspace(on: pointer.displayID)
        return switchToWorkspaceUsingPointer(number: targetWorkspace, at: appKitPoint)
    }

    @discardableResult
    public func focusMonitorUsingPointer(
        at appKitPoint: CGPoint
    ) -> CGDirectDisplayID? {
        guard let pointer = pointerDisplayResolution(at: appKitPoint),
              pointer.source == .pointer,
              setFocusedMonitor(pointer.displayID) else {
            return nil
        }
        focusBestWindow(on: pointer.displayID)
        return pointer.displayID
    }

    /// Returns the display whose bounds contain a point, or whose visible area
    /// intersects a window frame most.
    public func displayID(containing point: CGPoint) -> CGDirectDisplayID? {
        let outputs = orderedDisplayIDs().compactMap { outputsByDisplayID[$0] }
        return outputs.first(where: { $0.contains(point) })?.displayID
    }

    public func displayID(forWindowFrame frame: CGRect) -> CGDirectDisplayID? {
        let candidates = orderedDisplayIDs().compactMap { outputsByDisplayID[$0] }
        guard !candidates.isEmpty else { return nil }
        let pointMatch = candidates.first(where: { $0.contains(frame.origin) })
            ?? candidates.first(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) })
        if let pointMatch = pointMatch {
            return pointMatch.displayID
        }
        return candidates.max(by: { $0.intersectionArea(with: frame) < $1.intersectionArea(with: frame) })?.displayID
    }

    private func registeredOutputsInOrder() -> [DisplayOutput] {
        orderedDisplayIDs(availableDisplays: Array(outputsByDisplayID.keys))
            .compactMap { outputsByDisplayID[$0] }
    }

    public func ruleContext(forWindow windowID: CGWindowID, bounds: CGRect) -> WindowRuleContext {
        let displayID = displayID(forWindowFrame: bounds)
            ?? displayID(forWindow: windowID)
            ?? focusedMonitorID
        if let workspaceID = workspaceID(for: windowID) {
            return WindowRuleContext(workspaceID: workspaceID)
        }
        return WindowRuleContext(
            workspaceID: WorkspaceID(
                displayID: displayID,
                number: activeWorkspace(for: displayID)
            )
        )
    }

    public func resolveFocus(
        windowID: CGWindowID,
        bounds: CGRect,
        pid: pid_t?
    ) -> FocusResolution? {
        guard let resolvedDisplayID = displayID(forWindow: windowID)
            ?? displayID(forWindowFrame: bounds) else {
            return nil
        }
        let activeWorkspaceID = activeWorkspaceID(for: resolvedDisplayID)
        if workspaceID(for: windowID) == activeWorkspaceID,
           !isMinimized(windowID),
           isTiled(windowID, on: resolvedDisplayID) {
            return FocusResolution(
                displayID: resolvedDisplayID,
                realWindowID: windowID,
                tiledWindowID: windowID
            )
        }
        let tiledWindowID = pid.flatMap { processID in
            windowOrder.first {
                getPID(for: $0) == processID &&
                workspaceID(for: $0) == activeWorkspaceID &&
                !isMinimized($0) &&
                isTiled($0, on: resolvedDisplayID)
            }
        }
        return FocusResolution(
            displayID: resolvedDisplayID,
            realWindowID: windowID,
            tiledWindowID: tiledWindowID
        )
    }

    /// Updates focus from real window geometry. Intended for event-driven callers.
    public func refreshFocusedMonitor(fromWindowFrame frame: CGRect?) {
        guard let frame = frame, let displayID = displayID(forWindowFrame: frame) else { return }
        _ = setFocusedMonitor(displayID)
    }

    @discardableResult
    public func setFocusedMonitor(_ displayID: CGDirectDisplayID) -> Bool {
        guard isDisplayRegistered(displayID) else { return false }
        let workspace: Int
        if let active = activeWorkspaceByMonitor[displayID] {
            workspace = active
        } else if let bound = workspaceMonitorBindings.first(where: { $0.value == displayID })?.key {
            workspace = bound
            activeWorkspaceByMonitor[displayID] = bound
        } else {
            workspace = displayID == focusedMonitorID ? activeWorkspace : 1
            activeWorkspaceByMonitor[displayID] = workspace
        }
        previousWorkspaceByMonitor[displayID] = previousWorkspaceByMonitor[displayID] ?? workspace
        focusedMonitorID = displayID
        activeWorkspace = workspace
        previousWorkspace = previousWorkspace(on: displayID)
        return true
    }

    public func displayForWorkspace(_ workspace: Int, availableDisplays: [CGDirectDisplayID]) -> CGDirectDisplayID {
        guard workspace >= 1 && workspace <= 9 else {
            return availableDisplays.first ?? CGMainDisplayID()
        }
        if availableDisplays.contains(focusedMonitorID) {
            return focusedMonitorID
        }
        return availableDisplays.first ?? CGMainDisplayID()
    }

    public func reconcileMonitors(availableDisplays: [CGDirectDisplayID]) {
        guard !availableDisplays.isEmpty else { return }
        let primary = availableDisplays.first ?? CGMainDisplayID()
        let availableSet = Set(availableDisplays)
        let previousFocusedMonitorID = focusedMonitorID

        // 1. Detach unplugged displays while retaining workspace and engine state.
        for displayID in Array(activeWorkspaceByMonitor.keys) where !availableSet.contains(displayID) {
            if let workspace = activeWorkspaceByMonitor.removeValue(forKey: displayID) {
                detachedWorkspaceByMonitor[displayID] = workspace
            }
            if let previous = previousWorkspaceByMonitor.removeValue(forKey: displayID) {
                detachedPreviousWorkspaceByMonitor[displayID] = previous
            }
            if let layout = layoutTargetByMonitor.removeValue(forKey: displayID) {
                detachedLayoutTargetByMonitor[displayID] = layout
            }
            tilingBoundsByMonitor.removeValue(forKey: displayID)
            fullscreenBoundsByMonitor.removeValue(forKey: displayID)
            manualSwitchInProgressByMonitor.removeValue(forKey: displayID)
        }

        // 2. Existing monitors keep their local number even when another monitor
        // currently displays the same number.

        // 3. Restore detached state, a configured hint, or workspace 1.
        for displayID in availableDisplays where activeWorkspaceByMonitor[displayID] == nil {
            let detachedWorkspace = detachedWorkspaceByMonitor[displayID]
            let boundWorkspace = workspaceMonitorBindings
                .first(where: { $0.value == displayID })?
                .key
            let workspace = [detachedWorkspace, boundWorkspace]
                .compactMap { $0 }
                .first(where: { $0 >= 1 && $0 <= 9 })
                ?? 1
            activeWorkspaceByMonitor[displayID] = workspace
            previousWorkspaceByMonitor[displayID] = detachedPreviousWorkspaceByMonitor[displayID] ?? workspace
            if let layout = detachedLayoutTargetByMonitor[displayID] {
                layoutTargetByMonitor[displayID] = layout
            }
            detachedWorkspaceByMonitor.removeValue(forKey: displayID)
            detachedPreviousWorkspaceByMonitor.removeValue(forKey: displayID)
            detachedLayoutTargetByMonitor.removeValue(forKey: displayID)
        }

        if !availableSet.contains(focusedMonitorID) {
            focusedMonitorID = primary
        }
        let focusedWorkspace = activeWorkspaceByMonitor[focusedMonitorID]
            ?? 1
        activeWorkspaceByMonitor[focusedMonitorID] = focusedWorkspace
        activeWorkspace = focusedWorkspace
        previousWorkspace = previousWorkspaceByMonitor[focusedMonitorID] ?? focusedWorkspace
        if focusedMonitorID != previousFocusedMonitorID {
            onWorkspaceChange?(activeWorkspace)
        }
    }

    /// Makes physical window visibility converge to the reconciled monitor topology.
    @discardableResult
    public func convergeWindowVisibilityForCurrentTopology(
        getFrame: ((CGWindowID) -> CGRect?)? = nil,
        hide: ((CGWindowID) -> Void)? = nil,
        restore: ((CGWindowID, CGRect) -> Void)? = nil
    ) -> WindowVisibilityConvergence {
        let allScreens = orderedDisplayIDs().compactMap { outputsByDisplayID[$0]?.frame }
        let frameReader = getFrame ?? {
            WindowDetector.shared.getWindowBounds(windowID: $0)
        }
        let hideWindow = hide ?? { windowID in
            _ = self.hideWindow(wid: windowID, force: true)
        }
        let restoreWindow = restore ?? { windowID, frame in
            _ = self.restoreWindow(wid: windowID, targetFrame: frame)
        }
        var hidden: [CGWindowID] = []
        var restored: [CGWindowID] = []

        for windowID in windowOrder {
            guard !isMinimized(windowID), !isInSpecialWorkspace(windowID) else {
                continue
            }
            guard let workspaceID = workspaceID(for: windowID) else { continue }
            let displayIsConnected = isDisplayRegistered(workspaceID.displayID)
            let workspaceIsActive = activeWorkspaceID(for: workspaceID.displayID) == workspaceID
            let shouldBeVisible = displayIsConnected
                && (isPinned(windowID) || workspaceIsActive)
            let activeDisplay = shouldBeVisible
                ? workspaceID.displayID
                : nil
            let currentFrame = frameReader(windowID)
            let isHidden = currentFrame.map {
                HiddenWindowPlacement.isParkedOrHidden($0, screens: allScreens)
            } ?? true

            if let displayID = activeDisplay {
                if isHidden {
                    let targetFrame: CGRect
                    if stateStore.isFullscreen(windowID) || isFullscreen?(windowID) == true {
                        targetFrame = fullscreenBounds(for: displayID)
                    } else {
                        targetFrame = stateStore.getStoredFrame(windowID)
                            ?? tilingBounds(for: displayID)
                    }
                    restoreWindow(windowID, targetFrame)
                    restored.append(windowID)
                }
            } else if !isHidden {
                hideWindow(windowID)
                hidden.append(windowID)
            }
        }
        return WindowVisibilityConvergence(hidden: hidden, restored: restored)
    }

    /// Returns a safe frame for restoring a hidden window. Assigned windows may
    /// only be unparked on their registered, active monitor with non-zero bounds.
    public func unparkFrame(
        forHiddenWindow windowID: CGWindowID,
        fallbackDisplayID: CGDirectDisplayID
    ) -> CGRect? {
        let displayID: CGDirectDisplayID
        if let workspaceID = workspaceID(for: windowID) {
            guard isDisplayRegistered(workspaceID.displayID),
                  workspaceID == activeWorkspaceID(for: workspaceID.displayID) else {
                return nil
            }
            displayID = workspaceID.displayID
        } else {
            guard isDisplayRegistered(fallbackDisplayID),
                  fallbackDisplayID == focusedMonitorID
                    || activeWorkspaceByMonitor[fallbackDisplayID] != nil else {
                return nil
            }
            displayID = fallbackDisplayID
        }

        let bounds = tilingBounds(for: displayID)
        guard bounds != .zero else { return nil }
        return bounds
    }

    /// Resolves target monitor display ID from a spec string (index "0", relative "+1"/"-1", or directional "l"/"r"/"u"/"d").
    public nonisolated static func resolveTargetMonitor(
        from currentID: CGDirectDisplayID,
        spec: String,
        displays: [(id: CGDirectDisplayID, frame: CGRect)]
    ) -> CGDirectDisplayID? {
        guard !displays.isEmpty else { return nil }
        let trimmed = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. Direct index: "0", "1", "2"
        if let idx = Int(trimmed), idx >= 0 && idx < displays.count {
            return displays[idx].id
        }

        // 2. Relative offset: "+1", "-1", "next", "prev"
        let curIdx = displays.firstIndex(where: { $0.id == currentID }) ?? 0
        if trimmed == "+1" || trimmed == "next" {
            let nextIdx = (curIdx + 1) % displays.count
            return displays[nextIdx].id
        }
        if trimmed == "-1" || trimmed == "prev" {
            let prevIdx = (curIdx - 1 + displays.count) % displays.count
            return displays[prevIdx].id
        }

        // 3. Directional matching: "l", "r", "u", "d", "left", "right", "up", "down"
        guard let dir = Direction.from(string: trimmed) else {
            return nil
        }
        let curFrame = displays[curIdx].frame
        let cx = curFrame.midX
        let cy = curFrame.midY

        var bestID: CGDirectDisplayID? = nil
        var minScore: CGFloat = .infinity

        for d in displays where d.id != currentID {
            let rect = d.frame
            let candX = rect.midX
            let candY = rect.midY

            let primaryDist: CGFloat
            let orthogonalDist: CGFloat
            let overlap: CGFloat

            switch dir {
            case .left:
                guard candX < cx else { continue }
                primaryDist = cx - candX
                orthogonalDist = abs(cy - candY)
                overlap = max(0, min(curFrame.maxY, rect.maxY) - max(curFrame.minY, rect.minY))
            case .right:
                guard candX > cx else { continue }
                primaryDist = candX - cx
                orthogonalDist = abs(cy - candY)
                overlap = max(0, min(curFrame.maxY, rect.maxY) - max(curFrame.minY, rect.minY))
            case .up:
                guard candY < cy else { continue }
                primaryDist = cy - candY
                orthogonalDist = abs(cx - candX)
                overlap = max(0, min(curFrame.maxX, rect.maxX) - max(curFrame.minX, rect.minX))
            case .down:
                guard candY > cy else { continue }
                primaryDist = candY - cy
                orthogonalDist = abs(cx - candX)
                overlap = max(0, min(curFrame.maxX, rect.maxX) - max(curFrame.minX, rect.minX))
            }

            let score = overlap > 0 ? (primaryDist + orthogonalDist * 0.5) : (primaryDist + orthogonalDist * 2.5 + 1000.0)
            if score < minScore {
                minScore = score
                bestID = d.id
            }
        }

        return bestID
    }

    public nonisolated static func framesShareDisplay(
        _ frameA: CGRect,
        _ frameB: CGRect,
        displays: [CGRect]
    ) -> Bool {
        guard !displays.isEmpty else { return false }
        let displayA = HiddenWindowPlacement.screen(for: frameA, among: displays)
        let displayB = HiddenWindowPlacement.screen(for: frameB, among: displays)
        return displayA == displayB
    }
}
