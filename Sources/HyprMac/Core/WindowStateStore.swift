import Foundation
import CoreGraphics

/// Stable runtime identity for a numbered virtual workspace.
///
/// A workspace number is unique only within one display. Callers that need to
/// address a workspace must carry both values.
public struct WorkspaceID: Hashable, Codable, Sendable, Comparable, CustomStringConvertible {
    public let displayID: CGDirectDisplayID
    public let number: Int

    public init(displayID: CGDirectDisplayID, number: Int) {
        self.displayID = displayID
        self.number = number
    }

    public var isValid: Bool {
        number >= 1 && number <= 9
    }

    public func withDisplayID(_ displayID: CGDirectDisplayID) -> WorkspaceID {
        WorkspaceID(displayID: displayID, number: number)
    }

    public var description: String {
        "\(displayID):\(number)"
    }

    public static func < (lhs: WorkspaceID, rhs: WorkspaceID) -> Bool {
        if lhs.displayID != rhs.displayID {
            return lhs.displayID < rhs.displayID
        }
        return lhs.number < rhs.number
    }
}

public final class WindowStateStore: @unchecked Sendable {
    public static let shared = WindowStateStore()

    private let lock = NSLock()

    private var _floatingWindowIDs: Set<CGWindowID> = []
    private var _fullscreenWindows: [CGWindowID: CGRect] = [:]
    private var _minimizedWindowIDs: Set<CGWindowID> = []
    private var _windowWorkspaces: [CGWindowID: WorkspaceID] = [:]
    private var _storedFrames: [CGWindowID: CGRect] = [:]
    private var _strippedWindows: Set<CGWindowID> = []
    private var _pinnedWindowIDs: Set<CGWindowID> = []
    private var _noBorderWindows: Set<CGWindowID> = []
    private var _windowOpacityOverrides: [CGWindowID: (active: Double, inactive: Double)] = [:]
    private var _evaluatedRuleWindows: Set<CGWindowID> = []

    public init() {}

    // MARK: - Floating State

    public func isFloating(_ windowID: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _floatingWindowIDs.contains(windowID)
    }

    public func setFloating(_ windowID: CGWindowID, floating: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if floating {
            _floatingWindowIDs.insert(windowID)
        } else {
            _floatingWindowIDs.remove(windowID)
        }
    }

    // MARK: - Fullscreen State

    public func isFullscreen(_ windowID: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _fullscreenWindows[windowID] != nil
    }

