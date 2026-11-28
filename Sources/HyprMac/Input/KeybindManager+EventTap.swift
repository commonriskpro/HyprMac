import Foundation
import CoreGraphics
import Carbon.HIToolbox
import AppKit
import ApplicationServices

extension KeybindManager {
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
                HyprLog.error(.keybind, "Failed to create CGEvent tap. Accessibility permission required.")
                hasLoggedTapFailure = true
            }
            lock.unlock()
            return false
        }
        hasLoggedTapFailure = false
        HyprLog.info(.keybind, "CGEvent tap created and active.")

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
}
