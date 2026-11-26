import Cocoa
import CoreGraphics

public struct BarSafeAreaInsets: Equatable, Sendable {
    public let top: CGFloat
    public let left: CGFloat
    public let bottom: CGFloat
    public let right: CGFloat

    public init(top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
        self.top = top
        self.left = left
        self.bottom = bottom
        self.right = right
    }
}

/// Pure AppKit-coordinate geometry for one bar. Offsets and negative origins stay
/// relative to the target screen; no global or "main screen" lookup is involved.
public enum BarWindowGeometry {
    /// Distance from the physical top edge of a screen to the bar's bottom edge.
    /// This is the canonical reservation used by tiling and fullscreen hover logic.
    public static func reservedHeight(
        safeAreaInsets: BarSafeAreaInsets = BarSafeAreaInsets(),
        style: HyprBarStyle,
        height: CGFloat
    ) -> CGFloat {
        let topInset = max(0, safeAreaInsets.top)
        switch style {
        case .floatingPill(_, let topMargin):
            return topInset + height + max(0, topMargin)
        case .docked:
            return topInset + height
        }
    }

    public static func restingFrame(
        screenFrame: NSRect,
        safeAreaInsets: BarSafeAreaInsets = BarSafeAreaInsets(),
        style: HyprBarStyle,
        height: CGFloat
    ) -> NSRect {
        let leftInset = min(max(0, safeAreaInsets.left), screenFrame.width)
        let rightInset = min(max(0, safeAreaInsets.right), max(0, screenFrame.width - leftInset))
        let topInset = min(max(0, safeAreaInsets.top), screenFrame.height)
        let safeMinX = screenFrame.minX + leftInset
        let safeMaxX = screenFrame.maxX - rightInset
        let y = screenFrame.maxY - reservedHeight(
            safeAreaInsets: BarSafeAreaInsets(top: topInset),
            style: style,
            height: height
        )

        switch style {
        case .floatingPill(let horizontalMargin, _):
            let availableWidth = max(0, safeMaxX - safeMinX)
            let width = Swift.max(400.0, availableWidth - (2.0 * horizontalMargin))
            let x = safeMinX + horizontalMargin
            return NSRect(x: x, y: y, width: width, height: height)

        case .docked:
            return NSRect(
                x: safeMinX,
                y: y,
                width: Swift.max(0, safeMaxX - safeMinX),
                height: height
            )
        }
    }
}

public struct BarWindowContent: Equatable, Sendable {
    public let title: String
    public let appName: String
    public let windowID: CGWindowID?
    public let bounds: CGRect?

    public static let empty = BarWindowContent(title: "", appName: "")

    public init(
        title: String,
        appName: String,
        windowID: CGWindowID? = nil,
        bounds: CGRect? = nil
    ) {
        self.title = title
        self.appName = appName
        self.windowID = windowID
        self.bounds = bounds
    }
}

public struct BarDisplayContent: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let workspace: Int
    public let window: BarWindowContent

    public var workspaceID: WorkspaceID {
        WorkspaceID(displayID: displayID, number: workspace)
    }

    public init(displayID: CGDirectDisplayID, workspace: Int, window: BarWindowContent) {
        self.displayID = displayID
        self.workspace = workspace
        self.window = window
    }
}

/// Per-display state used by the registry. Keeping this value separate from
/// NSPanel construction makes the workspace/title behavior unit-testable.
public struct BarDisplayStateCache: Equatable, Sendable {
    private var windowsByWorkspaceID: [WorkspaceID: BarWindowContent] = [:]
    private var displayByWindowID: [CGWindowID: CGDirectDisplayID] = [:]

    public init() {}

    /// Returns the previous display when the same window moved between monitors.
    @discardableResult
    public mutating func updateWindow(
        _ window: BarWindowContent,
        for displayID: CGDirectDisplayID,
        workspace: Int
    ) -> CGDirectDisplayID? {
        let previousDisplayID = window.windowID.flatMap { displayByWindowID[$0] }
        let workspaceID = WorkspaceID(displayID: displayID, number: workspace)

        if let replacedWindowID = windowsByWorkspaceID[workspaceID]?.windowID,
           replacedWindowID != window.windowID {
            displayByWindowID.removeValue(forKey: replacedWindowID)
        }
        if let windowID = window.windowID {
            for key in Array(windowsByWorkspaceID.keys)
            where windowsByWorkspaceID[key]?.windowID == windowID {
                windowsByWorkspaceID.removeValue(forKey: key)
            }
        }

        windowsByWorkspaceID[workspaceID] = window
        if let windowID = window.windowID {
            displayByWindowID[windowID] = displayID
        }
        return previousDisplayID == displayID ? nil : previousDisplayID
    }

