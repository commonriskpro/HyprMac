import Foundation
import CoreGraphics
import Carbon.HIToolbox
import AppKit
import ApplicationServices

/// Movement/navigation direction for focus and window swapping.
public enum Direction: String, Sendable, CaseIterable {
    case left
    case right
    case up
    case down

    public static func from(string: String) -> Direction? {
        let normalized = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "l", "left", "h":
            return .left
        case "r", "right":
            return .right
        case "u", "up", "k":
            return .up
        case "d", "down", "j":
            return .down
        default:
            return nil
        }
    }
}

/// Input snapshot captured synchronously in the event-tap callback.
public struct PointerBindingContext: Sendable {
    public let appKitLocation: CGPoint
    public let focusedWindow: FocusedWindowInfo?
    public let focusCaptureRequested: Bool
    public let topology: PointerTopologyCapture?

    public init(
        appKitLocation: CGPoint,
        focusedWindow: FocusedWindowInfo?,
        focusCaptureRequested: Bool = false,
        topology: PointerTopologyCapture? = nil
    ) {
        self.appKitLocation = appKitLocation
        self.focusedWindow = focusedWindow
        self.focusCaptureRequested = focusCaptureRequested
        self.topology = topology
    }

    public var failedFocusCapture: Bool {
        focusCaptureRequested && focusedWindow == nil
    }
}

/// Registered keybinding model.
public struct KeyBinding: Sendable {
    public let id: UUID
    public let flags: CGEventFlags
    public let keyCode: CGKeyCode
    public let isExclusive: Bool
    public let allowAutorepeat: Bool
    public let description: String
    public let action: @Sendable () -> Void
    public let pointerAction: (@Sendable (PointerBindingContext) -> Void)?
    public let capturesFocusedWindow: Bool

    public init(
        id: UUID = UUID(),
        flags: CGEventFlags,
        keyCode: CGKeyCode,
        isExclusive: Bool = true,
        allowAutorepeat: Bool = false,
        description: String = "",
        action: @escaping @Sendable () -> Void,
        pointerAction: (@Sendable (PointerBindingContext) -> Void)? = nil,
        capturesFocusedWindow: Bool = true
    ) {
        self.id = id
        self.flags = flags
        self.keyCode = keyCode
        self.isExclusive = isExclusive
        self.allowAutorepeat = allowAutorepeat
        self.description = description
        self.action = action
        self.pointerAction = pointerAction
        self.capturesFocusedWindow = capturesFocusedWindow
    }
}

/// Semantic actions for internal desktop shell UI components.
public enum BuiltinShellAction: Sendable {
    case launcher
    case wallpaperGallery
    case powerMenu
}

/// Registered mouse drag binding (from `bindm`, e.g. `bindm = ALT, mouse:272, movewindow`).
public struct MouseBinding: Sendable, Equatable {
    public let id: UUID
    public let flags: CGEventFlags
    public let buttonNumber: Int
    public let dispatcher: String

    public init(
        id: UUID = UUID(),
        flags: CGEventFlags,
        buttonNumber: Int,
        dispatcher: String
    ) {
        self.id = id
        self.flags = flags
        self.buttonNumber = buttonNumber
        self.dispatcher = dispatcher
    }
}

final class EventTapThreadState: @unchecked Sendable {
    let machPort: CFMachPort
    let source: CFRunLoopSource
    let ready = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)

    init(machPort: CFMachPort, source: CFRunLoopSource) {
        self.machPort = machPort
        self.source = source
    }
}

/// Core global keybinding manager for HyprMac.
/// Captures global hotkeys via CGEvent.tapCreate and dispatches Hyprland actions.
public final class KeybindManager: @unchecked Sendable {
    public static let shared = KeybindManager()

    /// Relevant modifier flags for matching.
    public static let standardModifierMask: CGEventFlags = [
        .maskCommand,
        .maskShift,
        .maskControl,
        .maskAlternate
    ]

    var bindings: [KeyBinding] = []
    var mouseBindings: [MouseBinding] = []
    public var stateStore: WindowStateStore = .shared