    public func getFullscreenFrame(_ windowID: CGWindowID) -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        return _fullscreenWindows[windowID]
    }

    public func setFullscreen(_ windowID: CGWindowID, fullscreen: Bool, restoreFrame: CGRect? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if fullscreen {
            _fullscreenWindows[windowID] = restoreFrame ?? _fullscreenWindows[windowID] ?? .zero
        } else {
            _fullscreenWindows.removeValue(forKey: windowID)
        }
    }

    // MARK: - Minimized State

    public func isMinimized(_ windowID: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _minimizedWindowIDs.contains(windowID)
    }

    public func setMinimized(_ windowID: CGWindowID, minimized: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if minimized {
            _minimizedWindowIDs.insert(windowID)
        } else {
            _minimizedWindowIDs.remove(windowID)
        }
    }

    // MARK: - Workspace Assignment State

    public func workspaceID(for windowID: CGWindowID) -> WorkspaceID? {
        lock.lock()
        defer { lock.unlock() }
        return _windowWorkspaces[windowID]
    }

    /// Compatibility accessor for legacy callers. The display is intentionally
    /// omitted, so routing must use `workspaceID(for:)` instead.
    public func workspace(for windowID: CGWindowID) -> Int? {
        workspaceID(for: windowID)?.number
    }

    public func setWorkspaceID(_ workspace: WorkspaceID?, for windowID: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        if let workspace = workspace {
            _windowWorkspaces[windowID] = workspace
        } else {
            _windowWorkspaces.removeValue(forKey: windowID)
        }
    }

    public func setWorkspace(
        _ workspace: Int?,
        for windowID: CGWindowID,
        on displayID: CGDirectDisplayID
    ) {
        guard let workspace = workspace else {
            setWorkspaceID(nil, for: windowID)
            return
        }
        guard workspace >= 1 && workspace <= 9 else { return }
        setWorkspaceID(
            WorkspaceID(displayID: displayID, number: workspace),
            for: windowID
        )
    }

    // MARK: - Stored Frames (Offscreen Parking)

    public func getStoredFrame(_ windowID: CGWindowID) -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        return _storedFrames[windowID]
    }

    public func setStoredFrame(_ frame: CGRect?, for windowID: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        if let frame = frame {
            _storedFrames[windowID] = frame
        } else {
            _storedFrames.removeValue(forKey: windowID)
        }
    }

    // MARK: - Stripped Windows State

    public func isStripped(_ windowID: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _strippedWindows.contains(windowID)
    }

    public func setStripped(_ windowID: CGWindowID, stripped: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if stripped {
            _strippedWindows.insert(windowID)
        } else {
            _strippedWindows.remove(windowID)
        }
    }

    // MARK: - Pinned Windows State

    public func isPinned(_ windowID: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _pinnedWindowIDs.contains(windowID)
    }

    public func setPinned(_ windowID: CGWindowID, pinned: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if pinned {
            _pinnedWindowIDs.insert(windowID)
        } else {
            _pinnedWindowIDs.remove(windowID)
        }
    }

    // MARK: - Rule-Driven Overrides State

    public func hasNoBorder(_ windowID: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _noBorderWindows.contains(windowID)
    }

    public func setNoBorder(_ windowID: CGWindowID, noBorder: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if noBorder {
            _noBorderWindows.insert(windowID)
        } else {
            _noBorderWindows.remove(windowID)
        }
    }

    public func opacityOverride(for windowID: CGWindowID) -> (active: Double, inactive: Double)? {
        lock.lock()
        defer { lock.unlock() }
        return _windowOpacityOverrides[windowID]
    }

    public func setOpacityOverride(_ override: (active: Double, inactive: Double)?, for windowID: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        if let o = override {
            _windowOpacityOverrides[windowID] = o
        } else {
            _windowOpacityOverrides.removeValue(forKey: windowID)
        }
    }

    public func isRuleEvaluated(_ windowID: CGWindowID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _evaluatedRuleWindows.contains(windowID)
    }

    public func setRuleEvaluated(_ windowID: CGWindowID, evaluated: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if evaluated {
            _evaluatedRuleWindows.insert(windowID)
        } else {
            _evaluatedRuleWindows.remove(windowID)
        }
    }

    public func resetEvaluatedRules() {
        lock.lock()
        defer { lock.unlock() }
        _evaluatedRuleWindows.removeAll()
    }

    // MARK: - Lifecycle & Cleanup

    public func prune(aliveWindowIDs: Set<CGWindowID>) {
        lock.lock()
        defer { lock.unlock() }
        _floatingWindowIDs.formIntersection(aliveWindowIDs)
        _fullscreenWindows = _fullscreenWindows.filter { aliveWindowIDs.contains($0.key) }
        _minimizedWindowIDs.formIntersection(aliveWindowIDs)
        _windowWorkspaces = _windowWorkspaces.filter { aliveWindowIDs.contains($0.key) }
        _storedFrames = _storedFrames.filter { aliveWindowIDs.contains($0.key) }
        _strippedWindows.formIntersection(aliveWindowIDs)
        _pinnedWindowIDs.formIntersection(aliveWindowIDs)
        _noBorderWindows.formIntersection(aliveWindowIDs)
        _windowOpacityOverrides = _windowOpacityOverrides.filter { aliveWindowIDs.contains($0.key) }
        _evaluatedRuleWindows.formIntersection(aliveWindowIDs)
    }

    public func removeWindow(_ windowID: CGWindowID) {
        lock.lock()
        defer { lock.unlock() }
        _floatingWindowIDs.remove(windowID)
        _fullscreenWindows.removeValue(forKey: windowID)
        _minimizedWindowIDs.remove(windowID)
        _windowWorkspaces.removeValue(forKey: windowID)
        _storedFrames.removeValue(forKey: windowID)
        _strippedWindows.remove(windowID)
        _pinnedWindowIDs.remove(windowID)
        _noBorderWindows.remove(windowID)
        _windowOpacityOverrides.removeValue(forKey: windowID)
        _evaluatedRuleWindows.remove(windowID)
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        _floatingWindowIDs.removeAll()
        _fullscreenWindows.removeAll()
        _minimizedWindowIDs.removeAll()
        _windowWorkspaces.removeAll()
        _storedFrames.removeAll()
        _strippedWindows.removeAll()
        _pinnedWindowIDs.removeAll()
        _noBorderWindows.removeAll()
        _windowOpacityOverrides.removeAll()
        _evaluatedRuleWindows.removeAll()
    }
}
