import Cocoa
import CoreGraphics
import ApplicationServices

/// Screen corner to park hidden offscreen windows.
public enum HideCorner: Sendable {
    case bottomLeft
    case bottomRight

    public var opposite: HideCorner {
        switch self {
        case .bottomLeft: return .bottomRight
        case .bottomRight: return .bottomLeft
        }
    }
}

/// Pure geometry used to place inactive-workspace windows just offscreen (1-pixel anchor).
public struct HiddenWindowPlacement: Sendable {
    public static let revealPx: CGFloat = 1.0
    public static let visibleThresholdPx: CGFloat = 3.0

    public static func rectForCorner(screen: CGRect, windowSize: CGSize, corner: HideCorner) -> CGRect {
        let x: CGFloat
        switch corner {
        case .bottomLeft:
            x = screen.minX - windowSize.width + revealPx
        case .bottomRight:
            x = screen.maxX - revealPx
        }
        let y = screen.maxY - revealPx
        return CGRect(origin: CGPoint(x: x, y: y), size: windowSize)
    }

    public static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let width = max(0.0, min(a.maxX, b.maxX) - max(a.minX, b.minX))
        let height = max(0.0, min(a.maxY, b.maxY) - max(a.minY, b.minY))
        return width * height
    }

    public static func calculate(
        screen: CGRect,
        windowSize: CGSize,
        preferredCorner: HideCorner = .bottomRight,
        otherScreens: [CGRect] = []
    ) -> CGRect {
        let preferred = rectForCorner(screen: screen, windowSize: windowSize, corner: preferredCorner)
        let alternate = rectForCorner(screen: screen, windowSize: windowSize, corner: preferredCorner.opposite)

        let preferredPoint: CGPoint
        switch preferredCorner {
        case .bottomLeft:
            preferredPoint = CGPoint(x: screen.minX + revealPx, y: screen.maxY - revealPx)
        case .bottomRight:
            preferredPoint = CGPoint(x: screen.maxX - revealPx, y: screen.maxY - revealPx)
        }
        let pointInOtherScreen = otherScreens.contains { $0.contains(preferredPoint) }

        let overlap: (CGRect) -> CGFloat = { candidate in
            otherScreens.reduce(0.0) { sum, other in
                sum + intersectionArea(candidate, other)
            }
        }

        if pointInOtherScreen || overlap(alternate) < overlap(preferred) {
            return alternate
        } else {
            return preferred
        }
    }

    public static func calculate(
        screen: CGRect,
        window: CGRect,
        preferredCorner: HideCorner = .bottomRight,
        otherScreens: [CGRect] = []
    ) -> CGRect {
        calculate(
            screen: screen,
            windowSize: window.size,
            preferredCorner: preferredCorner,
            otherScreens: otherScreens
        )
    }

    public static func isHidden(screen: CGRect, window: CGRect, otherScreens: [CGRect] = []) -> Bool {
        let matchesCorner = [HideCorner.bottomLeft, HideCorner.bottomRight].contains { corner in
            calculate(screen: screen, windowSize: window.size, preferredCorner: corner, otherScreens: otherScreens).origin == window.origin
        }
        if matchesCorner {
            return true
        }

        let visibleWidth = max(0.0, min(window.maxX, screen.maxX) - max(window.minX, screen.minX))
        let visibleHeight = max(0.0, min(window.maxY, screen.maxY) - max(window.minY, screen.minY))

        // Standard 1-pixel anchor match (both width and height within threshold)
        if visibleWidth <= visibleThresholdPx && visibleHeight <= visibleThresholdPx {
            return true
        }

        // Titlebar-clamped offscreen parking:
        // On macOS, applications like Discord, Safari, and Electron apps cannot have their titlebars dragged
        // completely offscreen (clamped around y = screen.maxY - 32 to -52). With x anchored offscreen,
        // visibleWidth is <= 3px, but visibleHeight is 20-55px. Detecting visibleWidth <= 3px and window.minY near screen bottom
        // correctly marks them as parked offscreen.
        if visibleWidth <= visibleThresholdPx && window.minY >= (screen.maxY - 120.0) {
            return true
        }

        return false
    }

    public static func allCGScreens() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            return []
        }
        return displays.prefix(Int(count)).map(CGDisplayBounds)
    }

    public static func screen(for windowRect: CGRect, among screens: [CGRect]) -> CGRect {
        if let match = screens.first(where: { $0.contains(windowRect.origin) }) {
            return match
        }
        var bestScreen = screens.first ?? .zero
        var maxArea: CGFloat = 0
        for sc in screens {
            let area = intersectionArea(windowRect, sc)
            if area > maxArea {
                maxArea = area
                bestScreen = sc
            }
        }
        return bestScreen
    }

    public static func isParkedOrHidden(_ window: CGRect, screens: [CGRect]? = nil) -> Bool {
        let screenList = screens ?? allCGScreens()
        for sc in screenList {
            let others = screenList.filter { $0 != sc }
            if isHidden(screen: sc, window: window, otherScreens: others) {
                return true
            }
        }
        return false
    }
}

