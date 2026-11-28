import Cocoa
import ApplicationServices
import Darwin

final class TransitionTracker: @unchecked Sendable {
    var lastWorkspaceSwitchTime: TimeInterval = 0
}

final class NotificationTokenHolder: @unchecked Sendable {
    var token: (any NSObjectProtocol)?
    var activeSpaceToken: (any NSObjectProtocol)?
    var wakeToken: (any NSObjectProtocol)?
}

final class MouseStateHolder: @unchecked Sendable {
    var isMouseDown: Bool = false
    var global: Any?
    var local: Any?
}

@MainActor
public final class CompositorDaemon {
    public static let defaultHyprConf: String = NSString(string: "~/.config/hypr/hyprland.conf").expandingTildeInPath

    private let configPath: String?
    private var lockFd: Int32
    private var config: HyprConfig

    private let app = NSApplication.shared
    private let barRegistry: HyprBarRegistry
    private let effectsManager = CompositorEffectsManager.shared
    private var dwindleEngine: DwindleEngine!
    private var masterEngine: MasterEngine!
    private var didCreateInitialDisplayEngines = false
    private let workspaceManager = WorkspaceManager.shared
    private let animationEngine = AnimationEngine.shared
    private let keyManager = KeybindManager.shared
    private let stateStore = WindowStateStore.shared

    private let transitionTracker = TransitionTracker()
    private let activationObserverHolder = NotificationTokenHolder()
    private var fullscreenSyncScheduled = false
    private var lastBarFullscreenSync: TimeInterval = 0
    private let barFullscreenSyncInterval: TimeInterval = 0.12
    private let mouseState = MouseStateHolder()
    private var screenParamsObserver: (any NSObjectProtocol)?

    private var sigintSource: (any DispatchSourceSignal)?
    private var sigtermSource: (any DispatchSourceSignal)?

    private var lastWid: CGWindowID = 0
    private var lastFrame: NSRect = .zero

    private var draggedWid: CGWindowID? = nil
    private var dragStartFrame: CGRect? = nil
    private var dragStartMousePoint: NSPoint? = nil
    private var isDragging: Bool = false

    private var modifierDragWid: CGWindowID? = nil
    private let smoothDragController = SmoothWindowDragController()

    /// Window currently held by the pointer, either through a native titlebar
    /// drag or a modifier+mouse `bindm` drag.
    private var activeDragWindowID: CGWindowID? {
        modifierDragWid ?? smoothDragController.activeWindowID ?? draggedWid
    }

    private func currentCGPointerLocation() -> CGPoint {
        let appKitPoint = NSEvent.mouseLocation
        let referenceMaxY = DisplayOutput.currentReferenceMaxY()
        return DisplayOutput.cgPoint(
            forAppKitPoint: appKitPoint,
            referenceMaxY: referenceMaxY
        )
    }

    private func reconcileDisplayEngines(for outputs: [DisplayOutput]) {
        for output in outputs {
            let workspaceID = workspaceManager.activeWorkspaceID(for: output.displayID)
            if !didCreateInitialDisplayEngines {
                if let dwindle = dwindleEngine {
                    dwindle.isFullscreen = { [weak keyManager] wid in
                        keyManager?.isFullscreen(windowID: wid) ?? false
                    }
                    workspaceManager.registerDwindleEngine(dwindle, for: workspaceID)
                }
                if let master = masterEngine {
                    master.isFullscreen = { [weak keyManager] wid in
                        keyManager?.isFullscreen(windowID: wid) ?? false
                    }
                    workspaceManager.registerMasterEngine(master, for: workspaceID)
                }
                didCreateInitialDisplayEngines = true
                continue
            }

            if workspaceManager.resolvedDwindleEngine(for: workspaceID) == nil {
                let dwindle = DwindleEngine(gapsIn: config.gapsIn, gapsOut: config.gapsOut)
                dwindle.isFullscreen = { [weak keyManager] wid in
                    keyManager?.isFullscreen(windowID: wid) ?? false
                }
                workspaceManager.registerDwindleEngine(dwindle, for: workspaceID)
            }
            if workspaceManager.resolvedMasterEngine(for: workspaceID) == nil {
                let master = MasterEngine(
                    gapsIn: config.gapsIn,
                    gapsOut: config.gapsOut,
                    mfact: config.masterMfact,
                    orientation: MasterOrientation(rawValue: config.masterOrientation.lowercased()) ?? .left,
                    newOnTop: config.masterNewOnTop
                )
                master.isFullscreen = { [weak keyManager] wid in
                    keyManager?.isFullscreen(windowID: wid) ?? false
                }
                workspaceManager.registerMasterEngine(master, for: workspaceID)
            }
        }

        // Disconnected engines remain registered so hotplug can restore their
        // workspace state. Stale runtime-only bounds are ignored while detached.
    }

    private func dwindleEngine(for displayID: CGDirectDisplayID) -> DwindleEngine? {
        dwindleEngine(for: workspaceManager.activeWorkspaceID(for: displayID))
    }

    private func dwindleEngine(for workspaceID: WorkspaceID) -> DwindleEngine? {
        workspaceManager.resolvedDwindleEngine(for: workspaceID)
    }

    private func masterEngine(for displayID: CGDirectDisplayID) -> MasterEngine? {
        masterEngine(for: workspaceManager.activeWorkspaceID(for: displayID))
    }

    private func masterEngine(for workspaceID: WorkspaceID) -> MasterEngine? {
        workspaceManager.resolvedMasterEngine(for: workspaceID)
    }

    private func layoutEngine(for displayID: CGDirectDisplayID) -> MonitorLayoutTarget {
        workspaceManager.layoutTarget(for: displayID)
    }

