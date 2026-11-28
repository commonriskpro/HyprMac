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

    let configPath: String?
    private var lockFd: Int32
    var config: HyprConfig

    let app = NSApplication.shared
    let barRegistry: HyprBarRegistry
    let effectsManager = CompositorEffectsManager.shared
    var dwindleEngine: DwindleEngine!
    var masterEngine: MasterEngine!
    private var didCreateInitialDisplayEngines = false
    let workspaceManager = WorkspaceManager.shared
    let animationEngine = AnimationEngine.shared
    let keyManager = KeybindManager.shared
    let stateStore = WindowStateStore.shared

    let transitionTracker = TransitionTracker()
    let activationObserverHolder = NotificationTokenHolder()
    var fullscreenSyncScheduled = false
    var lastBarFullscreenSync: TimeInterval = 0
    let barFullscreenSyncInterval: TimeInterval = 0.12
    let mouseState = MouseStateHolder()
    var screenParamsObserver: (any NSObjectProtocol)?

    var sigintSource: (any DispatchSourceSignal)?
    var sigtermSource: (any DispatchSourceSignal)?

    var lastWid: CGWindowID = 0
    var lastFrame: NSRect = .zero

    var draggedWid: CGWindowID? = nil
    var dragStartFrame: CGRect? = nil
    var dragStartMousePoint: NSPoint? = nil
    var isDragging: Bool = false

    var modifierDragWid: CGWindowID? = nil
    let smoothDragController = SmoothWindowDragController()

    /// Window currently held by the pointer, either through a native titlebar
    /// drag or a modifier+mouse `bindm` drag.
    var activeDragWindowID: CGWindowID? {
        modifierDragWid ?? smoothDragController.activeWindowID ?? draggedWid
    }

    func currentCGPointerLocation() -> CGPoint {
        let appKitPoint = NSEvent.mouseLocation
        let referenceMaxY = DisplayOutput.currentReferenceMaxY()
        return DisplayOutput.cgPoint(
            forAppKitPoint: appKitPoint,
            referenceMaxY: referenceMaxY
        )
    }

    func reconcileDisplayEngines(for outputs: [DisplayOutput]) {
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

    func dwindleEngine(for displayID: CGDirectDisplayID) -> DwindleEngine? {
        dwindleEngine(for: workspaceManager.activeWorkspaceID(for: displayID))
    }

    func dwindleEngine(for workspaceID: WorkspaceID) -> DwindleEngine? {
        workspaceManager.resolvedDwindleEngine(for: workspaceID)
    }

    func masterEngine(for displayID: CGDirectDisplayID) -> MasterEngine? {
        masterEngine(for: workspaceManager.activeWorkspaceID(for: displayID))
    }

    func masterEngine(for workspaceID: WorkspaceID) -> MasterEngine? {
        workspaceManager.resolvedMasterEngine(for: workspaceID)
    }

    func layoutEngine(for displayID: CGDirectDisplayID) -> MonitorLayoutTarget {
        workspaceManager.layoutTarget(for: displayID)
    }

    func retileDisplay(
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

    // MARK: - Layout, Rules & Window Decorations

    nonisolated static func shouldDeferReconciliation(
        forceRetile: Bool,
        activeDragWindowID: CGWindowID?
    ) -> Bool {
        !forceRetile && activeDragWindowID != nil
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

    func cleanupAndExit() {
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