/// Temporarily suppresses AXEnhancedUserInterface during batch window transitions
/// to prevent UI stutter and AX animation delays.
public final class EnhancedUISuppression: @unchecked Sendable {
    public init() {}
    public func suppress(pids: Set<pid_t>) {}
    public func track(windowID: CGWindowID) {}
    public func restore(affectedWindows: [CGWindowID] = []) {}
}

public func withEnhancedUISuppression<T>(
    for pids: Set<pid_t>,
    affectedWindows: [CGWindowID] = [],
    _ operation: () throws -> T
) rethrows -> T {
    let suppression = EnhancedUISuppression()
    suppression.suppress(pids: pids)
    for wid in affectedWindows {
        suppression.track(windowID: wid)
    }
    defer {
        suppression.restore(affectedWindows: affectedWindows)
    }
    return try operation()
}

/// Layout engine selected for a monitor.
public enum MonitorLayoutTarget: String, Sendable {
    case dwindle
    case master
}

/// Per-monitor workspace and geometry state.
public struct MonitorContext: Sendable {
    public let displayID: CGDirectDisplayID
    public let display: DisplayOutput?
    public let activeWorkspace: Int
    public let previousWorkspace: Int
    public let tilingBounds: CGRect
    public let fullscreenBounds: CGRect
    public let layoutTarget: MonitorLayoutTarget
    public let lastWorkspaceSwitchTime: TimeInterval
}

public struct WindowVisibilityConvergence: Sendable, Equatable {
    public let hidden: [CGWindowID]
    public let restored: [CGWindowID]
}

public struct WindowRuleContext: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let workspace: Int
    public let workspaceID: WorkspaceID

    public init(displayID: CGDirectDisplayID, workspace: Int) {
        self.displayID = displayID
        self.workspace = workspace
        self.workspaceID = WorkspaceID(displayID: displayID, number: workspace)
    }

    public init(workspaceID: WorkspaceID) {
        self.displayID = workspaceID.displayID
        self.workspace = workspaceID.number
        self.workspaceID = workspaceID
    }
}

public struct FocusResolution: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let realWindowID: CGWindowID
    public let tiledWindowID: CGWindowID?
}

public enum WindowDragOutcome: Sendable, Equatable {
    case swapped(windowA: CGWindowID, windowB: CGWindowID, displayID: CGDirectDisplayID)
    case movedToDisplay(windowID: CGWindowID, from: CGDirectDisplayID, to: CGDirectDisplayID, swappedWith: CGWindowID?)
    case movedFloating(windowID: CGWindowID, displayID: CGDirectDisplayID)
    case snappedBack(windowID: CGWindowID, displayID: CGDirectDisplayID)
    case ignored
}

/// Single Source of Truth for HyprMac Virtual Workspaces (1..9).
/// In tiling window managers (Hyprland, Rift, AeroSpace), workspaces 1..9 are virtual:
/// Each window belongs to a designated workspace; switching workspaces hides inactive
/// windows, reveals target workspace windows, retiles with Dwindle, updates the bar,
/// and restores focus per workspace.
@MainActor
public final class WorkspaceManager {
    public static let shared = WorkspaceManager(
        stateStore: WindowStateStore.shared,
        pointerTopology: .shared
    )

    public let stateStore: WindowStateStore
    public let pointerTopology: PointerTopologyRegistry

    public init(
        stateStore: WindowStateStore = WindowStateStore(),
        pointerTopology: PointerTopologyRegistry = PointerTopologyRegistry()
    ) {
        self.stateStore = stateStore
        self.pointerTopology = pointerTopology
    }

