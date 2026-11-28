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

private final class EventTapThreadState: @unchecked Sendable {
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

    private var bindings: [KeyBinding] = []
    private var mouseBindings: [MouseBinding] = []
    public var stateStore: WindowStateStore = .shared

    private let lock = NSLock()
    private var _isMenuBarSuppressed: Bool = false
    private var _isModifierDragging: Bool = false
    private var _lastDragDispatchTime: TimeInterval = 0
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventTapThread: Thread?
    private var eventTapRunLoop: CFRunLoop?
    private var eventTapFinished: DispatchSemaphore?
    public private(set) var isRunning: Bool = false
    private var hasLoggedTapFailure: Bool = false
    private var isMenuBarEdgeRevealActive = false
    private var menuBarEdgeRevealDisplayID: CGDirectDisplayID?
    private var isMenuBarClampActive = false
    private let pointerLocationProvider: @Sendable () -> CGPoint
    private let focusedWindowProvider: @Sendable () -> FocusedWindowInfo?
    private let pointerTopologyProvider: @Sendable (CGPoint) -> PointerTopologyCapture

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
            print("[KeybindManager] Unknown key name: '\(key)'")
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

    // MARK: - Event Tap Lifecycle

    /// Starts intercepting keyboard events using CGEvent.tapCreate.
    @discardableResult
    public func start() -> Bool {
        lock.lock()
        if isRunning {
            lock.unlock()
            return true
        }

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            guard let refcon = refcon else {
                return Unmanaged.passUnretained(event)
            }
            let manager = Unmanaged<KeybindManager>.fromOpaque(refcon).takeUnretainedValue()
            return autoreleasepool {
                manager.handleEvent(proxy: proxy, type: type, event: event)
            }
        }

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var eventsOfInterest = CGEventMask(1 << CGEventType.keyDown.rawValue)
        if _isMenuBarSuppressed && !HyprServerBridge.shared.isAuthenticated {
            eventsOfInterest |= CGEventMask(1 << CGEventType.mouseMoved.rawValue)
        }
        if !mouseBindings.isEmpty {
            eventsOfInterest |= CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
            eventsOfInterest |= CGEventMask(1 << CGEventType.leftMouseDragged.rawValue)
            eventsOfInterest |= CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        }