    public mutating func removeDisplay(_ displayID: CGDirectDisplayID) {
        let removedWindowIDs = displayByWindowID.compactMap { windowID, ownerDisplayID in
            ownerDisplayID == displayID ? windowID : nil
        }
        for windowID in removedWindowIDs {
            displayByWindowID.removeValue(forKey: windowID)
        }
        for key in Array(windowsByWorkspaceID.keys) where key.displayID == displayID {
            windowsByWorkspaceID.removeValue(forKey: key)
        }
    }

    public mutating func removeWindow(_ windowID: CGWindowID) {
        displayByWindowID.removeValue(forKey: windowID)
        for key in Array(windowsByWorkspaceID.keys)
        where windowsByWorkspaceID[key]?.windowID == windowID {
            windowsByWorkspaceID.removeValue(forKey: key)
        }
    }

    public func displayID(forWindow windowID: CGWindowID) -> CGDirectDisplayID? {
        displayByWindowID[windowID]
    }

    public func content(
        for displayID: CGDirectDisplayID,
        activeWorkspace: Int
    ) -> BarDisplayContent {
        let workspaceID = WorkspaceID(
            displayID: displayID,
            number: activeWorkspace
        )
        return BarDisplayContent(
            displayID: displayID,
            workspace: activeWorkspace,
            window: windowsByWorkspaceID[workspaceID] ?? .empty
        )
    }
}

/// The single active top-bar popover across all displays.
public struct BarPopoverSession: Equatable, Sendable {
    public private(set) var displayID: CGDirectDisplayID?

    public init() {}

    public var isPresented: Bool {
        displayID != nil
    }

    public mutating func present(on displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    public mutating func dismiss() {
        displayID = nil
    }

    /// Returns true when the currently anchored display disappeared.
    @discardableResult
    public mutating func reconcile(activeDisplayIDs: Set<CGDirectDisplayID>) -> Bool {
        guard let displayID, !activeDisplayIDs.contains(displayID) else {
            return false
        }
        self.displayID = nil
        return true
    }
}

public struct BarTopologyTransition: Equatable, Sendable {
    public let added: [CGDirectDisplayID]
    public let removed: [CGDirectDisplayID]
    public let retained: [CGDirectDisplayID]
    public let popoverClosed: Bool
}

/// Pure reconciliation state for one logical bar per physical display.
public struct BarDisplayTopology: Equatable, Sendable {
    public private(set) var displayIDs: [CGDirectDisplayID]
    public private(set) var popoverSession = BarPopoverSession()

    public init(displayIDs: [CGDirectDisplayID] = []) {
        self.displayIDs = Self.unique(displayIDs)
    }

    public mutating func reconcile(
        activeDisplayIDs availableDisplayIDs: [CGDirectDisplayID]
    ) -> BarTopologyTransition {
        let previous = displayIDs
        let next = Self.unique(availableDisplayIDs)
        let previousSet = Set(previous)
        let nextSet = Set(next)

        let added = next.filter { !previousSet.contains($0) }
        let removed = previous.filter { !nextSet.contains($0) }
        let retained = next.filter { previousSet.contains($0) }
        let popoverClosed = popoverSession.reconcile(activeDisplayIDs: nextSet)

        displayIDs = next
        return BarTopologyTransition(
            added: added,
            removed: removed,
            retained: retained,
            popoverClosed: popoverClosed
        )
    }

    public mutating func presentPopover(on displayID: CGDirectDisplayID) {
        popoverSession.present(on: displayID)
    }

    public mutating func dismissPopover() {
        popoverSession.dismiss()
    }

    private static func unique(_ displayIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        var seen = Set<CGDirectDisplayID>()
        return displayIDs.filter { seen.insert($0).inserted }
    }
}

@MainActor
public final class HyprBarRegistry {
    private struct RegisteredScreen {
        let displayID: CGDirectDisplayID
        let screen: NSScreen
    }

    private let workspaceManager: WorkspaceManager
    private var barsByDisplayID: [CGDirectDisplayID: HyprBarWindow] = [:]
    private var topology = BarDisplayTopology()
    private var displayStateCache = BarDisplayStateCache()

    public var barHeight: CGFloat
    public var barStyle: HyprBarStyle
    public var theme: HyprTheme
    public var barColors: HyprBarColors
    public var onMenuBarSuppressionReapply: (() -> Void)?