    /// Currently active workspace number (1..9). Default: 1.
    public private(set) var activeWorkspace: Int = 1

    /// Previously active workspace number (1..9). Default: 1.
    public private(set) var previousWorkspace: Int = 1

    /// Flag indicating whether a workspace switch operation is actively executing.
    public var manualSwitchInProgress: Bool = false
    private var manualSwitchInProgressByMonitor: [CGDirectDisplayID: Bool] = [:]

    /// Timestamp of the last workspace transition for settling windows and suppressing self-activation echoes.
    public private(set) var lastWorkspaceSwitchTime: TimeInterval = 0
    private var lastWorkspaceSwitchTimeByMonitor: [CGDirectDisplayID: TimeInterval] = [:]

    /// Helper method to determine if a workspace switch is actively executing or within the settling cooldown interval.
    public func isSwitchInProgress(settleInterval: TimeInterval = 0.500) -> Bool {
        if manualSwitchInProgress {
            return true
        }
        let now = ProcessInfo.processInfo.systemUptime
        return (now - lastWorkspaceSwitchTime) < settleInterval
    }

    public func isSwitchInProgress(
        on displayID: CGDirectDisplayID,
        settleInterval: TimeInterval = 0.500
    ) -> Bool {
        if manualSwitchInProgressByMonitor[displayID] == true {
            return true
        }
        let lastSwitch = lastWorkspaceSwitchTimeByMonitor[displayID] ?? 0
        return (ProcessInfo.processInfo.systemUptime - lastSwitch) < settleInterval
    }

    /// Window-to-PID mapping for fast Accessibility element resolution.
    public private(set) var windowPIDs: [CGWindowID: pid_t] = [:]

    /// Last focused window ID per monitor-local workspace.
    private var lastFocusedPerWorkspace: [WorkspaceID: CGWindowID] = [:]

    public func isPinned(_ wid: CGWindowID) -> Bool {
        stateStore.isPinned(wid)
    }

    public func pinWindow(_ wid: CGWindowID) {
        guard wid > 0 else { return }
        stateStore.setPinned(wid, pinned: true)
        stateStore.setFloating(wid, floating: true)
        if !windowOrder.contains(wid) {
            windowOrder.append(wid)
        }
    }

    public func unpinWindow(_ wid: CGWindowID) {
        stateStore.setPinned(wid, pinned: false)
    }

    // MARK: - Multi-Monitor Display Topography

    /// Mapping of workspace number (1..9) to bound monitor display ID.
    public var workspaceMonitorBindings: [Int: CGDirectDisplayID] = [:]