    private func retileDisplay(
        _ displayID: CGDirectDisplayID,
        bounds: CGRect? = nil,
        animated: Bool = true
    ) -> [CGWindowID: CGRect] {
        let frames = workspaceManager.retileMonitor(
            displayID,
            in: bounds,
            apply: true,
            animated: animated
        )
        return frames
    }

    public nonisolated static func reconciledLayoutTarget(
        existing: MonitorLayoutTarget?,
        configured: MonitorLayoutTarget
    ) -> MonitorLayoutTarget {
        existing ?? configured
    }

    // MARK: - Shared Static Helpers

    @MainActor
    public static func getEligibleUserWindows(
        in screenBounds: CGRect,
        excludingPIDs: Set<pid_t> = [getpid()],
        windowListSnapshot: [[String: Any]]? = nil,
        pendingWindowIDs: Set<CGWindowID> = []
    ) -> [(windowID: CGWindowID, pid: pid_t, appName: String, title: String, bounds: CGRect, bundleID: String)] {
        return WindowDetector.shared.getEligibleWindows(
            in: screenBounds,
            excludingPIDs: excludingPIDs,
            windowListSnapshot: windowListSnapshot,
            pendingWindowIDs: pendingWindowIDs
        ).map {
            ($0.windowID, $0.processID, $0.appName, $0.title, $0.bounds, $0.bundleID)
        }
    }

    private func displayID(for windowID: CGWindowID) -> CGDirectDisplayID {
        workspaceManager.displayID(forWindow: windowID)
            ?? WindowDetector.shared.getWindowBounds(windowID: windowID, pid: workspaceManager.getPID(for: windowID))
                .flatMap { workspaceManager.displayID(forWindowFrame: $0) }
            ?? workspaceManager.focusedMonitorID
    }

    private var focusedBar: HyprBarWindow? {
        barRegistry.focusedOrPrimaryBar
    }

    private func isBarWindow(_ windowID: CGWindowID) -> Bool {
        barRegistry.isBarWindow(windowID)
    }

    private func tilingBounds(for windowID: CGWindowID) -> CGRect {
        let displayID = displayID(for: windowID)
        return workspaceManager.tilingBounds(for: displayID)
    }

    private func fullscreenBounds(for windowID: CGWindowID) -> CGRect {
        let displayID = displayID(for: windowID)
        return workspaceManager.fullscreenBounds(for: displayID)
    }

    private func eligibleWindowsAcrossDisplays(
        excludingPIDs: Set<pid_t> = [getpid()],
        windowListSnapshot: [[String: Any]]? = nil,
        pendingWindowIDs: Set<CGWindowID> = []
    ) -> [(windowID: CGWindowID, pid: pid_t, appName: String, title: String, bounds: CGRect, bundleID: String)] {
        var displayIDs = workspaceManager.orderedDisplayIDs()
        if displayIDs.isEmpty {
            displayIDs = [workspaceManager.focusedMonitorID]
        }
        var seen = Set<CGWindowID>()
        var result: [(CGWindowID, pid_t, String, String, CGRect, String)] = []
        for displayID in displayIDs {
            let windows = Self.getEligibleUserWindows(
                in: workspaceManager.tilingBounds(for: displayID),
                excludingPIDs: excludingPIDs,
                windowListSnapshot: windowListSnapshot,
                pendingWindowIDs: pendingWindowIDs
            )
            for window in windows where seen.insert(window.windowID).inserted {
                result.append(window)
            }
        }
        return result
    }

    @MainActor
    public static func tilingBounds(
        for display: DisplayOutput,
        barBottomY: CGFloat = 37.0
    ) -> CGRect {
        let menuBarHeight = max(0.0, display.appKitFrame.maxY - display.appKitVisibleFrame.maxY)
        let topOrigin = max(menuBarHeight, barBottomY)
        return CGRect(
            x: display.frame.origin.x,
            y: display.frame.origin.y + topOrigin,
            width: display.frame.width,
            height: max(0.0, display.frame.height - topOrigin)
        )
    }

    @MainActor
    public static func fullscreenBounds(for display: DisplayOutput) -> CGRect {
        display.frame
    }

    @MainActor
    public static func computeTilingBounds(
        displayID: CGDirectDisplayID? = nil,
        bar: HyprBarWindow? = nil
    ) -> CGRect {
        let resolvedID = displayID ?? WorkspaceManager.shared.focusedMonitorID
        let display: DisplayOutput?
        if let cached = WorkspaceManager.shared.outputsByDisplayID[resolvedID] {
            display = cached
        } else {
            let displays = DisplayOutput.currentDisplays()
            display = displays.first(where: { $0.displayID == resolvedID })
                ?? (displayID == nil ? displays.first : nil)
        }
        guard let display = display else {
            return .zero
        }
        let sharedBar = HyprBarWindow.shared
        let effectiveBar = bar ?? (
            sharedBar?.displayID == display.displayID ? sharedBar : nil
        )
        let rawBarBottomY = effectiveBar?.barBottomY ?? 0.0
        let barBottomY = rawBarBottomY > 0.0 ? rawBarBottomY : 37.0
        return tilingBounds(for: display, barBottomY: barBottomY)
    }

    @MainActor
    public static func computeFullscreenBounds(
        displayID: CGDirectDisplayID? = nil,
        bar: HyprBarWindow? = nil
    ) -> CGRect {
        let resolvedID = displayID ?? WorkspaceManager.shared.focusedMonitorID
        let display: DisplayOutput?
        if let cached = WorkspaceManager.shared.outputsByDisplayID[resolvedID] {
            display = cached
        } else {
            let displays = DisplayOutput.currentDisplays()
            display = displays.first(where: { $0.displayID == resolvedID })
                ?? (displayID == nil ? displays.first : nil)
        }
        guard let display = display else {
            return .zero
        }
        return fullscreenBounds(for: display)
    }

