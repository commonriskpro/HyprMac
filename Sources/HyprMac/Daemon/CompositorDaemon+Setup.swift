import Cocoa
import ApplicationServices
import Darwin

extension CompositorDaemon {
    func printBanner() {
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

    func setupEnvironmentAndSession() {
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

    func setupBars() {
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

    func setupEnginesAndWorkspaces() {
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

    func setupWallpaperWatcher() {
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

    func setupSignalHandlers() {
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

    func restoreOrphanedParkedWindows() {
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

    func applyInitialTilingIfNeeded() {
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
}
