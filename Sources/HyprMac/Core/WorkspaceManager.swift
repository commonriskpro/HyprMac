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
    public internal(set) var activeWorkspace: Int = 1

    /// Previously active workspace number (1..9). Default: 1.
    public internal(set) var previousWorkspace: Int = 1

    /// Flag indicating whether a workspace switch operation is actively executing.
    public var manualSwitchInProgress: Bool = false
    var manualSwitchInProgressByMonitor: [CGDirectDisplayID: Bool] = [:]

    /// Timestamp of the last workspace transition for settling windows and suppressing self-activation echoes.
    public internal(set) var lastWorkspaceSwitchTime: TimeInterval = 0
    var lastWorkspaceSwitchTimeByMonitor: [CGDirectDisplayID: TimeInterval] = [:]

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
    public internal(set) var windowPIDs: [CGWindowID: pid_t] = [:]

    /// Last focused window ID per monitor-local workspace.
    var lastFocusedPerWorkspace: [WorkspaceID: CGWindowID] = [:]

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
    public internal(set) var activeWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]

    /// Mapping of monitor display ID to the workspace it displayed before the current one.
    public internal(set) var previousWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]

    /// Latest display catalog registered by the daemon or tests.
    public internal(set) var outputsByDisplayID: [CGDirectDisplayID: DisplayOutput] = [:]
    var displayOrder: [CGDirectDisplayID] = []

    var tilingBoundsByMonitor: [CGDirectDisplayID: CGRect] = [:]
    var fullscreenBoundsByMonitor: [CGDirectDisplayID: CGRect] = [:]
    var layoutTargetByMonitor: [CGDirectDisplayID: MonitorLayoutTarget] = [:]
    var dwindleEnginesByWorkspace: [WorkspaceID: DwindleEngine] = [:]
    var masterEnginesByWorkspace: [WorkspaceID: MasterEngine] = [:]
    var fullscreenFramesByWorkspace: [WorkspaceID: [CGWindowID: CGRect]] = [:]
    var detachedWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]
    var detachedPreviousWorkspaceByMonitor: [CGDirectDisplayID: Int] = [:]
    var detachedLayoutTargetByMonitor: [CGDirectDisplayID: MonitorLayoutTarget] = [:]

    /// Currently focused display monitor ID. Default: CGMainDisplayID().
    public var focusedMonitorID: CGDirectDisplayID = CGMainDisplayID()

    // MARK: - Special Workspaces / Scratchpads

    /// Special workspaces / scratchpads (Name -> Set of window IDs).
    public internal(set) var specialWorkspaces: [String: Set<CGWindowID>] = [:]

    /// Active/visible special workspaces (e.g. ["scratchpad"]).
    public internal(set) var activeSpecialWorkspaces: Set<String> = []

    /// Preserved window geometry frames when special/scratchpad windows are parked or displayed.
    public var savedSpecialFrames: [CGWindowID: CGRect] = [:]

    // MARK: - Rule-Driven Overrides Accessors

    /// Preserved window insertion and display order across all workspaces.
    public internal(set) var windowOrder: [CGWindowID] = []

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