    // MARK: - Public Run Entry Points

    public static func run(configPath: String? = nil) {
        let lockFd = acquireLockOrExit()

        if !WindowDetector.isProcessTrusted() {
            HyprLog.warning(.daemon, "Accessibility permissions required. Requesting...")
            _ = WindowDetector.isProcessTrusted(prompt: true)
        }

        let daemon = CompositorDaemon(configPath: configPath, lockFd: lockFd)
        daemon.start()
    }

    public static func run(configPath: String) {
        run(configPath: Optional(configPath))
    }

    // MARK: - Initialization & Single-Instance Lock

    private static func acquireLockOrExit() -> Int32 {
        let lockPath = "/tmp/hyprmac.lock"
        let lockFd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        if lockFd < 0 || flock(lockFd, LOCK_EX | LOCK_NB) != 0 {
            var existingPID: pid_t = 0
            if let pidStr = try? String(contentsOfFile: "/tmp/hyprmac.pid", encoding: .utf8),
               let p = pid_t(pidStr.trimmingCharacters(in: .whitespacesAndNewlines)) {
                existingPID = p
            }
            HyprLog.info(.daemon, "Another instance of hyprmac daemon is already running (PID \(existingPID)). Exiting cleanly.")
            exit(0)
        }
        let currentPID = getpid()
        try? "\(currentPID)\n".write(toFile: "/tmp/hyprmac.pid", atomically: true, encoding: .utf8)
        return lockFd
    }

    private init(configPath: String?, lockFd: Int32) {
        self.configPath = configPath
        self.lockFd = lockFd

        if let path = configPath {
            HyprLog.info(.daemon, "Loading user configuration from: \(path)")
            self.config = ConfigParser.parseFile(atPath: path)
        } else if FileManager.default.fileExists(atPath: Self.defaultHyprConf) {
            HyprLog.info(.daemon, "Found local dotfile: \(Self.defaultHyprConf)")
            self.config = ConfigParser.parseFile(atPath: Self.defaultHyprConf)
        } else {
            HyprLog.info(.daemon, "No custom config found. Running with default desktop profile.")
            self.config = HyprConfig.defaultDesktop
        }

        self.dwindleEngine = DwindleEngine(gapsIn: self.config.gapsIn, gapsOut: self.config.gapsOut)
        self.barRegistry = HyprBarRegistry(workspaceManager: WorkspaceManager.shared)
        self.masterEngine = MasterEngine(
            gapsIn: self.config.gapsIn,
            gapsOut: self.config.gapsOut,
            mfact: self.config.masterMfact,
            orientation: MasterOrientation(rawValue: self.config.masterOrientation.lowercased()) ?? .left,
            newOnTop: self.config.masterNewOnTop
        )
    }

    // MARK: - Lifecycle Pipeline

    public func start() {
        printBanner()
        setupEnvironmentAndSession()
        setupEnginesAndWorkspaces()
        setupBars()
        setupKeybinds()
        setupHyprCtlSocket()
        setupWallpaperWatcher()
        setupSignalHandlers()
        restoreOrphanedParkedWindows()
        applyInitialTilingIfNeeded()
        setupWorkspaceAndSpaceObservers()
        setupMouseMonitoring()
        setupAccessibilityObservers()

        // Initial focus & borders sync
        updateFocusAndBorders(forceUpdate: false)

        app.run()
    }

    private func printBanner() {
        print("""
        ==================================================
                  🚀 HyprMac Full Desktop Active
        ==================================================
        Gaps:           in: \(config.gapsIn) pt | out: \(config.gapsOut) pt
        Border:         \(config.borderSize) px | rounding: \(config.rounding) pt
        Shell Mode:     \(config.borderMode.rawValue) (haloPadding: \(config.haloPadding) pt, opacity: \(config.windowOpacity))
        Decorations:    Titlebars stripped: \(config.stripDecorations)
        Layout:         \(config.layout)
        Animations:     Enabled: \(config.animationsEnabled)
        Bindings:       \(config.bindings.count) shortcuts registered
        Shell:          HyprBar (Waybar native) active on every display
        Session:        Apple menu bar hidden, full screen reserved
        Press Ctrl+C to stop and restore native macOS Aqua.
        ==================================================
        """)
    }

    private func setupEnvironmentAndSession() {
        app.setActivationPolicy(.accessory)

        // Zero Local Events Suppression Interval (eliminates macOS 250ms synthetic latency following window operations)
        _ = CGSetLocalEventsSuppressionInterval(0.0)
        SkyLightBridge.shared.setLocalEventsSuppressionInterval(0.0)

        // 1. Enter HyprMac session mode (hide native Apple bar & auto-hide dock)
        _ = SessionManager.shared.switchTo(mode: .hyprMac)
        KeybindManager.shared.isMenuBarSuppressed = true
        _ = try? HyprServerBridge.shared.setMenuBarSuppression(suppress: true)

        if config.stripDecorations || config.rounding == 0 {
            let policy = HyprGlobalPolicy(
                autoSquareCorners: config.rounding == 0,
                autoStripShadow: true,
                autoStripTitlebar: config.stripDecorations,
                autoSetBorder: false,
                borderWidth: Float(config.borderSize),
                borderColorActive: 0,
                borderColorInactive: 0
            )
            _ = HyprServerBridge.shared.setGlobalPolicy(policy)
        }

        // 1b. Start unattended client decoration stripper (Técnica B: zero-flicker process attachment)
        ClientDecorationLoader.shared.ignoredApps = config.ignoredClientApps
        ClientDecorationLoader.shared.start(stripDecorations: config.stripDecorations)

    }