    public init(
        workspaceManager: WorkspaceManager = .shared,
        barHeight: CGFloat = 32.0,
        barStyle: HyprBarStyle = .floatingPill(horizontalMargin: 8.0, topMargin: 5.0),
        theme: HyprTheme = .shared,
        barColors: HyprBarColors = HyprBarColors()
    ) {
        self.workspaceManager = workspaceManager
        self.barHeight = barHeight
        self.barStyle = barStyle
        self.theme = theme
        self.barColors = barColors

        HyprBarWindow.installSharedProvider { [weak self] in
            self?.focusedOrPrimaryBar
        }
    }

    public var allBars: [HyprBarWindow] {
        topology.displayIDs.compactMap { barsByDisplayID[$0] }
    }

    public var allBarWindowNumbers: [CGWindowID] {
        allBars.map { CGWindowID($0.windowNumber) }
    }

    public var focusedBar: HyprBarWindow? {
        barsByDisplayID[workspaceManager.focusedMonitorID]
    }

    public var focusedOrPrimaryBar: HyprBarWindow? {
        focusedBar ?? allBars.first
    }

    public func bar(for displayID: CGDirectDisplayID) -> HyprBarWindow? {
        barsByDisplayID[displayID]
    }

    public func isBarWindow(_ windowID: CGWindowID) -> Bool {
        windowID > 0 && allBarWindowNumbers.contains(windowID)
    }

    /// Reconciles one bar per current NSScreen. Also repositions retained bars,
    /// removes orphaned panels, closes their popovers, and refreshes menu-bar state.
    @discardableResult
    public func synchronize(screens: [NSScreen] = NSScreen.screens) -> BarTopologyTransition {
        let registeredScreens = Self.registeredScreens(from: screens)
        let availableDisplayIDs = registeredScreens.map(\.displayID)
        let transition = topology.reconcile(activeDisplayIDs: availableDisplayIDs)

        for displayID in transition.removed {
            if let bar = barsByDisplayID.removeValue(forKey: displayID) {
                bar.closeAllPopovers(animate: false)
                bar.hideBar()
                bar.close()
            }
            displayStateCache.removeDisplay(displayID)
        }

        for display in registeredScreens where transition.retained.contains(display.displayID) {
            guard let bar = barsByDisplayID[display.displayID] else { continue }
            bar.attach(screen: display.screen, displayID: display.displayID)
            bar.barHeight = barHeight
            bar.barStyle = barStyle
            applyConfiguration(to: bar)
            applyCachedContent(to: bar)
            bar.reposition()
        }

        for display in registeredScreens where transition.added.contains(display.displayID) {
            let bar = HyprBarWindow(
                screen: display.screen,
                displayID: display.displayID,
                height: barHeight,
                style: barStyle,
                workspaceCount: 9
            )
            bar.barView.onPopoverPresentationRequested = { [weak self, weak bar] in
                guard let self, let bar else { return }
                self.willPresentPopover(from: bar)
            }
            bar.barView.onPopoverDismissed = { [weak self, weak bar] in
                guard let self, let bar else { return }
                self.didDismissPopover(from: bar)
            }
            bar.barView.onWorkspaceSelected = { [weak self, weak bar] workspace in
                guard let self, let bar, let displayID = bar.displayID else { return }
                _ = self.selectWorkspace(workspace, on: displayID)
            }
            barsByDisplayID[display.displayID] = bar
            applyConfiguration(to: bar)
            applyCachedContent(to: bar)
            bar.showBar()
        }

        if transition.popoverClosed {
            topology.dismissPopover()
        }
        if allBars.isEmpty {
            NotificationCenterManager.shared.stop()
        } else {
            NotificationCenterManager.shared.start()
        }
        updateAllWorkspaceIndicators()
        reapplyMenuBarSuppression()
        return transition
    }

    public func applyConfiguration(theme: HyprTheme, barColors: HyprBarColors) {
        self.theme = theme
        self.barColors = barColors
        for bar in allBars {
            applyConfiguration(to: bar)
        }
    }

    public func updateAllWorkspaceIndicators() {
        for bar in allBars {
            guard let displayID = bar.displayID else { continue }
            bar.updateActiveWorkspace(workspaceManager.activeWorkspace(for: displayID))
            applyCachedContent(to: bar)
        }
    }

    public func updateWorkspace(for displayID: CGDirectDisplayID) {
        guard let bar = barsByDisplayID[displayID] else { return }
        bar.updateActiveWorkspace(workspaceManager.activeWorkspace(for: displayID))
        applyCachedContent(to: bar)
    }