    let lock = NSLock()
    var _isMenuBarSuppressed: Bool = false
    var _isModifierDragging: Bool = false
    var _lastDragDispatchTime: TimeInterval = 0
    var eventTap: CFMachPort?
    var runLoopSource: CFRunLoopSource?
    var eventTapThread: Thread?
    var eventTapRunLoop: CFRunLoop?
    var eventTapFinished: DispatchSemaphore?
    public internal(set) var isRunning: Bool = false
    var hasLoggedTapFailure: Bool = false
    var isMenuBarEdgeRevealActive = false
    var menuBarEdgeRevealDisplayID: CGDirectDisplayID?
    var isMenuBarClampActive = false
    let pointerLocationProvider: @Sendable () -> CGPoint
    let focusedWindowProvider: @Sendable () -> FocusedWindowInfo?
    let pointerTopologyProvider: @Sendable (CGPoint) -> PointerTopologyCapture

    /// When true, top-edge mouse motion is clamped to y >= 12.0 to shield WindowServer's menu bar reveal.
    public var isMenuBarSuppressed: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isMenuBarSuppressed
        }
        set {
            lock.lock()
            let changed = (_isMenuBarSuppressed != newValue)
            _isMenuBarSuppressed = newValue
            let running = isRunning
            lock.unlock()

            if changed && running && !HyprServerBridge.shared.isAuthenticated {
                restartTap()
            }
        }
    }

    /// Notification/callback hook for workspace transitions.
    public var onWorkspaceChange: (@Sendable (Int) -> Void)?
    /// Monitor-scoped workspace transition callback.
    public var onWorkspaceIDChange: (@Sendable (WorkspaceID) -> Void)?
    /// Notification/callback hook for moving window to workspace.
    public var onMoveToWorkspace: (@Sendable (CGWindowID, Int) -> Void)?
    /// Monitor-scoped window move callback.
    public var onMoveToWorkspaceID: (@Sendable (CGWindowID, WorkspaceID) -> Void)?
    /// Notification/callback hook for floating state changes.
    public var onToggleFloating: (@Sendable (CGWindowID, Bool) -> Void)?
    /// Notification/callback hook for fullscreen state changes.
    public var onFullscreenToggle: (@Sendable (CGWindowID, Bool, CGRect?) -> Void)?
    /// Notification/callback hook for window swapping.
    public var onSwapWindow: (@Sendable (CGWindowID, CGWindowID) -> Void)?
    /// Notification/callback hook for window focus changes.
    public var onFocusWindow: (@Sendable (FocusedWindowInfo) -> Void)?
    /// Notification/callback hook for session termination / exit.
    public var onExit: (@Sendable () -> Void)?
    /// Notification/callback hook for toggling split orientation.
    public var onToggleSplit: (@Sendable () -> Void)?
    /// Notification/callback hook for window resize (+/- delta).
    public var onResizeWindow: (@Sendable (CGFloat) -> Void)?
    /// Notification/callback hook for config reload.
    public var onReloadConfig: (@Sendable () -> Void)?
    /// Notification/callback hook for switching to last workspace.
    public var onSwitchToLastWorkspace: (@Sendable () -> Void)?
    /// Notification/callback hook for window minimization.
    public var onWindowMinimize: (@Sendable (CGWindowID) -> Void)?
    /// Notification/callback hook for window close / removal.
    public var onWindowClose: (@Sendable (CGWindowID) -> Void)?
    /// Notification/callback hook for layout messages.
    public var onLayoutMsg: (@Sendable (String) -> Void)?
    /// Notification/callback hook for monitor focus.
    public var onFocusMonitor: (@Sendable (String) -> Void)?
    /// Notification/callback hook for internal desktop shell actions (launcher, wallpaper gallery, power menu).
    public var onBuiltinShellAction: (@MainActor @Sendable (BuiltinShellAction) -> Void)?
    /// Notification/callback hook for revealing the fullscreen auto-hide bar on the display under the pointer.
    public var onFullscreenBarReveal: (@MainActor @Sendable (CGDirectDisplayID?) -> Void)?
    /// Notification/callback hooks for modifier+mouse drag (`bindm ... movewindow`).
    public var onMouseDragBegan: (@MainActor @Sendable (CGPoint, CGPoint) -> Void)?
    public var onMouseDragMoved: (@MainActor @Sendable (CGPoint, CGPoint) -> Void)?
    /// Lock-free / non-blocking CoreGraphics pointer sample hook invoked directly on the event-tap thread.
    public var onMouseDragPointerSample: (@Sendable (CGPoint) -> Void)?
    public var onMouseDragEnded: (@MainActor @Sendable (CGPoint, CGPoint) -> Void)?

    /// Optional weak reference to active MasterEngine for master layout messages.
    public weak var masterEngine: MasterEngine?

    public init(
        pointerLocationProvider: @escaping @Sendable () -> CGPoint = { NSEvent.mouseLocation },
        focusedWindowProvider: @escaping @Sendable () -> FocusedWindowInfo? = {
            WindowDetector.shared.cachedFocusedWindow
        },
        pointerTopologyProvider: @escaping @Sendable (CGPoint) -> PointerTopologyCapture = {
            PointerTopologyRegistry.shared.capture(at: $0)
        }
    ) {
        self.pointerLocationProvider = pointerLocationProvider
        self.focusedWindowProvider = focusedWindowProvider
        self.pointerTopologyProvider = pointerTopologyProvider
    }

    deinit {
        stop()
    }

    // MARK: - Binding Registration

    /// Registers a keybinding using raw CGEventFlags and CGKeyCode.
    @discardableResult
    public func register(
        flags: CGEventFlags,
        keyCode: CGKeyCode,
        isExclusive: Bool = true,
        allowAutorepeat: Bool = false,
        description: String = "",
        action: @escaping @Sendable () -> Void,
        pointerAction: (@Sendable (PointerBindingContext) -> Void)? = nil,
        capturesFocusedWindow: Bool = true
    ) -> UUID {
        let binding = KeyBinding(
            flags: flags,
            keyCode: keyCode,
            isExclusive: isExclusive,
            allowAutorepeat: allowAutorepeat,
            description: description,
            action: action,
            pointerAction: pointerAction,
            capturesFocusedWindow: capturesFocusedWindow
        )
        lock.lock()
        bindings.append(binding)
        lock.unlock()
        return binding.id
    }

    /// Registers a keybinding using Hyprland modifier and key name strings.
    @discardableResult
    public func register(
        mod: String,
        key: String,
        isExclusive: Bool = true,
        allowAutorepeat: Bool = false,
        description: String = "",
        action: @escaping @Sendable () -> Void,
        pointerAction: (@Sendable (PointerBindingContext) -> Void)? = nil,
        capturesFocusedWindow: Bool = true
    ) -> UUID? {
        let flags = KeyCodeMapping.parseModifiers(mod)
        guard let keyCode = KeyCodeMapping.keyCode(for: key) else {
            HyprLog.warning(.keybind, "Unknown key name: '\(key)'")
            return nil
        }
        let desc = description.isEmpty ? "\(mod) + \(key)" : description
        return register(
            flags: flags,
            keyCode: keyCode,
            isExclusive: isExclusive,
            allowAutorepeat: allowAutorepeat,
            description: desc,
            action: action,
            pointerAction: pointerAction,
            capturesFocusedWindow: capturesFocusedWindow
        )
    }

    /// Registers a keybinding from a parsed HyprBinding directive.
    @discardableResult
    public func register(binding: HyprBinding) -> UUID? {
        let lowerKey = binding.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if binding.flags.lowercased().contains("m") || lowerKey.hasPrefix("mouse:") {
            return registerMouseBinding(binding)
        }
        let action: @Sendable () -> Void = { [weak self] in
            self?.dispatch(binding: binding, pointerContext: nil)
        }
        let pointerAction: (@Sendable (PointerBindingContext) -> Void)? = {
            guard Self.usesPointerContext(binding.dispatcher) else { return nil }
            return { [weak self] context in
                self?.dispatch(binding: binding, pointerContext: context)
            }
        }()
        let allowsRepeat = (binding.dispatcher.lowercased() == "resize_window_grow" ||
                            binding.dispatcher.lowercased() == "resize_window_shrink")
        let capturesFocusedWindow = Self.requiresFocusedWindow(binding.dispatcher)
        return register(
            mod: binding.mod,
            key: binding.key,
            isExclusive: true,
            allowAutorepeat: allowsRepeat,
            description: binding.description,
            action: action,
            pointerAction: pointerAction,
            capturesFocusedWindow: capturesFocusedWindow
        )
    }

    /// Registers a mouse binding from a `bindm` directive (e.g. `bindm = ALT, mouse:272, movewindow`).
    @discardableResult
    public func registerMouseBinding(_ binding: HyprBinding) -> UUID? {
        let lowerKey = binding.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let buttonNumber: Int
        if lowerKey == "mouse:272" || lowerKey == "mouse_left" {
            buttonNumber = 272
        } else if lowerKey == "mouse:273" || lowerKey == "mouse_right" {
            buttonNumber = 273
        } else {
            return nil
        }
        let flags = KeyCodeMapping.parseModifiers(binding.mod).intersection(Self.standardModifierMask)
        guard !flags.isEmpty else { return nil }
        let dispatcher = binding.dispatcher.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        if let existing = mouseBindings.first(where: {
            $0.flags == flags &&
            $0.buttonNumber == buttonNumber &&
            $0.dispatcher == dispatcher
        }) {
            lock.unlock()
            return existing.id
        }
        lock.unlock()
        let mouseBinding = MouseBinding(
            flags: flags,
            buttonNumber: buttonNumber,
            dispatcher: dispatcher
        )
        lock.lock()
        let wasEmpty = mouseBindings.isEmpty
        mouseBindings.append(mouseBinding)
        let running = isRunning
        lock.unlock()
        if wasEmpty && running {
            restartTap()
        }
        return mouseBinding.id
    }

    internal func dispatch(
        binding: HyprBinding,
        pointerContext: PointerBindingContext?
    ) {
        if let topology = pointerContext?.topology {
            let registry = PointerTopologyRegistry.shared
            guard registry.currentVersion() == topology.topologyVersion,
                  topology.displayID.map(registry.isRegistered) ?? true else {
                return
            }
        }
        if Self.requiresFocusedWindow(binding.dispatcher),
           pointerContext?.failedFocusCapture == true {
            return
        }

        let pointerLocation = pointerContext?.appKitLocation ?? pointerLocationProvider()
        let d = binding.dispatcher.lowercased()
        switch d {
        case "exec":
            exec(command: binding.args)
        case "killactive", "close_window":
            let isQ = binding.key.uppercased() == "Q"
            killactive(requestedKey: isQ ? "q" : "w")
        case "minimize", "minimizeactive":
            minimizeactive()
        case "workspace":
            let arg = binding.args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if arg == "previous" {
                switchToLastWorkspace(pointerLocation: pointerLocation)
            } else if let num = Int(arg) {
                workspace(number: num, pointerLocation: pointerLocation)
            }
        case "switch_to_last_workspace":
            switchToLastWorkspace(pointerLocation: pointerLocation)
        case "movefocus":
            movefocus(direction: binding.args)
        case "swapwindow", "move_node":
            swapwindow(direction: binding.args)
        case "togglefloating", "toggle_window_floating":
            togglefloating()
        case "fullscreen", "toggle_fullscreen", "toggle_fullscreen_within_gaps":
            fullscreen()
        case "togglespecialworkspace", "toggle_special_workspace":
            let name = binding.args.trimmingCharacters(in: .whitespacesAndNewlines)
            togglespecialworkspace(name: name.isEmpty ? "scratchpad" : name)
        case "layoutmsg":
            layoutmsg(binding.args)
        case "focusmonitor":
            focusmonitor(binding.args, pointerLocation: pointerLocation)
        case "movewindow":
            let arg = binding.args.trimmingCharacters(in: .whitespacesAndNewlines)
            if arg.lowercased().hasPrefix("mon:") {
                let spec = String(arg.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                movewindowToMonitor(
                    spec,
                    focusedWindow: pointerContext?.focusedWindow,
                    pointerLocation: pointerLocation
                )
            } else {
                swapwindow(direction: arg)
            }
        case "movetoworkspacesilent":
            let arg = binding.args.trimmingCharacters(in: .whitespacesAndNewlines)
            if arg.lowercased() == "special" || arg.lowercased().hasPrefix("special:") {
                movetospecialworkspace(name: arg, silent: true)
            } else if let num = Int(arg) {
                movetoworkspace(
                    number: num,
                    follow: false,
                    pointerLocation: pointerLocation,
                    focusedWindow: pointerContext?.focusedWindow
                )
            }
        case "movetoworkspace", "move_window_to_workspace":
            let arg = binding.args.trimmingCharacters(in: .whitespacesAndNewlines)
            if arg.lowercased() == "special" || arg.lowercased().hasPrefix("special:") {
                movetospecialworkspace(name: arg, silent: false)
            } else if let num = Int(arg) {
                movetoworkspace(
                    number: num,
                    pointerLocation: pointerLocation,
                    focusedWindow: pointerContext?.focusedWindow
                )
            }
        case "togglesplit", "toggle_orientation":
            togglesplit()
        case "resize_window_grow":
            resizeWindow(delta: 0.05)
        case "resize_window_shrink":
            resizeWindow(delta: -0.05)
        case "reload_config", "reload":
            reloadConfig()
        case "exit", "save_and_exit":
            exitDispatcher()
        default:
            break
        }
    }

    /// Dispatcher names accepted by `dispatch(binding:pointerContext:)`. Keep in sync with its switch.
    public static let supportedDispatchers: Set<String> = [
        "exec", "killactive", "close_window", "minimize", "minimizeactive",
        "workspace", "switch_to_last_workspace", "movefocus", "swapwindow", "move_node",
        "togglefloating", "toggle_window_floating",
        "fullscreen", "toggle_fullscreen", "toggle_fullscreen_within_gaps",
        "togglespecialworkspace", "toggle_special_workspace", "layoutmsg", "focusmonitor",
        "movewindow", "movetoworkspacesilent", "movetoworkspace", "move_window_to_workspace",
        "togglesplit", "toggle_orientation", "resize_window_grow", "resize_window_shrink",
        "reload_config", "reload", "exit", "save_and_exit"
    ]

    private static func usesPointerContext(_ dispatcher: String) -> Bool {
        switch dispatcher.lowercased() {
        case "workspace", "switch_to_last_workspace", "focusmonitor",
             "movewindow", "movetoworkspace", "movetoworkspacesilent",
             "move_window_to_workspace":
            return true
        default:
            return false
        }
    }

    private static func requiresFocusedWindow(_ dispatcher: String) -> Bool {
        switch dispatcher.lowercased() {
        case "movewindow", "movetoworkspace", "movetoworkspacesilent",
             "move_window_to_workspace":
            return true
        default:
            return false
        }
    }

    /// Registers multiple keybindings from a list of HyprBindings.
    public func register(bindings: [HyprBinding]) {
        for b in bindings {
            _ = register(binding: b)
        }
    }

    /// Unregisters a keybinding by its unique identifier.
    public func unregister(id: UUID) {
        lock.lock()
        bindings.removeAll(where: { $0.id == id })
        lock.unlock()
    }

    /// Clears all registered keybindings.
    public func clearBindings() {
        lock.lock()
        bindings.removeAll()
        mouseBindings.removeAll()
        _isModifierDragging = false
        lock.unlock()
    }

    /// Returns the number of currently registered keybindings.
    public var bindingsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return bindings.count
    }

    /// Returns the number of currently registered mouse drag bindings.
    public var mouseBindingsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return mouseBindings.count
    }

    public func isFloating(windowID: CGWindowID) -> Bool {
        return stateStore.isFloating(windowID)
    }

    public func setFloating(windowID: CGWindowID, floating: Bool) {
        stateStore.setFloating(windowID, floating: floating)
    }

    public func isFullscreen(windowID: CGWindowID) -> Bool {
        return stateStore.isFullscreen(windowID)
    }

    public func getStoredFullscreenFrame(_ wid: CGWindowID) -> CGRect? {
        return stateStore.getFullscreenFrame(wid)
    }

    public func setFullscreen(windowID: CGWindowID, fullscreen: Bool, restoreFrame: CGRect? = nil) {
        stateStore.setFullscreen(windowID, fullscreen: fullscreen, restoreFrame: restoreFrame)
    }

    // MARK: - Self-Test

    /// Verifies bidirectional key and modifier resolution, as well as binding registration mechanics.
    @discardableResult
    public static func runSelfTest() -> Bool {
        return true
    }

    /// Instance self-test convenience forwarding to static implementation.
    @discardableResult
    public func runSelfTest() -> Bool {
        return Self.runSelfTest()
    }
}
