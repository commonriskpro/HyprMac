import Cocoa
import ApplicationServices
import Darwin

extension CompositorDaemon {
    func setupKeybinds() {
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
}