    /// Routes a workspace pill click through the shared WorkspaceManager for the
    /// display that owns the clicked bar. The visual state changes only after a
    /// real monitor-scoped switch succeeds.
    @discardableResult
    public func selectWorkspace(
        _ workspace: Int,
        on displayID: CGDirectDisplayID
    ) -> Bool {
        guard workspace >= 1, workspace <= 9,
              barsByDisplayID[displayID] != nil,
              workspaceManager.setFocusedMonitor(displayID) else {
            return false
        }
        workspaceManager.switchToWorkspace(number: workspace, on: displayID)
        updateWorkspace(for: displayID)
        return true
    }

    public func updateActiveWindow(
        for displayID: CGDirectDisplayID,
        content: BarWindowContent
    ) {
        let workspace = content.windowID
            .flatMap { workspaceManager.workspaceID(for: $0)?.number }
            ?? workspaceManager.activeWorkspace(for: displayID)
        let previousDisplayID = displayStateCache.updateWindow(
            content,
            for: displayID,
            workspace: workspace
        )
        if let previousDisplayID, previousDisplayID != displayID {
            if let previousBar = barsByDisplayID[previousDisplayID] {
                applyCachedContent(to: previousBar)
            }
        }
        guard let bar = barsByDisplayID[displayID] else { return }
        bar.updateActiveWindow(title: content.title, app: content.appName)
    }

    public func setFullscreenAutoHide(
        _ enabled: Bool,
        on displayID: CGDirectDisplayID,
        animated: Bool
    ) {
        barsByDisplayID[displayID]?.setFullscreenAutoHide(enabled, animated: animated)
    }

    public func closeAllPopovers(animate: Bool = false) {
        barsByDisplayID.values.forEach { $0.closeAllPopovers(animate: animate) }
        topology.dismissPopover()
    }

    public func closePopovers(on displayID: CGDirectDisplayID, animate: Bool = false) {
        barsByDisplayID[displayID]?.closeAllPopovers(animate: animate)
        if topology.popoverSession.displayID == displayID {
            topology.dismissPopover()
        }
    }

    public func hideAllBars() {
        allBars.forEach { $0.hideBar() }
        NotificationCenterManager.shared.stop()
    }

    public func reapplyMenuBarSuppression() {
        allBars.forEach { $0.reapplyMenuBarExemption() }
        onMenuBarSuppressionReapply?()
    }

    private func applyConfiguration(to bar: HyprBarWindow) {
        bar.barView.theme = theme
        bar.barView.barColors = barColors
        bar.barView.applyTheme()
    }

    private func applyCachedContent(to bar: HyprBarWindow) {
        guard let displayID = bar.displayID else {
            bar.updateActiveWindow(title: "", app: "")
            return
        }
        let activeWorkspace = workspaceManager.activeWorkspace(for: displayID)
        var content = displayStateCache.content(
            for: displayID,
            activeWorkspace: activeWorkspace
        )
        if let windowID = content.window.windowID,
           workspaceManager.workspaceID(for: windowID) != content.workspaceID {
            displayStateCache.removeWindow(windowID)
            content = displayStateCache.content(
                for: displayID,
                activeWorkspace: activeWorkspace
            )
        }
        bar.updateActiveWorkspace(content.workspace)
        bar.updateActiveWindow(title: content.window.title, app: content.window.appName)
    }

    private func willPresentPopover(from bar: HyprBarWindow) {
        guard let displayID = bar.displayID else { return }
        if let currentDisplayID = topology.popoverSession.displayID,
           currentDisplayID != displayID {
            barsByDisplayID[currentDisplayID]?.closeAllPopovers(animate: false)
        }
        topology.presentPopover(on: displayID)
    }

    private func didDismissPopover(from bar: HyprBarWindow) {
        guard let displayID = bar.displayID,
              topology.popoverSession.displayID == displayID,
              !bar.barView.hasOpenTopBarPopover else {
            return
        }
        topology.dismissPopover()
    }

    private static func registeredScreens(from screens: [NSScreen]) -> [RegisteredScreen] {
        var seen = Set<CGDirectDisplayID>()
        return screens.compactMap { screen in
            guard let displayID = screen.hyprDisplayID,
                  seen.insert(displayID).inserted else {
                return nil
            }
            return RegisteredScreen(
                displayID: displayID,
                screen: screen
            )
        }
    }
}

extension NSScreen {
    var hyprDisplayID: CGDirectDisplayID? {
        deviceDescription[
            NSDeviceDescriptionKey("NSScreenNumber")
        ] as? CGDirectDisplayID
    }
}