    private func setupBars() {
        barRegistry.applyConfiguration(
            theme: HyprTheme.shared,
            barColors: config.barColors
        )
        barRegistry.onMenuBarSuppressionReapply = { [weak self] in
            guard let self else { return }
            let bars = self.barRegistry.allBars
            if bars.isEmpty { return }
            for bar in bars {
                _ = try? HyprServerBridge.shared.setMenuBarSuppression(
                    suppress: true,
                    exemptWid: UInt32(bar.windowNumber)
                )
            }
            _ = SkyLightBridge.shared.setMenuBarSuppressed(true)
        }
        barRegistry.synchronize()
    }

    private func setupEnginesAndWorkspaces() {
        // 3c. Virtual Workspaces Manager (Single Source of Truth for workspaces 1..9)
        workspaceManager.dwindleEngine = dwindleEngine
        if config.layout.lowercased() == "master" {
            workspaceManager.masterEngine = masterEngine
        }
        workspaceManager.borderManager = effectsManager
        workspaceManager.boundsProvider = { [weak self] in
            let displayID = WorkspaceManager.shared.focusedMonitorID
            return Self.computeTilingBounds(
                displayID: displayID,
                bar: self?.barRegistry.bar(for: displayID)
            )
        }
        workspaceManager.boundsProviderForDisplay = { [weak self] displayID in
            Self.computeTilingBounds(
                displayID: displayID,
                bar: self?.barRegistry.bar(for: displayID)
            )
        }
        workspaceManager.fullscreenBoundsProvider = {
            MainActor.assumeIsolated {
                Self.computeFullscreenBounds(displayID: WorkspaceManager.shared.focusedMonitorID)
            }
        }
        workspaceManager.fullscreenBoundsProviderForDisplay = { displayID in
            MainActor.assumeIsolated {
                Self.computeFullscreenBounds(displayID: displayID)
            }
        }

        let initialOutputs = DisplayOutput.currentDisplays()
        workspaceManager.registerOutputs(initialOutputs)
        reconcileDisplayEngines(for: initialOutputs)
        let configuredLayout: MonitorLayoutTarget =
            config.layout.lowercased() == "master" ? .master : .dwindle
        for output in initialOutputs {
            workspaceManager.setLayoutTarget(configuredLayout, on: output.displayID)
        }

        // 3c-2. Apply workspace-monitor bindings from config
        for (ws, spec) in config.workspaceMonitorBindings {
            if let idx = Int(spec), idx >= 0 && idx < initialOutputs.count {
                workspaceManager.bindWorkspace(ws, toDisplay: initialOutputs[idx].displayID)
            }
        }
        workspaceManager.reconcileMonitors(availableDisplays: initialOutputs.map(\.displayID))

        // Reconcile multi-monitor layout on display hot-plug/unplug
        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                let outputs = DisplayOutput.currentDisplays()
                WorkspaceManager.shared.registerOutputs(outputs)
                self.reconcileDisplayEngines(for: outputs)
                WorkspaceManager.shared.reconcileMonitors(availableDisplays: outputs.map(\.displayID))
                for output in outputs {
                    let existing = WorkspaceManager.shared.hasLayoutTarget(for: output.displayID)
                        ? WorkspaceManager.shared.layoutTarget(for: output.displayID)
                        : nil
                    WorkspaceManager.shared.setLayoutTarget(
                        Self.reconciledLayoutTarget(
                            existing: existing,
                            configured: configuredLayout
                        ),
                        on: output.displayID
                    )
                }
                WorkspaceManager.shared.convergeWindowVisibilityForCurrentTopology()
                self.barRegistry.synchronize(screens: NSScreen.screens)
                self.barRegistry.updateAllWorkspaceIndicators()
                self.reconcileWindows(forceRetile: true)
                self.updateFocusAndBorders(forceUpdate: true)
            }
        }

        // 3d. Hyprland-identical window animation subsystem
        animationEngine.config = config
        AppScanner.shared.preloadAsync()

        workspaceManager.onWorkspaceChange = { [weak self] _ in
            guard let self = self else { return }
            self.transitionTracker.lastWorkspaceSwitchTime = ProcessInfo.processInfo.systemUptime
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.barRegistry.updateAllWorkspaceIndicators()
                    self.syncBarFullscreenState()
                }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.barRegistry.updateAllWorkspaceIndicators()
                        self.syncBarFullscreenState()
                    }
                }
            }
        }

        workspaceManager.isFloating = { [weak keyManager] wid in
            keyManager?.isFloating(windowID: wid) ?? false
        }
        workspaceManager.isFullscreen = { [weak keyManager] wid in
            keyManager?.isFullscreen(windowID: wid) ?? false
        }
        dwindleEngine.isFullscreen = { [weak keyManager] wid in
            keyManager?.isFullscreen(windowID: wid) ?? false
        }
    }

    private func setupKeybinds() {
        keyManager.masterEngine = masterEngine
        _ = keyManager.registerMouseBinding(
            HyprBinding(flags: "m", mod: "ALT", key: "mouse:272", dispatcher: "movewindow")
        )
        _ = keyManager.registerMouseBinding(
            HyprBinding(flags: "m", mod: "CTRL", key: "mouse:272", dispatcher: "movewindow")
        )
        keyManager.register(bindings: config.bindings)
        keyManager.onBuiltinShellAction = { action in
            ShellCommandCoordinator.shared.handleAction(action)
        }
        keyManager.onFullscreenBarReveal = { [weak self] displayID in
            guard let self else { return }
            let bar = displayID.flatMap { self.barRegistry.bar(for: $0) } ?? self.focusedBar
            if let bar, bar.isFullscreenAutoHide, !bar.isRevealedInFullscreen {
                bar.revealInFullscreen(animated: true)
            }
        }
        keyManager.onMouseDragBegan = { [weak self] cgPoint, appKitPoint in
            self?.beginModifierDrag(cgPoint: cgPoint, appKitPoint: appKitPoint)
        }
        keyManager.onMouseDragMoved = nil
        let dragController = smoothDragController
        keyManager.onMouseDragPointerSample = { cgPoint in
            dragController.updatePointerSample(cgPoint)
        }
        keyManager.onMouseDragEnded = { [weak self] cgPoint, appKitPoint in
            self?.endModifierDrag(cgPoint: cgPoint, appKitPoint: appKitPoint)
        }

        keyManager.onSwapWindow = { [weak self] widA, widB in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let displayID = self.displayID(for: widA)
                    if !self.workspaceManager.outputsByDisplayID.isEmpty {
                        guard self.displayID(for: widB) == displayID else { return }
                    }
                    let tilingBounds = self.workspaceManager.tilingBounds(for: displayID)
                    if self.layoutEngine(for: displayID) == .master,
                       let engine = self.masterEngine(for: displayID) {
                        let frames = engine.swapWindows(windowA: widA, windowB: widB, in: tilingBounds)
                        engine.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
                    } else if let engine = self.dwindleEngine(for: displayID) {
                        let frames = engine.swapWindows(windowA: widA, windowB: widB, in: tilingBounds)
                        engine.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
                    } else {
                        _ = self.retileDisplay(displayID, bounds: tilingBounds)
                    }
                }
            }
        }

        keyManager.onToggleFloating = { [weak self] wid, isFloating in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let displayID = self.displayID(for: wid)
                    _ = self.retileDisplay(displayID)
                    if isFloating {
                        self.effectsManager.hideOverlay(for: wid)
                    }
                    let f = WindowDetector.shared.getFocusedWindow()
                    self.effectsManager.update(
                        focused: f,
                        managedFrames: self.workspaceManager.currentFramesAll(),
                        config: self.config
                    )
                }
            }
        }

        keyManager.onFullscreenToggle = { [weak self] wid, isFullscreen, savedFrame in
            MainActor.assumeIsolated {
                guard let self = self else { return }
                let displayID = self.displayID(for: wid)
                let tilingBounds = self.workspaceManager.tilingBounds(for: displayID)
                let currentFrames = self.workspaceManager.currentFrames(on: displayID)

                SkyLightBridge.shared.disableUpdate()
                defer { SkyLightBridge.shared.reenableUpdate() }

                if isFullscreen {
                    let fullBounds = self.fullscreenBounds(for: wid)
                    let curBounds = savedFrame ?? currentFrames[wid] ?? WindowDetector.shared.fastFocusedWindow()?.bounds ?? WindowDetector.shared.getWindowBounds(windowID: wid) ?? fullBounds
                    self.workspaceManager.setStoredFrame(fullBounds, for: wid)
                    self.barRegistry.setFullscreenAutoHide(true, on: displayID, animated: true)

                    // 1. Immediately apply physical frame for the fullscreen window at t = 0
                    WindowDetector.shared.setWindowFrame(windowID: wid, frame: fullBounds)

                    // 2. The remaining windows stay intact in their current layout slots under the fullscreen window.
                    // We do NOT retile or resize them to prevent background DOM reflows and relayout thrashing.

                    // 3. Trigger smooth visual animation from curBounds to fullBounds
                    AnimationEngine.shared.animateFullscreen(
                        windowID: wid,
                        from: curBounds,
                        to: fullBounds,
                        isFullscreen: true,
                        borderWindowID: nil
                    ) { [weak self] _ in
                        guard let self = self else { return }
                        let f = WindowDetector.shared.getFocusedWindow()
                        self.effectsManager.update(
                            focused: f,
                            managedFrames: self.workspaceManager.currentFramesAll(),
                            config: self.config
                        )
                    }
                } else {
                    // Restoring from fullscreen: recompute tiling with all active windows restored
                    let frames = self.retileDisplay(displayID, bounds: tilingBounds)
                    let fullBounds = self.fullscreenBounds(for: wid)
                    let targetFrame: CGRect

                    if self.keyManager.isFloating(windowID: wid) {
                        targetFrame = savedFrame ?? self.keyManager.getStoredFullscreenFrame(wid) ?? tilingBounds
                    } else if let targetTile = frames[wid] {
                        targetFrame = targetTile
                    } else {
                        targetFrame = savedFrame ?? tilingBounds
                    }
                    self.workspaceManager.setStoredFrame(targetFrame, for: wid)

                    // 1. Apply physical frame for wid back to its tiled frame
                    WindowDetector.shared.setWindowFrame(windowID: wid, frame: targetFrame)

                    // 2. For remaining windows: only write frame if their layout slot physically changed
                    var otherFrames = frames
                    otherFrames.removeValue(forKey: wid)
                    for (otherWid, otherFrame) in otherFrames {
                        let curFrame = currentFrames[otherWid] ?? self.workspaceManager.storedFrame(for: otherWid)
                        if curFrame != otherFrame {
                            self.workspaceManager.setStoredFrame(otherFrame, for: otherWid)
                            WindowDetector.shared.setWindowFrame(windowID: otherWid, frame: otherFrame)
                        }
                    }

                    // 3. Animate fullscreen window from fullBounds to targetFrame
                    AnimationEngine.shared.animateFullscreen(
                        windowID: wid,
                        from: fullBounds,
                        to: targetFrame,
                        isFullscreen: false,
                        borderWindowID: nil
                    ) { [weak self] _ in
                        guard let self = self else { return }
                        let f = WindowDetector.shared.getFocusedWindow()
                        self.effectsManager.update(
                            focused: f,
                            managedFrames: self.workspaceManager.currentFramesAll(),
                            config: self.config
                        )
                    }
                    self.syncBarFullscreenState()
                }
            }
        }

        keyManager.onMoveToWorkspace = { [weak self] wid, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    self.barRegistry.updateAllWorkspaceIndicators()
                }
            }
        }

        keyManager.onWindowMinimize = { [weak self] wid in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let displayID = self.displayID(for: wid)
                    self.workspaceManager.removeWindowFromLayoutEngine(wid, on: displayID)
                    self.workspaceManager.applyCurrentFrames(on: displayID)
                    self.effectsManager.hideOverlay(for: wid)
                }
            }
        }

        keyManager.onWindowClose = { [weak self] wid in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let displayID = self.displayID(for: wid)
                    self.workspaceManager.removeWindowFromLayoutEngine(wid, on: displayID)
                    self.workspaceManager.applyCurrentFrames(on: displayID)
                    self.effectsManager.hideOverlay(for: wid)
                    self.syncBarFullscreenState()
                }
            }
        }

        keyManager.onToggleSplit = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let displayID = self.workspaceManager.focusedMonitorID
                    guard self.workspaceManager.supportsDwindleSplitResize(on: displayID) else {
                        return
                    }
                    let tilingBounds = self.workspaceManager.tilingBounds(for: displayID)
                    if let engine = self.dwindleEngine(for: displayID) {
                        let frames = engine.toggleSplit(in: tilingBounds)
                        engine.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
                    }
                }
            }
        }

        keyManager.onResizeWindow = { [weak self] delta in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let displayID = self.workspaceManager.focusedMonitorID
                    guard self.workspaceManager.supportsDwindleSplitResize(on: displayID) else {
                        return
                    }
                    let tilingBounds = self.workspaceManager.tilingBounds(for: displayID)
                    if let engine = self.dwindleEngine(for: displayID) {
                        let frames = engine.adjustSplitRatio(delta: delta, in: tilingBounds)
                        engine.applyToSystem(windowFrames: frames, bridge: SkyLightBridge.shared)
                    }
                }
            }
        }

        keyManager.onReloadConfig = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self = self else { return }
                    let confPath = self.configPath ?? Self.defaultHyprConf
                    guard FileManager.default.fileExists(atPath: confPath) else {
                        HyprLog.error(.daemon, "Config file not found at \(confPath)")
                        return
                    }
                    HyprLog.info(.daemon, "Hot-reloading configuration from \(confPath)...")
                    let newConfig = ConfigParser.parseFile(atPath: confPath)
                    self.config = newConfig
                    self.stateStore.resetEvaluatedRules()
                    self.animationEngine.config = newConfig
                    self.barRegistry.applyConfiguration(
                        theme: HyprTheme.shared,
                        barColors: newConfig.barColors
                    )
                    self.workspaceManager.updateLayoutConfig(
                        gapsIn: newConfig.gapsIn,
                        gapsOut: newConfig.gapsOut,
                        masterMfact: newConfig.masterMfact,
                        masterOrientation: MasterOrientation(rawValue: newConfig.masterOrientation.lowercased()) ?? .left,
                        masterNewOnTop: newConfig.masterNewOnTop
                    )
                    ClientDecorationLoader.shared.ignoredApps = newConfig.ignoredClientApps
                    self.keyManager.clearBindings()
                    _ = self.keyManager.registerMouseBinding(
                        HyprBinding(flags: "m", mod: "ALT", key: "mouse:272", dispatcher: "movewindow")
                    )
                    _ = self.keyManager.registerMouseBinding(
                        HyprBinding(flags: "m", mod: "CTRL", key: "mouse:272", dispatcher: "movewindow")
                    )
                    self.keyManager.register(bindings: newConfig.bindings)
                    _ = self.keyManager.restartTap()
                    HyprLog.info(.daemon, "Successfully reloaded \(newConfig.bindings.count) bindings from \(confPath)")
                }
            }
        }

        keyManager.onExit = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.cleanupAndExit()
                }
            }
        }

        keyManager.start()
    }

    private func setupWallpaperWatcher() {
        // 4b. Native Kernel-Level Event-Driven Wallpaper & Theming Watcher (FSEvents)
        let watcher = WallpaperWatcher.shared
        watcher.onThemeReload = { [weak self] in
            guard let self = self else { return }
            let confPath = self.configPath ?? NSString(string: "~/.config/hypr/hyprland.conf").expandingTildeInPath
            if FileManager.default.fileExists(atPath: confPath) {
                let newConfig = ConfigParser.parseFile(atPath: confPath)
                self.config = newConfig
                self.animationEngine.config = newConfig
                self.barRegistry.applyConfiguration(
                    theme: HyprTheme.shared,
                    barColors: newConfig.barColors
                )
                ClientDecorationLoader.shared.ignoredApps = newConfig.ignoredClientApps
                let f = WindowDetector.shared.getFocusedWindow()
                self.effectsManager.update(
                    focused: f,
                    managedFrames: self.workspaceManager.currentFramesAll(),
                    config: newConfig
                )
                HyprLog.info(.daemon, "Dynamic theme & border colors reloaded from \(confPath)")
            }
        }
        watcher.start()
    }

    private func setupSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.cleanupAndExit()
            }
        }
        sigint.resume()
        self.sigintSource = sigint

        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        sigterm.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.cleanupAndExit()
            }
        }
        sigterm.resume()
        self.sigtermSource = sigterm
    }

    private func restoreOrphanedParkedWindows() {
        // Restore any orphaned parked windows from prior daemon crashes or restarts
        let initialScreens = HiddenWindowPlacement.allCGScreens()
        if let windowList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for item in windowList {
                guard let wid = item[kCGWindowNumber as String] as? CGWindowID, wid > 0,
                      let pid = item[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                      let layer = item[kCGWindowLayer as String] as? Int, layer == 0,
                      let boundsDict = item[kCGWindowBounds as String] as? [String: Any],
                      let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else { continue }
                if HiddenWindowPlacement.isParkedOrHidden(rect, screens: initialScreens) {
                    let displayID = workspaceManager.displayID(forWindowFrame: rect)
                        ?? workspaceManager.focusedMonitorID
                    let bounds = workspaceManager.tilingBounds(for: displayID)
                    _ = WindowDetector.shared.setWindowFrame(windowID: wid, frame: bounds, pid: pid)
                }
            }
        }
    }

    private func applyInitialTilingIfNeeded() {
        let isTilingLayout = (config.layout.lowercased() == "dwindle" || config.layout.lowercased() == "master")
        if isTilingLayout {
            let eligibleWindows = eligibleWindowsAcrossDisplays()
            let currentIDs = eligibleWindows.map { $0.windowID }
            if !currentIDs.isEmpty {
                for w in eligibleWindows {
                    let isNew = !stateStore.isRuleEvaluated(w.windowID)
                    if isNew {
                        applyWindowRules(wid: w.windowID, pid: w.pid, appName: w.appName, bundleID: w.bundleID, title: w.title, bounds: w.bounds, isNewWindow: true)
                    }
                    let displayID = workspaceManager.displayID(forWindowFrame: w.bounds)
                        ?? workspaceManager.focusedMonitorID
                    workspaceManager.assignWindowIfNeeded(wid: w.windowID, pid: w.pid, on: displayID)
                    if !stateStore.isStripped(w.windowID) {
                        applyDecorations(wid: w.windowID)
                    }
                }
                for displayID in workspaceManager.orderedDisplayIDs() {
                    _ = retileDisplay(displayID, animated: false)
                }
            }
        }
    }

    private func setupWorkspaceAndSpaceObservers() {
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

    private func setupMouseMonitoring() {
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

    // MARK: - Modifier + Mouse Drag (Alt/Ctrl + Left Drag)

    private func hitTestDraggableWindow(at cgPoint: CGPoint) -> (windowID: CGWindowID, frame: CGRect)? {
        // 1. Check active tiled windows across all displays first (zero IPC).
        for (wid, frame) in workspaceManager.currentFramesAll() {
            if !isBarWindow(wid) && frame.contains(cgPoint) {
                return (wid, frame)
            }
        }
        // 2. Fallback to eligible windows (covers floating windows).
        if let displayID = workspaceManager.displayID(containing: cgPoint) {
            let eligible = Self.getEligibleUserWindows(in: workspaceManager.fullscreenBounds(for: displayID))
            if let hit = eligible.first(where: { !isBarWindow($0.windowID) && $0.bounds.contains(cgPoint) }) {
                return (hit.windowID, hit.bounds)
            }
        }
        return nil
    }

    private func beginModifierDrag(cgPoint: CGPoint, appKitPoint: CGPoint) {
        guard let hit = hitTestDraggableWindow(at: cgPoint) else {
            modifierDragWid = nil
            return
        }
        let wid = hit.windowID
        guard !keyManager.isFullscreen(windowID: wid),
              !stateStore.isFullscreen(wid) else {
            return
        }
        let pid = workspaceManager.getPID(for: wid)
        let startFrame = WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid) ?? hit.frame
        modifierDragWid = wid
        AnimationEngine.shared.cancelAnimation(for: wid)
        effectsManager.hideOverlay(for: wid)
        SkyLightBridge.shared.orderWindow(windowID: wid, op: .orderAbove, relativeTo: 0)
        // The click is swallowed by the event tap, so request focus explicitly.
        workspaceManager.focusWindow(wid: wid)
        smoothDragController.begin(
            windowID: wid,
            pid: pid,
            startCGPoint: cgPoint,
            startFrame: startFrame,
            useGPUTransform: HyprServerBridge.shared.isAvailable,
            dragAlpha: 0.88,
            restoredAlpha: Float(config.windowOpacity)
        )
    }

    private func endModifierDrag(cgPoint: CGPoint, appKitPoint: CGPoint) {
        let completed = smoothDragController.end(finalCGPoint: cgPoint)
        guard let wid = completed?.windowID ?? modifierDragWid else {
            modifierDragWid = nil
            return
        }
        modifierDragWid = nil

        let pid = completed?.pid ?? workspaceManager.getPID(for: wid)
        let droppedFrame = completed?.droppedFrame
            ?? WindowDetector.shared.getWindowBounds(windowID: wid, pid: pid)
        let isFloating = keyManager.isFloating(windowID: wid) || stateStore.isFloating(wid)

        SkyLightBridge.shared.disableUpdate()
        defer { SkyLightBridge.shared.reenableUpdate() }

        if let completed, completed.usedGPUTransform {
            if isFloating {
                _ = WindowDetector.shared.setWindowPosition(
                    windowID: wid,
                    point: completed.droppedFrame.origin,
                    pid: pid
                )
            }
            smoothDragController.resetVisualState(
                windowID: wid,
                restoredAlpha: completed.restoredAlpha
            )
        }

        _ = workspaceManager.completeWindowDrag(
            windowID: wid,
            dropAppKitPoint: appKitPoint,
            dropCGPoint: cgPoint,
            currentFrame: droppedFrame
        )
        barRegistry.updateAllWorkspaceIndicators()
        updateFocusAndBorders(forceUpdate: true)
    }

    private func setupAccessibilityObservers() {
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

    // MARK: - Layout, Rules & Window Decorations

    private func applyWindowRules(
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

    private func applyDecorations(wid: CGWindowID) {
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

    private func handleUnminimize(wid: CGWindowID, pid: pid_t?) {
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

    private func handleAutoSwitchWorkspace(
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
    private func syncBarFullscreenState() {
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

    private func updateFocusAndBorders(forceUpdate: Bool) {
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

    private func reconcileWindows(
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

    nonisolated static func shouldDeferReconciliation(
        forceRetile: Bool,
        activeDragWindowID: CGWindowID?
    ) -> Bool {
        !forceRetile && activeDragWindowID != nil
    }

    /// Only treat a left-button drag as a window move when the window frame
    /// actually changed; in-window drags (e.g. dragging a screenshot or file
    /// into another app) leave the source window frame stationary.
    nonisolated static func shouldCompleteWindowDrag(
        startFrame: CGRect?,
        currentFrame: CGRect?,
        tolerance: CGFloat = 2.0
    ) -> Bool {
        guard let startFrame, let currentFrame else { return false }
        return abs(currentFrame.origin.x - startFrame.origin.x) > tolerance ||
            abs(currentFrame.origin.y - startFrame.origin.y) > tolerance ||
            abs(currentFrame.width - startFrame.width) > tolerance ||
            abs(currentFrame.height - startFrame.height) > tolerance
    }

    // MARK: - hyprctl IPC

    private func setupHyprCtlSocket() {
        do {
            try HyprCtlServer.shared.start(handler: HyprCtlCommands.liveHandler)
            HyprLog.info(.ipc, "socket listening at \(HyprCtlSocket.defaultPath)")
        } catch {
            HyprLog.error(.ipc, "socket unavailable: \(error)")
        }
    }

    // MARK: - Graceful Shutdown

    private func cleanupAndExit() {
        HyprLog.info(.daemon, "Gracefully shutting down...")
        HyprCtlServer.shared.stop()
                ClientDecorationLoader.shared.stop()
                WallpaperWatcher.shared.stop()
                NotificationCenterManager.shared.stop()
                AXProcessObserverPool.shared.stop()
                if let token = self.activationObserverHolder.token {
                    NSWorkspace.shared.notificationCenter.removeObserver(token)
                    self.activationObserverHolder.token = nil
                }
                if let spaceToken = self.activationObserverHolder.activeSpaceToken {
                    NSWorkspace.shared.notificationCenter.removeObserver(spaceToken)
                    self.activationObserverHolder.activeSpaceToken = nil
                }
                if let wakeToken = self.activationObserverHolder.wakeToken {
                    NSWorkspace.shared.notificationCenter.removeObserver(wakeToken)
                    self.activationObserverHolder.wakeToken = nil
                }
                if let screenToken = self.screenParamsObserver {
                    NotificationCenter.default.removeObserver(screenToken)
                    self.screenParamsObserver = nil
                }
                if let m = self.mouseState.global {
                    NSEvent.removeMonitor(m)
                    self.mouseState.global = nil
                }
                if let m = self.mouseState.local {
                    NSEvent.removeMonitor(m)
                    self.mouseState.local = nil
                }
                self.sigintSource?.cancel()
                self.sigintSource = nil
                self.sigtermSource?.cancel()
                self.sigtermSource = nil

                self.barRegistry.hideAllBars()
                self.effectsManager.hideAll()
                self.animationEngine.cancelAll()
                self.keyManager.stop()
                KeybindManager.shared.isMenuBarSuppressed = false
                unlink("/tmp/hyprmac.pid")
                unlink("/tmp/hyprmac.lock")
                if self.lockFd >= 0 {
                    close(self.lockFd)
                    self.lockFd = -1
                }
                HyprLog.info(.daemon, "Restoring stock macOS Aqua desktop...")
                let allScreens = HiddenWindowPlacement.allCGScreens()
                for wid in self.workspaceManager.windowOrder {
                    if let bounds = WindowDetector.shared.getWindowBounds(windowID: wid),
                       HiddenWindowPlacement.isParkedOrHidden(bounds, screens: allScreens) {
                        _ = self.workspaceManager.restoreWindow(wid: wid)
                    }
                }
                _ = try? HyprServerBridge.shared.setMenuBarSuppression(suppress: false)
                _ = SkyLightBridge.shared.setMenuBarSuppressed(false)
                _ = SessionManager.shared.switchTo(mode: .aqua)
                HyprLog.info(.daemon, "Restored. Goodbye!")
        exit(0)
    }
}

// MARK: - Global Convenience Forwarders

@MainActor
public func computeTilingBounds(
    displayID: CGDirectDisplayID? = nil,
    bar: HyprBarWindow? = nil
) -> CGRect {
    CompositorDaemon.computeTilingBounds(displayID: displayID, bar: bar)
}

@MainActor
public func computeFullscreenBounds(
    displayID: CGDirectDisplayID? = nil,
    bar: HyprBarWindow? = nil
) -> CGRect {
    CompositorDaemon.computeFullscreenBounds(displayID: displayID, bar: bar)
}

@MainActor
public func getEligibleUserWindows(
    in screenBounds: CGRect,
    excludingPIDs: Set<pid_t> = [getpid()],
    windowListSnapshot: [[String: Any]]? = nil,
    pendingWindowIDs: Set<CGWindowID> = []
) -> [(windowID: CGWindowID, pid: pid_t, appName: String, title: String, bounds: CGRect, bundleID: String)] {
    CompositorDaemon.getEligibleUserWindows(
        in: screenBounds,
        excludingPIDs: excludingPIDs,
        windowListSnapshot: windowListSnapshot,
        pendingWindowIDs: pendingWindowIDs
    )
}