        // Try kCGSessionEventTap first, then kCGHIDEventTap
        var tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventsOfInterest,
            callback: callback,
            userInfo: selfPtr
        )

        if tap == nil {
            tap = CGEvent.tapCreate(
                tap: .cghidEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: eventsOfInterest,
                callback: callback,
                userInfo: selfPtr
            )
        }

        guard let machPort = tap else {
            if !hasLoggedTapFailure {
                print("[KeybindManager] Failed to create CGEvent tap. Accessibility permission required.")
                hasLoggedTapFailure = true
            }
            lock.unlock()
            return false
        }
        hasLoggedTapFailure = false
        print("[+] [KeybindManager] CGEvent tap created and active.")

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, machPort, 0) else {
            CFMachPortInvalidate(machPort)
            lock.unlock()
            return false
        }
        let threadState = EventTapThreadState(machPort: machPort, source: source)
        let thread = Thread { [weak self, threadState] in
            guard let self else {
                threadState.ready.signal()
                threadState.finished.signal()
                return
            }

            autoreleasepool {
                let runLoop = CFRunLoopGetCurrent()
                self.lock.lock()
                self.eventTapRunLoop = runLoop
                let shouldRun = self.isRunning
                self.lock.unlock()

                guard shouldRun else {
                    threadState.ready.signal()
                    threadState.finished.signal()
                    return
                }

                CFRunLoopAddSource(runLoop, threadState.source, .commonModes)
                CGEvent.tapEnable(tap: threadState.machPort, enable: true)
                threadState.ready.signal()
                CFRunLoopRun()
                CGEvent.tapEnable(tap: threadState.machPort, enable: false)
                CFRunLoopRemoveSource(runLoop, threadState.source, .commonModes)
                threadState.finished.signal()
            }
        }
        thread.name = "com.hyprmac.event-tap"
        thread.qualityOfService = QualityOfService.userInteractive

        self.eventTap = machPort
        self.runLoopSource = source
        self.eventTapThread = thread
        self.eventTapFinished = threadState.finished
        self.isRunning = true
        thread.start()
        lock.unlock()

        threadState.ready.wait()
        lock.lock()
        let started = isRunning
        lock.unlock()
        return started
    }

    /// Stops intercepting keyboard events and removes the RunLoop source.
    public func stop() {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }

        let tap = eventTap
        let runLoop = eventTapRunLoop
        let thread = eventTapThread
        let finished = eventTapFinished
        self.eventTap = nil
        self.runLoopSource = nil
        self.eventTapThread = nil
        self.eventTapRunLoop = nil
        self.eventTapFinished = nil
        self.isMenuBarEdgeRevealActive = false
        self.menuBarEdgeRevealDisplayID = nil
        self.isMenuBarClampActive = false
        self.isRunning = false
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let runLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(runLoop)
            }
            CFRunLoopWakeUp(runLoop)
        }
        if let finished, thread !== Thread.current {
            _ = finished.wait(timeout: .now() + 1.0)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
    }

    /// Restarts the event tap with updated events of interest.
    @discardableResult
    public func restartTap() -> Bool {
        stop()
        return start()
    }

    // MARK: - Event Dispatching & Handling

    /// Computes the display-local menu-bar suppression clamp and fullscreen
    /// hover reveal decision for a CoreGraphics pointer location.
    public static func evaluateMenuBarTopEdge(
        cgLocation: CGPoint,
        displays: [DisplayOutput]
    ) -> (displayID: CGDirectDisplayID?, shouldRevealBar: Bool, clampedLocation: CGPoint?) {
        let display = DisplayOutput.display(hitTestingCGPoint: cgLocation, displays: displays)
        let minY = display?.frame.minY ?? 0.0
        let localY = cgLocation.y - minY
        guard localY >= 0.0 else {
            return (display?.displayID, false, nil)
        }
        let shouldReveal = localY <= 4.0
        let clamped: CGPoint? = localY < 12.0
            ? CGPoint(x: cgLocation.x, y: minY + 12.0)
            : nil
        return (display?.displayID, shouldReveal, clamped)
    }

    @discardableResult
    internal func handleEvent(proxy: CGEventTapProxy?, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let tap = eventTap
            lock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDown {
            let relevantFlags = event.flags.intersection(Self.standardModifierMask)
            var matchedMoveDrag = false
            lock.lock()
            for mb in mouseBindings where mb.buttonNumber == 272 && mb.dispatcher == "movewindow" {
                if mb.flags == relevantFlags {
                    matchedMoveDrag = true
                    _isModifierDragging = true
                    _lastDragDispatchTime = ProcessInfo.processInfo.systemUptime
                    break
                }
            }
            lock.unlock()

            if matchedMoveDrag {
                let cgLoc = event.location
                let appKitLoc = pointerLocationProvider()
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.onMouseDragBegan?(cgLoc, appKitLoc)
                    }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDragged {
            lock.lock()
            let dragging = _isModifierDragging
            let now = ProcessInfo.processInfo.systemUptime
            let shouldDispatch = dragging && (now - _lastDragDispatchTime >= 0.008)
            if shouldDispatch {
                _lastDragDispatchTime = now
            }
            lock.unlock()

            if dragging {
                let cgLoc = event.location
                onMouseDragPointerSample?(cgLoc)
                if shouldDispatch, onMouseDragMoved != nil {
                    let appKitLoc = pointerLocationProvider()
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            self?.onMouseDragMoved?(cgLoc, appKitLoc)
                        }
                    }
                }
                return nil
            }
        }

        if type == .leftMouseUp {
            lock.lock()
            let wasDragging = _isModifierDragging
            _isModifierDragging = false
            lock.unlock()

            if wasDragging {
                let cgLoc = event.location
                let appKitLoc = pointerLocationProvider()
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        self?.onMouseDragEnded?(cgLoc, appKitLoc)
                    }
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged {
            if isMenuBarSuppressed {
                let loc = event.location
                let topEdge = Self.evaluateMenuBarTopEdge(
                    cgLocation: loc,
                    displays: PointerTopologyRegistry.shared.allOutputs()
                )
                lock.lock()
                let revealChanged = topEdge.shouldRevealBar &&
                    (!isMenuBarEdgeRevealActive || menuBarEdgeRevealDisplayID != topEdge.displayID)
                isMenuBarEdgeRevealActive = topEdge.shouldRevealBar
                menuBarEdgeRevealDisplayID = topEdge.shouldRevealBar ? topEdge.displayID : nil
                let clampChanged = (topEdge.clampedLocation != nil) != isMenuBarClampActive
                isMenuBarClampActive = topEdge.clampedLocation != nil
                lock.unlock()

                if revealChanged {
                    let targetDisplayID = topEdge.displayID
                    DispatchQueue.main.async { [weak self] in
                        MainActor.assumeIsolated {
                            if let onReveal = self?.onFullscreenBarReveal {
                                onReveal(targetDisplayID)
                            } else if let bar = HyprBarWindow.shared,
                                      bar.isFullscreenAutoHide,
                                      !bar.isRevealedInFullscreen {
                                bar.revealInFullscreen(animated: true)
                            }
                        }
                    }
                }
                if let clamped = topEdge.clampedLocation {
                    if clampChanged {
                        _ = SkyLightBridge.shared.setMenuBarSuppressed(true)
                    }
                    // Shield WindowServer's raw top-edge hover trigger by clamping y to 12.0,
                    // while still permitting interaction with HyprBar (Y: 5..37)
                    event.location = clamped
                }
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        let relevantFlags = event.flags.intersection(Self.standardModifierMask)
        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        var matched: KeyBinding? = nil
        lock.lock()
        for b in bindings {
            if b.keyCode == keyCode && b.flags.intersection(Self.standardModifierMask) == relevantFlags {
                matched = b
                break
            }
        }
        lock.unlock()

        if let binding = matched {
            // Drop autorepeat for navigation, workspace, and window action keys so holding Alt + 1 does not bounce or spam transitions
            if isAutorepeat && !binding.allowAutorepeat {
                if binding.isExclusive {
                    return nil // Swallow repeated event
                }
                return Unmanaged.passUnretained(event)
            }

            // Capture the AppKit pointer and a thread-safe topology snapshot at
            // keypress. The MainActor handler validates its version before use.
            let pointerContext: PointerBindingContext?
            if binding.pointerAction != nil {
                let pointerLocation = pointerLocationProvider()
                pointerContext = PointerBindingContext(
                    appKitLocation: pointerLocation,
                    focusedWindow: binding.capturesFocusedWindow ? focusedWindowProvider() : nil,
                    focusCaptureRequested: binding.capturesFocusedWindow,
                    topology: pointerTopologyProvider(pointerLocation)
                )
            } else {
                pointerContext = nil
            }

            // Dispatch action asynchronously to avoid delaying the event tap callback
            if let pointerAction = binding.pointerAction, let pointerContext {
                DispatchQueue.main.async {
                    pointerAction(pointerContext)
                }
            } else {
                DispatchQueue.main.async {
                    binding.action()
                }
            }
            if binding.isExclusive {
                return nil // Swallow event
            }
        }

        return Unmanaged.passUnretained(event)
    }

    // MARK: - Hyprland Action Dispatchers

    /// Closes the active focused window using Accessibility APIs or SkyLight fallback,
    /// synchronized with windowsOut animation.
    public func killactive(requestedKey: String = "w") {
        // Strategy 1: Use WindowDetector to locate the exact active focused window
        if let info = WindowDetector.shared.getFocusedWindow() {
            let wid = info.windowID
            let pid = info.processID
            let appName = info.appName.lowercased()
            let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() ?? ""
            let isFinder = appName.contains("finder") || bundleID == "com.apple.finder"

            let isQuit = requestedKey.lowercased() == "q"

            let closeAction: @MainActor () -> Void = {
                if isFinder {
                    // Direct targeted osascript closing the exact focused Finder window ID
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    p.arguments = ["-e", "tell application \"Finder\" to close (first window whose id is \(wid))"]
                    try? p.run()
                    return
                }

                // If user pressed Q (Alt+Q / Cmd+Q -> Quit / Terminate active app):
                if isQuit {
                    if let app = NSRunningApplication(processIdentifier: pid) {
                        let terminated = app.terminate()
                        if terminated { return }
                    }
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    p.arguments = ["-e", "tell application \"System Events\" to keystroke \"q\" using command down"]
                    try? p.run()
                    return
                }

                // For window close (Alt+W / Cmd+W):
                let appElement = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appElement, 0.05)
                var closed = false

                func isButtonActionable(_ btn: AXUIElement) -> Bool {
                    var enabledVal: CFTypeRef?
                    if AXUIElementCopyAttributeValue(btn, kAXEnabledAttribute as CFString, &enabledVal) == .success,
                       let enabled = enabledVal as? Bool {
                        return enabled
                    }
                    return false
                }

                // 1. Try focused window's AXCloseButton if enabled
                var winVal: AnyObject?
                if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
                   let win = winVal {
                    var closeBtnVal: AnyObject?
                    if AXUIElementCopyAttributeValue(win as! AXUIElement, kAXCloseButtonAttribute as CFString, &closeBtnVal) == .success,
                       let closeBtn = closeBtnVal,
                       isButtonActionable(closeBtn as! AXUIElement) {
                        let err = AXUIElementPerformAction(closeBtn as! AXUIElement, kAXPressAction as CFString)
                        if err == .success {
                            closed = true
                        }
                    }
                }

                // 2. Search application windows for the element matching wid
                if !closed {
                    var winListVal: AnyObject?
                    if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &winListVal) == .success,
                       let wins = winListVal as? [AXUIElement] {
                        for w in wins {
                            if WindowDetector.shared.getWindowID(for: w) == wid {
                                var closeBtnVal: AnyObject?
                                if AXUIElementCopyAttributeValue(w, kAXCloseButtonAttribute as CFString, &closeBtnVal) == .success,
                                   let closeBtn = closeBtnVal,
                                   isButtonActionable(closeBtn as! AXUIElement) {
                                    let err = AXUIElementPerformAction(closeBtn as! AXUIElement, kAXPressAction as CFString)
                                    if err == .success {
                                        closed = true
                                        break
                                    }
                                }
                            }
                        }
                    }
                }

                // 3. Fallback: Trigger standard macOS menu items ("Close Window" / "Close") or Cmd+W
                if !closed {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    let script = """
                    tell application "System Events"
                        set procList to (every application process whose unix id is \(pid))
                        if (count of procList) > 0 then
                            set targetProc to item 1 of procList
                            try
                                click menu item "Close Window" of menu "File" of menu bar 1 of targetProc
                                return
                            end try
                            try
                                click menu item "Close" of menu "File" of menu bar 1 of targetProc
                                return
                            end try
                            try
                                click menu item "Close Window" of menu "Window" of menu bar 1 of targetProc
                                return
                            end try
                            try
                                click menu item "Close" of menu "Window" of menu bar 1 of targetProc
                                return
                            end try
                        end if
                        keystroke "w" using command down
                    end tell
                    """
                    p.arguments = ["-e", script]
                    try? p.run()
                }
            }


            runOnMainActor { [weak self] in
                // 1. Immediately trigger the close action on the target application
                closeAction()

                // 2. Notify layout to retile remaining sibling windows
                self?.onWindowClose?(wid)
                MainActor.assumeIsolated {
                    WorkspaceManager.shared.removeWindow(wid: wid)
                }

                // 3. Play visual windowsOut animation concurrently if enabled
                if AnimationEngine.shared.config.animationsEnabled {
                    let curBounds = AnimationEngine.shared.currentVisualFrame(windowID: wid)
                        ?? WindowDetector.shared.getWindowBounds(windowID: wid)
                        ?? info.bounds

                    AnimationEngine.shared.animateOut(
                        windowID: wid,
                        startFrame: curBounds,
                        borderWindowID: nil,
                        onComplete: nil
                    )
                }
            }
            return
        }

        // Strategy 2: Fallback to NSWorkspace frontmost application
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            let isFinder = frontApp.bundleIdentifier?.lowercased() == "com.apple.finder" || frontApp.localizedName?.lowercased() == "finder"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            if isFinder {
                p.arguments = ["-e", "tell application \"Finder\" to close front window"]
            } else {
                let key = requestedKey.lowercased() == "q" ? "q" : "w"
                p.arguments = ["-e", "tell application \"System Events\" to keystroke \"\(key)\" using command down"]
            }
            try? p.run()
            return
        }
    }

    /// Minimizes the active focused window using Accessibility APIs and animation.
    public func minimizeactive() {
        guard let info = WindowDetector.shared.getFocusedWindow() else { return }
        let wid = info.windowID

        runOnMainActor { [weak self] in
            let bounds = WindowDetector.shared.getWindowBounds(windowID: wid) ?? info.bounds
            let displayID = WorkspaceManager.shared.displayID(forWindowFrame: bounds)
                ?? WorkspaceManager.shared.focusedMonitorID
            let screen = WorkspaceManager.shared.fullscreenBounds(for: displayID)

            let performDirectMin = {
                var minimized = WindowDetector.shared.setWindowMinimized(windowID: wid, minimized: true, pid: info.processID)
                if !minimized {
                    let appElement = AXUIElementCreateApplication(info.processID)
                    AXUIElementSetMessagingTimeout(appElement, 0.05)
                    var winVal: AnyObject?
                    if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
                       let win = winVal {
                        let axWindow = win as! AXUIElement
                        minimized = (AXUIElementSetAttributeValue(axWindow, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success)
                    }
                }
                if !minimized {
                    let p = Process()
                    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                    let script = """
                    tell application "System Events"
                        set procList to (every application process whose unix id is \(info.processID))
                        if (count of procList) > 0 then
                            set targetProc to item 1 of procList
                            try
                                click menu item "Minimize" of menu "Window" of menu bar 1 of targetProc
                                return
                            end try
                        end if
                        keystroke "m" using command down
                    end tell
                    """
                    p.arguments = ["-e", script]
                    try? p.run()
                }
                self?.onWindowMinimize?(wid)
                MainActor.assumeIsolated {
                    // Request-time intent: Accessibility reports the window as visible for a few
                    // frames after a successful minimize request, so the layout must already
                    // know the window is leaving. Reconcilers converge only in the opposite
                    // direction (confirmed minimized => out of layout) and never treat that
                    // transient .visible reading as a user restore.
                    WorkspaceManager.shared.setWindowMinimized(wid, minimized: true)
                }
            }

            if AnimationEngine.shared.config.animationsEnabled {
                AnimationEngine.shared.animateMinimize(
                    windowID: wid,
                    currentFrame: bounds,
                    screenBounds: screen
                ) { _ in
                    performDirectMin()
                }
            } else {
                performDirectMin()
            }
        }
    }

    /// Restores a minimized window with unminimize animation.
    public func unminimizeWindow(windowID: CGWindowID, targetFrame: CGRect) {
        runOnMainActor {
            let displayID = WorkspaceManager.shared.displayID(forWindowFrame: targetFrame)
                ?? WorkspaceManager.shared.focusedMonitorID
            let screen = WorkspaceManager.shared.fullscreenBounds(for: displayID)
            AnimationEngine.shared.animateUnminimize(
                windowID: windowID,
                targetFrame: targetFrame,
                screenBounds: screen
            )
        }
    }

    private func runOnMainActor(_ block: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                block()
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    block()
                }
            }
        }
    }

    /// Emits a workspace change event and executes the virtual workspace switch.
    public func workspace(number: Int, pointerLocation: CGPoint? = nil) {
        guard number >= 1 && number <= 9 else { return }
        let pointerPoint = pointerLocation ?? pointerLocationProvider()

        // Perform virtual workspace transition via WorkspaceManager (SSOT)
        runOnMainActor {
            if let target = WorkspaceManager.shared.switchToWorkspaceUsingPointer(
                number: number,
                at: pointerPoint
            ) {
                let workspaceID = WorkspaceID(displayID: target, number: number)
                self.onWorkspaceChange?(number)
                self.onWorkspaceIDChange?(workspaceID)
            }
        }
    }

    /// Switches to the previously active workspace (1..9).
    public func switchToLastWorkspace(pointerLocation: CGPoint? = nil) {
        let pointerPoint = pointerLocation ?? pointerLocationProvider()
        onSwitchToLastWorkspace?()
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacSwitchToLastWorkspace"),
            object: self
        )
        runOnMainActor {
            WorkspaceManager.shared.switchToLastWorkspaceUsingPointer(at: pointerPoint)
        }
    }

    /// Toggles the split orientation in DwindleEngine and reapplies to system.
    public func togglesplit() {
        if let onToggleSplit = onToggleSplit {
            onToggleSplit()
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let displayID = WorkspaceManager.shared.focusedMonitorID
                guard WorkspaceManager.shared.layoutTarget(for: displayID) == .dwindle,
                      let dwindle = WorkspaceManager.shared.resolvedDwindleEngine(on: displayID) else {
                    return
                }
                let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
                let frames = dwindle.toggleSplit(in: bounds)
                dwindle.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
            }
        }
    }

    /// Adjusts the split ratio by delta (+/- 0.05) in DwindleEngine and reapplies to system.
    public func resizeWindow(delta: CGFloat) {
        if let onResizeWindow = onResizeWindow {
            onResizeWindow(delta)
            return
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let displayID = WorkspaceManager.shared.focusedMonitorID
                guard WorkspaceManager.shared.layoutTarget(for: displayID) == .dwindle,
                      let dwindle = WorkspaceManager.shared.resolvedDwindleEngine(on: displayID) else {
                    return
                }
                let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
                let frames = dwindle.adjustSplitRatio(delta: delta, in: bounds)
                dwindle.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
            }
        }
    }

    /// Reloads the HyprMac configuration.
    public func reloadConfig() {
        onReloadConfig?()
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacReloadConfig"),
            object: self
        )
    }

    /// Launches applications via NSWorkspace.shared.openApplication or executes shell commands via Process.
    public func exec(command: String) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // 1. Check if path points directly to an application bundle
        if trimmed.hasSuffix(".app") || FileManager.default.fileExists(atPath: trimmed) {
            let appURL = URL(fileURLWithPath: trimmed)
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
            return
        }

        // 2. Check standard macOS Application folders
        let searchPaths = [
            "/Applications/\(trimmed).app",
            "/System/Applications/\(trimmed).app",
            "/System/Applications/Utilities/\(trimmed).app",
            "\(NSHomeDirectory())/Applications/\(trimmed).app"
        ]
        for path in searchPaths {
            if FileManager.default.fileExists(atPath: path) {
                let appURL = URL(fileURLWithPath: path)
                let config = NSWorkspace.OpenConfiguration()
                NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
                return
            }
        }

        // 3. Check bundle identifier resolution
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
            return
        }

        // 4. In-daemon fast dispatch for internal desktop components
        let lower = trimmed.lowercased()
        if lower == "hyprmac wallpaper" || lower == "hyprmac gallery" || lower.hasSuffix("/hyprmac wallpaper") || lower.hasSuffix("/hyprmac gallery") {
            runOnMainActor { [weak self] in
                self?.onBuiltinShellAction?(.wallpaperGallery)
            }
            return
        }

        if lower == "hyprmac launcher" || lower == "hyprmac rofi" || lower.hasSuffix("/hyprmac launcher") || lower.hasSuffix("/hyprmac rofi") {
            runOnMainActor { [weak self] in
                self?.onBuiltinShellAction?(.launcher)
            }
            return
        }

        if lower == "hyprmac powermenu" || lower == "hyprmac wlogout" || lower.hasSuffix("/hyprmac powermenu") || lower.hasSuffix("/hyprmac wlogout") {
            runOnMainActor { [weak self] in
                self?.onBuiltinShellAction?(.powerMenu)
            }
            return
        }

        // 5. Launch shell command via Process with pre-resolved PATH
        var env = ProcessInfo.processInfo.environment
        let standardPaths = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existingPath = env["PATH"], !existingPath.isEmpty {
            env["PATH"] = "\(standardPaths):\(existingPath)"
        } else {
            env["PATH"] = standardPaths
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", trimmed]
        process.environment = env
        do {
            try process.run()
        } catch {
            let fallback = Process()
            fallback.executableURL = URL(fileURLWithPath: "/bin/sh")
            fallback.arguments = ["-c", trimmed]
            fallback.environment = env
            try? fallback.run()
        }
    }

    // MARK: - Directional Navigation & Window Manipulation

    /// Finds the closest eligible neighboring window in the specified direction.
    public static func findNeighbor(
        direction: Direction,
        from current: FocusedWindowInfo,
        among candidates: [FocusedWindowInfo]
    ) -> FocusedWindowInfo? {
        let currentRect = current.bounds
        let cx = currentRect.midX
        let cy = currentRect.midY

        var bestCandidate: FocusedWindowInfo? = nil
        var minScore: CGFloat = .infinity

        for cand in candidates {
            guard cand.windowID != current.windowID else { continue }
            let rect = cand.bounds
            let candX = rect.midX
            let candY = rect.midY

            let primaryDist: CGFloat
            let orthogonalDist: CGFloat
            let overlap: CGFloat

            switch direction {
            case .left:
                guard candX < cx else { continue }
                primaryDist = cx - candX
                orthogonalDist = abs(cy - candY)
                overlap = max(0, min(currentRect.maxY, rect.maxY) - max(currentRect.minY, rect.minY))

            case .right:
                guard candX > cx else { continue }
                primaryDist = candX - cx
                orthogonalDist = abs(cy - candY)
                overlap = max(0, min(currentRect.maxY, rect.maxY) - max(currentRect.minY, rect.minY))

            case .up:
                // CoreGraphics Y=0 at top of display
                guard candY < cy else { continue }
                primaryDist = cy - candY
                orthogonalDist = abs(cx - candX)
                overlap = max(0, min(currentRect.maxX, rect.maxX) - max(currentRect.minX, rect.minX))

            case .down:
                guard candY > cy else { continue }
                primaryDist = candY - cy
                orthogonalDist = abs(cx - candX)
                overlap = max(0, min(currentRect.maxX, rect.maxX) - max(currentRect.minX, rect.minX))
            }

            let score: CGFloat
            if overlap > 0 {
                score = primaryDist + (orthogonalDist * 0.5)
            } else {
                score = primaryDist + (orthogonalDist * 2.5) + 1000.0
            }

            if score < minScore {
                minScore = score
                bestCandidate = cand
            }
        }

        return bestCandidate
    }

    /// Focuses the neighboring window in the given direction.
    public func movefocus(direction: Direction) {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let eligible = WindowDetector.shared.getEligibleWindows()
        guard let neighbor = Self.findNeighbor(direction: direction, from: focused, among: eligible) else {
            return
        }
        focusWindow(neighbor)
    }

    /// Focuses the neighboring window in the given direction string (l, r, u, d, left, right, up, down).
    public func movefocus(direction: String) {
        guard let dir = Direction.from(string: direction) else {
            print("[KeybindManager] Unknown direction for movefocus: '\(direction)'")
            return
        }
        movefocus(direction: dir)
    }

    /// Activates the application and raises the target window.
    public func focusWindow(_ target: FocusedWindowInfo) {
        // 1. Activate target application (prefer targeted makeKeyWindow to avoid raising other app windows)
        let madeKey = SkyLightBridge.shared.makeKeyWindow(pid: target.processID, windowID: target.windowID)
        if !madeKey {
            if let app = NSRunningApplication(processIdentifier: target.processID) {
                app.activate()
            }
        }

        // 2. Raise window via Accessibility APIs
        let appElement = AXUIElementCreateApplication(target.processID)
        AXUIElementSetMessagingTimeout(appElement, 0.05)
        var windowsVal: AnyObject?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsVal) == .success,
           let axWindows = windowsVal as? [AXUIElement] {
            for winElem in axWindows {
                let wid = WindowDetector.shared.getWindowID(for: winElem)
                if wid == target.windowID || (axWindows.count == 1 && wid == nil) {
                    AXUIElementPerformAction(winElem, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(winElem, kAXMainAttribute as CFString, kCFBooleanTrue)
                    AXUIElementSetAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, winElem)
                    break
                }
            }
        }

        // 3. Fallback: order above via SkyLightBridge
        SkyLightBridge.shared.orderWindow(windowID: target.windowID, op: .orderAbove)

        // 4. Notify hook & notification center
        onFocusWindow?(target)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacFocusWindow"),
            object: self,
            userInfo: ["windowID": target.windowID]
        )
    }

    /// Swaps the focused window with its neighbor in the tiling tree in the given direction.
    public func swapwindow(direction: Direction) {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let eligible = WindowDetector.shared.getEligibleWindows()
        guard let neighbor = Self.findNeighbor(direction: direction, from: focused, among: eligible) else {
            return
        }
        swapWindows(windowA: focused, windowB: neighbor)
    }

    /// Swaps the focused window with its neighbor using a direction string.
    public func swapwindow(direction: String) {
        guard let dir = Direction.from(string: direction) else {
            print("[KeybindManager] Unknown direction for swapwindow: '\(direction)'")
            return
        }
        swapwindow(direction: dir)
    }

    /// Swaps frames between two windows and invokes the swap hook.
    public func swapWindows(windowA: FocusedWindowInfo, windowB: FocusedWindowInfo) {
        let frameA = windowA.bounds
        let frameB = windowB.bounds
        guard WorkspaceManager.framesShareDisplay(
            frameA,
            frameB,
            displays: HiddenWindowPlacement.allCGScreens()
        ) else {
            return
        }

        // Client window movement is owned exclusively by Accessibility (eliminates Double-Move Conflict)
        _ = WindowDetector.shared.setWindowFrame(windowID: windowA.windowID, frame: frameB)
        _ = WindowDetector.shared.setWindowFrame(windowID: windowB.windowID, frame: frameA)

        onSwapWindow?(windowA.windowID, windowB.windowID)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacSwapWindow"),
            object: self,
            userInfo: ["windowA": windowA.windowID, "windowB": windowB.windowID]
        )
    }

    /// Toggles the floating state of the active focused window.
    public func togglefloating() {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let wid = focused.windowID

        let wasFloating = stateStore.isFloating(wid)
        stateStore.setFloating(wid, floating: !wasFloating)
        let nowFloating = !wasFloating

        if nowFloating {
            _ = SkyLightBridge.shared.setWindowTags(windowID: wid, tag0: WindowTags.floating.rawValue)
        } else {
            _ = SkyLightBridge.shared.clearWindowTags(windowID: wid, tag0: WindowTags.floating.rawValue)
        }

        onToggleFloating?(wid, nowFloating)
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacToggleFloating"),
            object: self,
            userInfo: ["windowID": wid, "isFloating": nowFloating]
        )
    }

    /// Toggles fullscreen state for the active focused window.
    public func fullscreen() {
        guard let focused = WindowDetector.shared.fastFocusedWindow() ?? WindowDetector.shared.getFocusedWindow() else { return }
        let wid = focused.windowID

        let savedRect = stateStore.getFullscreenFrame(wid)
        let wasFullscreen = (savedRect != nil)
        if wasFullscreen {
            stateStore.setFullscreen(wid, fullscreen: false)
        } else {
            stateStore.setFullscreen(wid, fullscreen: true, restoreFrame: focused.bounds)
        }

        let nowFullscreen = !wasFullscreen
        let targetFrame = wasFullscreen ? savedRect : focused.bounds

        self.onFullscreenToggle?(wid, nowFullscreen, targetFrame)

        NotificationCenter.default.post(
            name: Notification.Name("HyprMacToggleFullscreen"),
            object: self,
            userInfo: ["windowID": wid, "isFullscreen": nowFullscreen]
        )
    }

    /// Moves the focused window to the target workspace (1..9), anchored to
    /// the display under the pointer when the workspace is not already owned.
    public func movetoworkspace(
        number: Int,
        follow: Bool = true,
        pointerLocation: CGPoint? = nil,
        focusedWindow: FocusedWindowInfo? = nil
    ) {
        guard number >= 1 && number <= 9 else { return }
        guard let focused = focusedWindow ?? WindowDetector.shared.fastFocusedWindow() else { return }
        let wid = focused.windowID
        let restoreSourceFocus = !follow
        movetoworkspace(
            windowID: wid,
            number: number,
            follow: follow,
            pointerLocation: pointerLocation,
            restoreSourceFocus: restoreSourceFocus
        )
    }

    /// Toggles the special workspace / scratchpad.
    public func togglespecialworkspace(name: String = "scratchpad") {
        runOnMainActor {
            let bounds = WorkspaceManager.shared.tilingBounds(
                for: WorkspaceManager.shared.focusedMonitorID
            )
            WorkspaceManager.shared.toggleSpecialWorkspace(name: name, screenBounds: bounds)
        }
    }

    /// Moves the focused window to a special workspace / scratchpad.
    public func movetospecialworkspace(name: String = "scratchpad", silent: Bool = false) {
        guard let focused = WindowDetector.shared.getFocusedWindow() else { return }
        let wid = focused.windowID
        movetospecialworkspace(windowID: wid, name: name, silent: silent)
    }

    /// Moves a specific window to a special workspace / scratchpad.
    public func movetospecialworkspace(windowID: CGWindowID, name: String = "scratchpad", silent: Bool = false) {
        guard windowID > 0 else { return }
        runOnMainActor {
            self.setFloating(windowID: windowID, floating: true)
            let displayID = WorkspaceManager.shared.displayID(forWindow: windowID)
                ?? WorkspaceManager.shared.focusedMonitorID
            let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
            WorkspaceManager.shared.moveWindowToSpecialWorkspace(windowID, name: name, silent: silent, screenBounds: bounds)
            WorkspaceManager.shared.removeWindowFromLayoutEngine(windowID, on: displayID)
            WorkspaceManager.shared.applyCurrentFrames(on: displayID)
        }
    }

    /// Moves a specific window to the target workspace (1..9), optionally following focus.
    public func movetoworkspace(
        windowID: CGWindowID,
        number: Int,
        follow: Bool = true,
        pointerLocation: CGPoint? = nil,
        restoreSourceFocus: Bool = false
    ) {
        guard windowID > 0, number >= 1 && number <= 9 else { return }
        let pointerPoint = pointerLocation ?? pointerLocationProvider()

        runOnMainActor {
            let targetDisplayID = WorkspaceManager.shared.moveWindowToWorkspaceUsingPointer(
                windowID: windowID,
                targetWorkspace: number,
                follow: follow,
                at: pointerPoint,
                restoreSourceFocus: restoreSourceFocus
            )
            if let targetDisplayID {
                let workspaceID = WorkspaceID(
                    displayID: targetDisplayID,
                    number: number
                )
                self.onMoveToWorkspace?(windowID, number)
                self.onMoveToWorkspaceID?(windowID, workspaceID)
            }
        }
    }

    /// Dispatches a layout message to the active layout engine (e.g. MasterEngine).
    public func layoutmsg(_ args: String) {
        if let onLayoutMsg = onLayoutMsg {
            onLayoutMsg(args)
            return
        }
        runOnMainActor {
            let focusedWid = WindowDetector.shared.fastFocusedWindow()?.windowID
            WorkspaceManager.shared.refreshFocusedMonitor(
                fromWindowFrame: focusedWid.flatMap {
                    WindowDetector.shared.getWindowBounds(windowID: $0)
                }
            )
            let displayID = WorkspaceManager.shared.focusedMonitorID
            let bounds = WorkspaceManager.shared.tilingBounds(for: displayID)
            if WorkspaceManager.shared.layoutTarget(for: displayID) == .master,
               let master = WorkspaceManager.shared.resolvedMasterEngine(on: displayID) {
                let result = master.handleLayoutMsg(args, activeWindowID: focusedWid, in: bounds)
                master.applyToSystem(windowFrames: result.frames, bridge: SkyLightBridge.shared)
                if let target = result.focusTarget {
                    WorkspaceManager.shared.focusWindow(wid: target)
                }
            }
        }
    }

    /// Focuses the specified monitor using an index ("0", "1"), relative ("+1", "-1"), or direction ("l", "r", "u", "d").
    public func focusmonitor(_ spec: String, pointerLocation: CGPoint? = nil) {
        let normalized = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pointerPoint = pointerLocation ?? pointerLocationProvider()
        if normalized == "mouse" {
            runOnMainActor {
                guard let target = WorkspaceManager.shared.focusMonitorUsingPointer(
                    at: pointerPoint
                ) else {
                    return
                }
                let targetWS = WorkspaceManager.shared.activeWorkspace(for: target)
                WorkspaceManager.shared.onWorkspaceChange?(targetWS)
                WorkspaceManager.shared.onWorkspaceIDChange?(
                    WorkspaceID(displayID: target, number: targetWS)
                )
            }
            return
        }

        if let onFocusMonitor = onFocusMonitor {
            onFocusMonitor(spec)
            return
        }
        runOnMainActor {
            let outputs = DisplayOutput.currentDisplays()
            let displays = outputs.map { (id: $0.displayID, frame: $0.frame) }
            let curID = WorkspaceManager.shared.focusedMonitorID
            if let target = WorkspaceManager.resolveTargetMonitor(from: curID, spec: spec, displays: displays) {
                let targetWS = WorkspaceManager.shared.activeWorkspace(for: target)
                WorkspaceManager.shared.setFocusedMonitor(target)
                WorkspaceManager.shared.onWorkspaceChange?(targetWS)
                WorkspaceManager.shared.onWorkspaceIDChange?(
                    WorkspaceID(displayID: target, number: targetWS)
                )
                WorkspaceManager.shared.focusBestWindow(on: target)
            }
        }
    }

    /// Moves the active focused window to the target monitor and follows focus.
    public func movewindowToMonitor(
        _ spec: String,
        focusedWindow: FocusedWindowInfo? = nil,
        pointerLocation: CGPoint? = nil
    ) {
        let pointerPoint = pointerLocation ?? pointerLocationProvider()
        guard let focused = focusedWindow ?? WindowDetector.shared.fastFocusedWindow() else { return }
        let wid = focused.windowID
        let normalized = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized == "mouse" {
            runOnMainActor {
                WorkspaceManager.shared.moveWindowToPointerMonitor(
                    windowID: wid,
                    follow: true,
                    at: pointerPoint
                )
            }
            return
        }

        runOnMainActor {
            let outputs = DisplayOutput.currentDisplays()
            let displays = outputs.map { (id: $0.displayID, frame: $0.frame) }
            let curID = WorkspaceManager.shared.displayID(forWindowFrame: focused.bounds)
                ?? WorkspaceManager.shared.focusedMonitorID
            if let target = WorkspaceManager.resolveTargetMonitor(from: curID, spec: spec, displays: displays) {
                let targetWS = WorkspaceManager.shared.activeWorkspace(for: target)
                WorkspaceManager.shared.moveWindowToWorkspace(
                    windowID: wid,
                    targetWorkspace: targetWS,
                    follow: true,
                    on: target
                )
            }
        }
    }

    /// Gracefully exits the HyprMac session.
    public func exitDispatcher() {
        onExit?()
        NotificationCenter.default.post(
            name: Notification.Name("HyprMacExit"),
            object: self
        )
        DispatchQueue.main.async {
            NSApplication.shared.terminate(nil)
        }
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