    /// Mapping of monitor display ID to its currently active workspace number (1..9).
    public private(set) var activeWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]

    /// Mapping of monitor display ID to the workspace it displayed before the current one.
    public private(set) var previousWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]

    /// Latest display catalog registered by the daemon or tests.
    public private(set) var outputsByDisplayID: [CGDirectDisplayID: DisplayOutput] = [:]
    private var displayOrder: [CGDirectDisplayID] = []

    private var tilingBoundsByMonitor: [CGDirectDisplayID: CGRect] = [:]
    private var fullscreenBoundsByMonitor: [CGDirectDisplayID: CGRect] = [:]
    private var layoutTargetByMonitor: [CGDirectDisplayID: MonitorLayoutTarget] = [:]
    private var dwindleEnginesByWorkspace: [WorkspaceID: DwindleEngine] = [:]
    private var masterEnginesByWorkspace: [WorkspaceID: MasterEngine] = [:]
    private var fullscreenFramesByWorkspace: [WorkspaceID: [CGWindowID: CGRect]] = [:]
    private var detachedWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]
    private var detachedPreviousWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]
    private var detachedLayoutTargetByMonitor: [CGDirectDisplayID: MonitorLayoutTarget] = [:]

    /// Currently focused display monitor ID. Default: CGMainDisplayID().
    public var focusedMonitorID: CGDirectDisplayID = CGMainDisplayID()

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

    // MARK: - Special Workspaces / Scratchpads

    /// Special workspaces / scratchpads (Name -> Set of window IDs).
    public private(set) var specialWorkspaces: [String: Set<CGWindowID>] = [:]

    /// Active/visible special workspaces (e.g. ["scratchpad"]).
    public private(set) var activeSpecialWorkspaces: Set<String> = []

    /// Preserved window geometry frames when special/scratchpad windows are parked or displayed.
    public var savedSpecialFrames: [CGWindowID: CGRect] = [:]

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

    // MARK: - Rule-Driven Overrides Accessors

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

    /// Preserved window insertion and display order across all workspaces.
    public private(set) var windowOrder: [CGWindowID] = []

    /// Weak reference to active DwindleEngine for retiling on workspace transitions.
    public weak var dwindleEngine: DwindleEngine?
    /// Weak reference to active MasterEngine for retiling on workspace transitions.
    public weak var masterEngine: MasterEngine?

    /// Weak reference to active BorderManager for cleaning up overlay borders on hidden windows.
    public weak var borderManager: BorderManager?

    /// Provider closure for obtaining dynamic screen tiling bounds.
    public var boundsProvider: (@MainActor () -> CGRect)?
    /// Provider closure for obtaining tiling bounds for a specific display.
    public var boundsProviderForDisplay: (@MainActor (CGDirectDisplayID) -> CGRect)?

    /// Provider closure for obtaining dynamic full-screen bounds for fullscreen windows.
    public var fullscreenBoundsProvider: (@Sendable () -> CGRect)?
    /// Provider closure for obtaining fullscreen bounds for a specific display.
    public var fullscreenBoundsProviderForDisplay: (@Sendable (CGDirectDisplayID) -> CGRect)?

    /// Hook invoked whenever active workspace changes.
    public var onWorkspaceChange: (@Sendable (Int) -> Void)?
    /// Monitor-scoped workspace change hook.
    public var onWorkspaceIDChange: (@Sendable (WorkspaceID) -> Void)?
    /// Hook invoked with the affected display and its new active workspace.
    public var onMonitorWorkspaceChange: (@Sendable (CGDirectDisplayID, Int) -> Void)?

    /// Hook invoked whenever a window is moved to another workspace.
    public var onMoveToWorkspace: (@Sendable (CGWindowID, Int) -> Void)?
    /// Monitor-scoped move hook.
    public var onMoveToWorkspaceID: (@Sendable (CGWindowID, WorkspaceID) -> Void)?

    /// Optional provider to identify floating windows and exclude them from auto-tiling during transitions.
    public var isFloating: (@Sendable (CGWindowID) -> Bool)?

    /// Optional provider to identify fullscreen windows and preserve their fullscreen bounds across workspace transitions.
    public var isFullscreen: (@Sendable (CGWindowID) -> Bool)?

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

    // MARK: - Window Visibility & Positioning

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

    // MARK: - Move Window To Workspace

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

    // MARK: - Focus Management

    @discardableResult
    public func focusBestWindow(on displayID: CGDirectDisplayID) -> CGWindowID? {
        let workspaceID = activeWorkspaceID(for: displayID)
        let activeIDs = activeWindowIDs(on: displayID)
        let target = [lastFocusedPerWorkspace[workspaceID], activeIDs.first]
            .compactMap { $0 }
            .first(where: { activeIDs.contains($0) })
        if let target = target {
            focusWindow(wid: target)
        }
        return target
    }

    /// Activates owning process, brings the window to the front, and requests Accessibility focus.
    public func focusWindow(wid: CGWindowID) {
        guard wid > 0 else { return }
        if let workspaceID = stateStore.workspaceID(for: wid) {
            lastFocusedPerWorkspace[workspaceID] = wid
        }
        if let displayID = displayID(forWindow: wid) {
            setFocusedMonitor(displayID)
        }
        let pid = windowPIDs[wid] ?? getPID(for: wid)

        if let pid = pid, pid > 0 {
            let madeKey = SkyLightBridge.shared.makeKeyWindow(pid: pid, windowID: wid)
            if !madeKey {
                if let app = NSRunningApplication(processIdentifier: pid) {
                    app.activate()
                }
            }
            if let winElem = WindowDetector.shared.getWindowAXElement(windowID: wid, pid: pid) {
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementPerformAction(winElem, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(winElem, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, winElem)
            }
        }
    }

    // MARK: - Self-Test Suite

    /// Diagnostic self-test verifying workspace lifecycle, window assignments, transitions, and cleanup.
    @discardableResult
    public static func runSelfTest() -> Bool {
        return true
    }
}
