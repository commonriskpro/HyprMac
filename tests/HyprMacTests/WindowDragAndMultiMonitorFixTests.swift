import XCTest
import CoreGraphics
import os
@testable import HyprMac

@MainActor
final class WindowDragAndMultiMonitorFixTests: XCTestCase {
    private let primaryID: CGDirectDisplayID = 100
    private let secondaryID: CGDirectDisplayID = 200
    private let upperID: CGDirectDisplayID = 300
    private let lowerID: CGDirectDisplayID = 400

    private func makeSideBySideTopology() -> (WorkspaceManager, DisplayOutput, DisplayOutput) {
        let store = WindowStateStore()
        let topology = PointerTopologyRegistry()
        let wm = WorkspaceManager(stateStore: store, pointerTopology: topology)

        let left = DisplayOutput(
            displayID: primaryID,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 37, width: 1440, height: 863),
            appKitReferenceMaxY: 900
        )
        let right = DisplayOutput(
            displayID: secondaryID,
            frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 1440, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 900
        )
        wm.registerOutputs([left, right])
        wm.reconcileMonitors(availableDisplays: [primaryID, secondaryID])
        wm.setBounds(left.visibleFrame, fullscreenBounds: left.frame, on: primaryID)
        wm.setBounds(right.visibleFrame, fullscreenBounds: right.frame, on: secondaryID)
        wm.registerDwindleEngine(DwindleEngine(gapsIn: 6, gapsOut: 10), on: primaryID)
        wm.registerDwindleEngine(DwindleEngine(gapsIn: 6, gapsOut: 10), on: secondaryID)
        return (wm, left, right)
    }

    // MARK: - Multi-Monitor Menu Bar Top Edge

    func testMenuBarTopEdgeRespectsVerticalStackedMonitors() {
        let primary = DisplayOutput(
            displayID: primaryID,
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 37, width: 1440, height: 863),
            appKitReferenceMaxY: 900
        )
        let upper = DisplayOutput(
            displayID: upperID,
            frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: -1043, width: 1920, height: 1043),
            appKitReferenceMaxY: 900
        )
        let lower = DisplayOutput(
            displayID: lowerID,
            frame: CGRect(x: 0, y: 900, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 937, width: 1440, height: 863),
            appKitReferenceMaxY: 900
        )
        let displays = [primary, upper, lower]

        // Middle of upper monitor (negative CG Y) must NOT be clamped!
        let upperMiddle = KeybindManager.evaluateMenuBarTopEdge(
            cgLocation: CGPoint(x: 500, y: -500),
            displays: displays
        )
        XCTAssertEqual(upperMiddle.displayID, upperID)
        XCTAssertFalse(upperMiddle.shouldRevealBar)
        XCTAssertNil(upperMiddle.clampedLocation)

        // Top edge of upper monitor (minY = -1080) clamps locally to -1068 and reveals bar
        let upperTop = KeybindManager.evaluateMenuBarTopEdge(
            cgLocation: CGPoint(x: 500, y: -1078),
            displays: displays
        )
        XCTAssertEqual(upperTop.displayID, upperID)
        XCTAssertTrue(upperTop.shouldRevealBar)
        XCTAssertEqual(upperTop.clampedLocation, CGPoint(x: 500, y: -1068))

        // Top edge of lower monitor (minY = 900) clamps locally to 912 and reveals bar
        let lowerTop = KeybindManager.evaluateMenuBarTopEdge(
            cgLocation: CGPoint(x: 500, y: 902),
            displays: displays
        )
        XCTAssertEqual(lowerTop.displayID, lowerID)
        XCTAssertTrue(lowerTop.shouldRevealBar)
        XCTAssertEqual(lowerTop.clampedLocation, CGPoint(x: 500, y: 912))
    }

    func testDisplayHitTestingIsDeterministicForOverlappingFrames() {
        let left = DisplayOutput(
            displayID: primaryID,
            frame: CGRect(x: 0, y: 0, width: 200, height: 200),
            visibleFrame: CGRect(x: 0, y: 0, width: 200, height: 200),
            appKitReferenceMaxY: 200
        )
        let overlapping = DisplayOutput(
            displayID: secondaryID,
            frame: CGRect(x: 50, y: 50, width: 200, height: 200),
            visibleFrame: CGRect(x: 50, y: 50, width: 200, height: 200),
            appKitReferenceMaxY: 200
        )
        let point = CGPoint(x: 75, y: 75)

        XCTAssertEqual(
            DisplayOutput.display(hitTestingCGPoint: point, displays: [left, overlapping])?.displayID,
            primaryID
        )
        XCTAssertEqual(
            DisplayOutput.display(hitTestingCGPoint: point, displays: [overlapping, left])?.displayID,
            primaryID
        )

        let sameFrameA = DisplayOutput(
            displayID: secondaryID,
            frame: left.frame,
            visibleFrame: left.frame,
            appKitReferenceMaxY: 200
        )
        XCTAssertEqual(
            DisplayOutput.display(hitTestingCGPoint: point, displays: [sameFrameA, left])?.displayID,
            primaryID
        )
    }

    // MARK: - HiddenWindowPlacement Bottom-Left Corner Check

    func testHiddenWindowPlacementBottomLeftFlipsWhenLeftMonitorOverlaps() {
        let mainScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let leftScreen = CGRect(x: -1440, y: 0, width: 1440, height: 900)
        let hidden = HiddenWindowPlacement.calculate(
            screen: mainScreen,
            windowSize: CGSize(width: 800, height: 600),
            preferredCorner: .bottomLeft,
            otherScreens: [leftScreen]
        )
        // Should flip to bottomRight so it does not bleed onto leftScreen
        XCTAssertEqual(hidden.origin.x, mainScreen.maxX - HiddenWindowPlacement.revealPx)
    }

    // MARK: - Window Drag (Same Monitor & Cross-Monitor)

    func testCompleteWindowDragSwapsInSameMonitorDwindle() {
        let (wm, left, _) = makeSideBySideTopology()
        wm.assignWindow(wid: 10, to: 1, on: primaryID)
        wm.assignWindow(wid: 11, to: 1, on: primaryID)
        let before = wm.retileMonitor(primaryID, apply: false, animated: false)
        let frame10 = try! XCTUnwrap(before[10])
        let frame11 = try! XCTUnwrap(before[11])

        let dropCG = CGPoint(x: frame11.midX, y: frame11.midY)
        let dropAppKit = DisplayOutput.appKitPoint(forCGPoint: dropCG, referenceMaxY: left.frame.maxY)
        let outcome = wm.completeWindowDrag(
            windowID: 10,
            dropAppKitPoint: dropAppKit,
            dropCGPoint: dropCG
        )

        XCTAssertEqual(outcome, .swapped(windowA: 10, windowB: 11, displayID: primaryID))
        let after = wm.currentFrames(on: primaryID)
        XCTAssertEqual(after[10], frame11)
        XCTAssertEqual(after[11], frame10)
    }

    func testCompleteWindowDragSwapsInSameMonitorMaster() {
        let (wm, left, _) = makeSideBySideTopology()
        wm.setLayoutTarget(.master, on: primaryID)
        wm.registerMasterEngine(MasterEngine(gapsIn: 6, gapsOut: 10), on: primaryID)
        wm.assignWindow(wid: 20, to: 1, on: primaryID)
        wm.assignWindow(wid: 21, to: 1, on: primaryID)
        let before = wm.retileMonitor(primaryID, apply: false, animated: false)
        let frame20 = try! XCTUnwrap(before[20])
        let frame21 = try! XCTUnwrap(before[21])

        let dropCG = CGPoint(x: frame21.midX, y: frame21.midY)
        let dropAppKit = DisplayOutput.appKitPoint(forCGPoint: dropCG, referenceMaxY: left.frame.maxY)
        let outcome = wm.completeWindowDrag(
            windowID: 20,
            dropAppKitPoint: dropAppKit,
            dropCGPoint: dropCG
        )

        XCTAssertEqual(outcome, .swapped(windowA: 20, windowB: 21, displayID: primaryID))
        let after = wm.currentFrames(on: primaryID)
        XCTAssertEqual(after[20], frame21)
        XCTAssertEqual(after[21], frame20)
    }

    func testCompleteWindowDragMovesAcrossMonitorsAndSwapsIntoTargetSlot() {
        let (wm, left, _) = makeSideBySideTopology()
        wm.assignWindow(wid: 30, to: 1, on: primaryID)
        wm.assignWindow(wid: 40, to: 1, on: secondaryID)
        wm.assignWindow(wid: 41, to: 1, on: secondaryID)
        _ = wm.retileMonitor(primaryID, apply: false, animated: false)
        let rightBefore = wm.retileMonitor(secondaryID, apply: false, animated: false)
        let frame40 = try! XCTUnwrap(rightBefore[40])

        // Drop window 30 onto window 40's slot on secondary monitor
        let dropCG = CGPoint(x: frame40.midX, y: frame40.midY)
        let dropAppKit = DisplayOutput.appKitPoint(forCGPoint: dropCG, referenceMaxY: left.frame.maxY)
        let outcome = wm.completeWindowDrag(
            windowID: 30,
            dropAppKitPoint: dropAppKit,
            dropCGPoint: dropCG
        )

        XCTAssertEqual(
            outcome,
            .movedToDisplay(windowID: 30, from: primaryID, to: secondaryID, swappedWith: 40)
        )
        XCTAssertEqual(wm.workspaceID(for: 30), WorkspaceID(displayID: secondaryID, number: 1))
        XCTAssertEqual(wm.focusedMonitorID, secondaryID)
        // Window 30 should now occupy the left-most tile where 40 used to be
        let rightAfter = wm.currentFrames(on: secondaryID)
        let new30 = try! XCTUnwrap(rightAfter[30])
        let new40 = try! XCTUnwrap(rightAfter[40])
        XCTAssertLessThan(new30.minX, new40.minX)
    }

    func testCompleteWindowDragMovesToEmptyMonitor() {
        let (wm, left, right) = makeSideBySideTopology()
        wm.assignWindow(wid: 50, to: 1, on: primaryID)
        _ = wm.retileMonitor(primaryID, apply: false, animated: false)

        let dropCG = CGPoint(x: right.visibleFrame.midX, y: right.visibleFrame.midY)
        let dropAppKit = DisplayOutput.appKitPoint(forCGPoint: dropCG, referenceMaxY: left.frame.maxY)
        let outcome = wm.completeWindowDrag(
            windowID: 50,
            dropAppKitPoint: dropAppKit,
            dropCGPoint: dropCG
        )

        XCTAssertEqual(
            outcome,
            .movedToDisplay(windowID: 50, from: primaryID, to: secondaryID, swappedWith: nil)
        )
        XCTAssertEqual(wm.workspaceID(for: 50), WorkspaceID(displayID: secondaryID, number: 1))
        XCTAssertTrue(wm.isTiled(50, on: secondaryID))
    }

    func testCompleteWindowDragSnapsBackOnSameMonitorEmptySpace() {
        let (wm, left, _) = makeSideBySideTopology()
        wm.assignWindow(wid: 60, to: 1, on: primaryID)
        let frames = wm.retileMonitor(primaryID, apply: false, animated: false)
        let expected = try! XCTUnwrap(frames[60])

        var snappedFrame: CGRect?
        let dropCG = CGPoint(x: left.visibleFrame.midX, y: left.visibleFrame.midY)
        let dropAppKit = DisplayOutput.appKitPoint(forCGPoint: dropCG, referenceMaxY: left.frame.maxY)
        let outcome = wm.completeWindowDrag(
            windowID: 60,
            dropAppKitPoint: dropAppKit,
            dropCGPoint: dropCG,
            setFrame: { _, frame in snappedFrame = frame }
        )

        XCTAssertEqual(outcome, .snappedBack(windowID: 60, displayID: primaryID))
        XCTAssertEqual(snappedFrame, expected)
    }

    // MARK: - Config Propagation

    func testReconciliationDefersOnlyDuringAnActivePointerDrag() {
        XCTAssertFalse(
            CompositorDaemon.shouldDeferReconciliation(
                forceRetile: false,
                activeDragWindowID: nil
            )
        )
        XCTAssertTrue(
            CompositorDaemon.shouldDeferReconciliation(
                forceRetile: false,
                activeDragWindowID: 42
            )
        )
        XCTAssertFalse(
            CompositorDaemon.shouldDeferReconciliation(
                forceRetile: true,
                activeDragWindowID: 42
            )
        )
    }

    func testShouldCompleteWindowDragRequiresWindowFrameChange() {
        let start = CGRect(x: 10, y: 40, width: 700, height: 800)

        XCTAssertFalse(
            CompositorDaemon.shouldCompleteWindowDrag(
                startFrame: start,
                currentFrame: start
            )
        )
        XCTAssertFalse(
            CompositorDaemon.shouldCompleteWindowDrag(
                startFrame: start,
                currentFrame: CGRect(x: 11.5, y: 40.5, width: 700, height: 800)
            )
        )
        XCTAssertTrue(
            CompositorDaemon.shouldCompleteWindowDrag(
                startFrame: start,
                currentFrame: CGRect(x: 120, y: 40, width: 700, height: 800)
            )
        )
    }

    func testUpdateLayoutConfigPropagatesToEngines() {
        let (wm, _, _) = makeSideBySideTopology()
        wm.setLayoutTarget(.master, on: secondaryID)
        wm.registerMasterEngine(MasterEngine(gapsIn: 5, gapsOut: 10, mfact: 0.55), on: secondaryID)

        wm.updateLayoutConfig(
            gapsIn: 12,
            gapsOut: 24,
            masterMfact: 0.65,
            masterOrientation: .right,
            masterNewOnTop: true,
            retileActiveMonitors: false
        )

        let dwindle = wm.resolvedDwindleEngine(on: primaryID)
        let master = wm.resolvedMasterEngine(on: secondaryID)
        XCTAssertEqual(dwindle?.gapsIn, 12)
        XCTAssertEqual(dwindle?.gapsOut, 24)
        XCTAssertEqual(master?.gapsIn, 12)
        XCTAssertEqual(master?.gapsOut, 24)
        XCTAssertEqual(master?.mfact, 0.65)
        XCTAssertEqual(master?.orientation, .right)
        XCTAssertEqual(master?.newOnTop, true)
    }

    // MARK: - KeybindManager bindm Event Interception

    func testKeybindManagerBindmSwallowsModifierDragAndPassesUnmodifiedClick() {
        let km = KeybindManager(
            pointerLocationProvider: { CGPoint(x: 200, y: 300) },
            focusedWindowProvider: { nil },
            pointerTopologyProvider: { PointerTopologyCapture(appKitLocation: $0, displayID: nil, topologyVersion: 0) }
        )
        km.register(bindings: [
            HyprBinding(flags: "m", mod: "ALT", key: "mouse:272", dispatcher: "movewindow"),
            HyprBinding(flags: "m", mod: "CTRL", key: "mouse:272", dispatcher: "movewindow")
        ])
        XCTAssertEqual(km.mouseBindingsCount, 2)

        let beganExp = expectation(description: "drag began")
        let endedExp = expectation(description: "drag ended")
        km.onMouseDragBegan = { _, _ in beganExp.fulfill() }
        km.onMouseDragEnded = { _, _ in endedExp.fulfill() }

        // Unmodified left click must pass through (not swallowed)
        let plainDown = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 100, y: 100), mouseButton: .left)!
        plainDown.flags = []
        XCTAssertNotNil(km.handleEvent(proxy: nil, type: .leftMouseDown, event: plainDown))

        // Ctrl + left click down -> swallowed
        let ctrlDown = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 100, y: 100), mouseButton: .left)!
        ctrlDown.flags = .maskControl
        XCTAssertNil(km.handleEvent(proxy: nil, type: .leftMouseDown, event: ctrlDown))

        // Dragged while active -> swallowed
        let dragged = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: 250, y: 150), mouseButton: .left)!
        dragged.flags = .maskControl
        XCTAssertNil(km.handleEvent(proxy: nil, type: .leftMouseDragged, event: dragged))

        // Mouse up (even if modifier released mid-drag) -> swallowed & ends cleanly
        let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: 250, y: 150), mouseButton: .left)!
        up.flags = []
        XCTAssertNil(km.handleEvent(proxy: nil, type: .leftMouseUp, event: up))

        wait(for: [beganExp, endedExp], timeout: 2.0)
    }

    // MARK: - SmoothWindowDragController (VSync GPU Drag & Coalesced Fallback)

    func testSmoothDragControllerCoalescesPointerSamplesInGPUMode() {
        let appliedTransforms = OSAllocatedUnfairLock(initialState: [(CGWindowID, CGAffineTransform, Float)]())
        let resets = OSAllocatedUnfairLock(initialState: [(CGWindowID, Float)]())

        let controller = SmoothWindowDragController(
            applyGPUTransform: { wid, xf, alpha in
                appliedTransforms.withLock { $0.append((wid, xf, alpha)) }
            },
            resetGPUTransform: { wid, alpha in
                resets.withLock { $0.append((wid, alpha)) }
            },
            applyFallbackPosition: { _, _, _ in
                XCTFail("Fallback AX move must not be called in GPU mode")
            }
        )

        let startFrame = CGRect(x: 100, y: 100, width: 600, height: 400)
        controller.begin(
            windowID: 77,
            pid: 1234,
            startCGPoint: CGPoint(x: 200, y: 200),
            startFrame: startFrame,
            useGPUTransform: true,
            dragAlpha: 0.88,
            restoredAlpha: 0.96,
            startDisplayLink: false
        )

        // Burst of high-frequency pointer samples before a single VSync tick
        controller.updatePointerSample(CGPoint(x: 210, y: 205))
        controller.updatePointerSample(CGPoint(x: 250, y: 220))
        controller.updatePointerSample(CGPoint(x: 350, y: 260))
        controller.handleVBlankTick()
        controller.flushPendingUpdates()

        let completed = controller.end(finalCGPoint: CGPoint(x: 400, y: 300))
        XCTAssertNotNil(completed)
        XCTAssertEqual(completed?.windowID, 77)
        XCTAssertEqual(completed?.usedGPUTransform, true)
        XCTAssertEqual(
            completed?.droppedFrame,
            CGRect(x: 300, y: 200, width: 600, height: 400)
        )

        let lastApplied = appliedTransforms.withLock { $0.last }
        XCTAssertEqual(lastApplied?.0, 77)
        XCTAssertEqual(lastApplied?.1, CGAffineTransform(translationX: 150, y: 60))
        XCTAssertEqual(lastApplied?.2 ?? 0, 0.88, accuracy: 0.001)

        controller.resetVisualState(windowID: 77, restoredAlpha: 0.96)
        let resetEntries = resets.withLock { $0 }
        XCTAssertEqual(resetEntries.count, 1)
        XCTAssertEqual(resetEntries.first?.0, 77)
        XCTAssertEqual(resetEntries.first?.1 ?? 0, 0.96, accuracy: 0.001)
    }

    func testSmoothDragControllerFallbackCoalescesAXPositionOffMainThread() {
        let appliedOrigins = OSAllocatedUnfairLock(initialState: [CGPoint]())

        let controller = SmoothWindowDragController(
            applyGPUTransform: { _, _, _ in
                XCTFail("GPU applier must not be called in fallback mode")
            },
            resetGPUTransform: { _, _ in },
            applyFallbackPosition: { _, origin, _ in
                appliedOrigins.withLock { $0.append(origin) }
            }
        )

        controller.begin(
            windowID: 88,
            pid: 4321,
            startCGPoint: CGPoint(x: 50, y: 50),
            startFrame: CGRect(x: 10, y: 20, width: 500, height: 300),
            useGPUTransform: false,
            startDisplayLink: false
        )

        controller.updatePointerSample(CGPoint(x: 100, y: 80))
        controller.updatePointerSample(CGPoint(x: 150, y: 120))
        controller.handleVBlankTick()
        controller.flushPendingUpdates()

        let completed = controller.end(finalCGPoint: CGPoint(x: 150, y: 120))
        XCTAssertEqual(completed?.usedGPUTransform, false)
        XCTAssertEqual(completed?.droppedFrame, CGRect(x: 110, y: 90, width: 500, height: 300))

        XCTAssertEqual(appliedOrigins.withLock { $0.last }, CGPoint(x: 110, y: 90))
    }
}
