import XCTest
import CoreGraphics
@testable import HyprMac

private final class WorkspaceChangeRecorder: @unchecked Sendable {
    var values: [Int] = []
}

@MainActor
final class MultiMonitorAndMasterLayoutTests: XCTestCase {

    // MARK: - MasterEngine Geometry Tests

    func testMasterEngineSingleWindowFillsUsableBounds() {
        let engine = MasterEngine(gapsIn: 10, gapsOut: 20)
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)

        let frames = engine.tileWindows(windowIDs: [101], in: screen)
        XCTAssertEqual(frames.count, 1)

        // Usable width: 1920 - 40 = 1880, height: 1080 - 40 = 1040
        let expected = CGRect(x: 20, y: 20, width: 1880, height: 1040)
        XCTAssertEqual(frames[101], expected)
    }

    func testMasterEngineTwoWindowsLeftAndRightOrientations() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let engine = MasterEngine(gapsIn: 10, gapsOut: 20, mfact: 0.60, orientation: .left)

        // 1. Orientation: .left
        let leftFrames = engine.tileWindows(windowIDs: [101, 102], in: screen)
        XCTAssertEqual(leftFrames.count, 2)

        // Available width = 1880 - 10 = 1870
        // Master width = 1870 * 0.60 = 1122
        // Stack width = 1870 - 1122 = 748
        let expectedMaster = CGRect(x: 20, y: 20, width: 1122, height: 1040)
        let expectedStack = CGRect(x: 1152, y: 20, width: 748, height: 1040)

        XCTAssertEqual(leftFrames[101], expectedMaster, "Window 101 must be the Master on the left")
        XCTAssertEqual(leftFrames[102], expectedStack, "Window 102 must be the Stack on the right")

        // 2. Orientation: .right
        engine.orientation = .right
        let rightFrames = engine.recalculate(in: screen)

        let expectedStackLeft = CGRect(x: 20, y: 20, width: 748, height: 1040)
        let expectedMasterRight = CGRect(x: 778, y: 20, width: 1122, height: 1040)

        XCTAssertEqual(rightFrames[102], expectedStackLeft, "Window 102 must be the Stack on the left")
        XCTAssertEqual(rightFrames[101], expectedMasterRight, "Window 101 must be the Master on the right")
    }

    func testMasterEngineThreeWindowsCenterOrientation() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let engine = MasterEngine(gapsIn: 10, gapsOut: 20, mfact: 0.50, orientation: .center)

        let frames = engine.tileWindows(windowIDs: [101, 102, 103], in: screen)
        XCTAssertEqual(frames.count, 3)

        // Usable width = 1880. Two gaps between 3 columns: 2 * 10 = 20
        // Available width = 1860
        // Master width = 1860 * 0.50 = 930
        // Remaining width = 930 -> leftStack = 465, rightStack = 465
        let expectedLeftStack = CGRect(x: 20, y: 20, width: 465, height: 1040)
        let expectedCenterMaster = CGRect(x: 495, y: 20, width: 930, height: 1040)
        let expectedRightStack = CGRect(x: 1435, y: 20, width: 465, height: 1040)

        XCTAssertEqual(frames[102], expectedLeftStack, "Stack window 102 must be in left column")
        XCTAssertEqual(frames[101], expectedCenterMaster, "Master window 101 must be in center column")
        XCTAssertEqual(frames[103], expectedRightStack, "Stack window 103 must be in right column")
    }

    func testMasterEngineFourWindowsVerticalStackTiling() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let engine = MasterEngine(gapsIn: 10, gapsOut: 20, mfact: 0.60, orientation: .left)

        let frames = engine.tileWindows(windowIDs: [101, 102, 103, 104], in: screen)
        XCTAssertEqual(frames.count, 4)

        // Master window 101: width 1122, height 1040
        XCTAssertEqual(frames[101], CGRect(x: 20, y: 20, width: 1122, height: 1040))

        // Stack windows 102, 103, 104: width 748, tiled vertically
        // Usable height = 1040. Two gaps: 20 -> available = 1020 / 3 = 340
        XCTAssertEqual(frames[102], CGRect(x: 1152, y: 20, width: 748, height: 340))
        XCTAssertEqual(frames[103], CGRect(x: 1152, y: 370, width: 748, height: 340))
        XCTAssertEqual(frames[104], CGRect(x: 1152, y: 720, width: 748, height: 340))
    }

    // MARK: - MasterEngine Operations & LayoutMsg Tests

    func testMasterEngineOperationsAndLayoutMsg() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let engine = MasterEngine(gapsIn: 10, gapsOut: 20, mfact: 0.55, orientation: .left)
        _ = engine.tileWindows(windowIDs: [101, 102, 103], in: screen)

        // 1. CycleNext and CyclePrev
        XCTAssertEqual(engine.cycleNext(from: 101), 102)
        XCTAssertEqual(engine.cycleNext(from: 103), 101)
        XCTAssertEqual(engine.cyclePrev(from: 101), 103)
        XCTAssertEqual(engine.cyclePrev(from: 102), 101)

        // 2. SwapWithMaster: window 103 swapped into master position 0
        let swappedFrames = engine.swapWithMaster(windowID: 103, in: screen)
        XCTAssertEqual(engine.managedWindowOrder.first, 103)
        XCTAssertEqual(swappedFrames[103]?.origin.x, 20.0, "Window 103 must now occupy the Master left column")

        // 3. AddMaster and RemoveMaster
        XCTAssertEqual(engine.numMaster, 1)
        _ = engine.addMaster(in: screen)
        XCTAssertEqual(engine.numMaster, 2)
        _ = engine.removeMaster(in: screen)
        XCTAssertEqual(engine.numMaster, 1)

        // 4. HandleLayoutMsg
        let msgRes = engine.handleLayoutMsg("orientationright", activeWindowID: 101, in: screen)
        XCTAssertEqual(engine.orientation, .right)
        XCTAssertEqual(msgRes.focusTarget, 101)

        let mfactRes = engine.handleLayoutMsg("mfact +0.05", activeWindowID: 101, in: screen)
        XCTAssertEqual(engine.mfact, 0.60, accuracy: 1e-4)
        XCTAssertEqual(mfactRes.focusTarget, 101)
    }

    // MARK: - ConfigParser Master & Workspace-Monitor Directives Tests

    func testConfigParserMasterAndWorkspaceMonitorDirectives() {
        let input = """
        master {
            mfact = 0.65
            orientation = center
            new_on_top = true
        }

        workspace = 1, monitor:0
        workspace = 2, monitor:1
        workspace = 3, monitor:DP-1
        """

        let config = ConfigParser.parse(text: input)

        XCTAssertEqual(config.masterMfact, 0.65, accuracy: 1e-4)
        XCTAssertEqual(config.masterOrientation, "center")
        XCTAssertEqual(config.masterNewOnTop, true)

        XCTAssertEqual(config.workspaceMonitorBindings.count, 3)
        XCTAssertEqual(config.workspaceMonitorBindings[1], "0")
        XCTAssertEqual(config.workspaceMonitorBindings[2], "1")
        XCTAssertEqual(config.workspaceMonitorBindings[3], "DP-1")
    }

    // MARK: - Multi-Monitor WorkspaceManager Topology Tests

    func testWorkspaceManagerMultiMonitorTopologyAndReconciliation() {
        let manager = WorkspaceManager()

        let display1: CGDirectDisplayID = 1001
        let display2: CGDirectDisplayID = 1002

        // Bind workspaces
        manager.bindWorkspace(1, toDisplay: display1)
        manager.bindWorkspace(2, toDisplay: display2)

        XCTAssertEqual(
            manager.targetDisplayForWorkspaceAssignment(1, resolvedDisplayID: display1),
            display1
        )
        XCTAssertEqual(
            manager.targetDisplayForWorkspaceAssignment(2, resolvedDisplayID: display2),
            display2
        )

        // Setup active workspaces per monitor
        manager.setActiveWorkspace(1, for: display1)
        manager.setActiveWorkspace(2, for: display2)
        manager.focusedMonitorID = display1

        // Assign windows to workspaces 1 and 2
        manager.assignWindow(wid: 11, to: 1, on: display1)
        manager.assignWindow(wid: 12, to: 1, on: display1)
        manager.assignWindow(wid: 21, to: 2, on: display2)
        manager.assignWindow(wid: 22, to: 2, on: display2)

        // Both monitor 1 (ws 1) and monitor 2 (ws 2) active windows must be included in activeWindowIDs()
        let activeIDs = Set(manager.activeWindowIDs())
        XCTAssertTrue(activeIDs.contains(11))
        XCTAssertTrue(activeIDs.contains(12))
        XCTAssertTrue(activeIDs.contains(21))
        XCTAssertTrue(activeIDs.contains(22))

        // Reconcile monitors when display2 is unplugged
        manager.reconcileMonitors(availableDisplays: [display1])
        XCTAssertEqual(manager.activeWorkspaceByMonitor[display2], nil, "Unplugged display must be removed")
        XCTAssertEqual(
            manager.workspaceMonitorBindings[2],
            display2,
            "Inactive display bindings must be preserved for reconnection"
        )
        XCTAssertEqual(
            manager.workspaceID(for: 21),
            WorkspaceID(displayID: display2, number: 2)
        )

        // Reconcile monitors when display3 is hot-plugged
        let display3: CGDirectDisplayID = 1003
        manager.reconcileMonitors(availableDisplays: [display1, display3])
        XCTAssertNotNil(manager.activeWorkspaceByMonitor[display3], "Newly connected display must be assigned an active workspace")
    }

    func testWorkspaceManagerResolveTargetMonitor() {
        let displays: [(id: CGDirectDisplayID, frame: CGRect)] = [
            (id: 1, frame: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
            (id: 2, frame: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        ]

        // 1. Index resolution
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 1, spec: "0", displays: displays), 1)
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 1, spec: "1", displays: displays), 2)

        // 2. Relative resolution
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 1, spec: "+1", displays: displays), 2)
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 2, spec: "-1", displays: displays), 1)
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 1, spec: "next", displays: displays), 2)
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 2, spec: "prev", displays: displays), 1)

        // 3. Directional resolution
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 1, spec: "r", displays: displays), 2)
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 1, spec: "right", displays: displays), 2)
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 2, spec: "l", displays: displays), 1)
        XCTAssertEqual(WorkspaceManager.resolveTargetMonitor(from: 2, spec: "left", displays: displays), 1)
    }

    func testWorkspaceManagerRetilingWithMasterEngine() {
        let manager = WorkspaceManager()
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        manager.boundsProvider = { screen }

        let master = MasterEngine(gapsIn: 10, gapsOut: 20, mfact: 0.60, orientation: .left)
        manager.masterEngine = master

        manager.assignWindow(wid: 101, to: 1)
        manager.assignWindow(wid: 102, to: 1)
        manager.assignWindow(wid: 201, to: 2)

        // Switch to workspace 2
        manager.switchToWorkspace(2)
        XCTAssertEqual(manager.activeWorkspace, 2)
        XCTAssertEqual(manager.activeWindowIDs(), [201])

        // Switch back to workspace 1
        manager.switchToWorkspace(1)
        XCTAssertEqual(manager.activeWorkspace, 1)
        XCTAssertEqual(Set(manager.activeWindowIDs()), Set([101, 102]))

        // Move window 102 to workspace 2 without following
        manager.moveWindowToWorkspace(windowID: 102, targetWorkspace: 2, follow: false)
        XCTAssertEqual(manager.activeWorkspace, 1)
        XCTAssertEqual(manager.activeWindowIDs(), [101])
        XCTAssertEqual(Set(manager.windows(for: 2)), Set([201, 102]))
        XCTAssertEqual(master.managedWindowOrder, [101], "MasterEngine must retile remaining windows on workspace 1")

        // Move window 101 to workspace 2 with follow
        manager.moveWindowToWorkspace(windowID: 101, targetWorkspace: 2, follow: true)
        XCTAssertEqual(manager.activeWorkspace, 2)
        XCTAssertEqual(Set(manager.activeWindowIDs()), Set([201, 102, 101]))
    }

    // MARK: - Synthetic Multi-Monitor Core Tests

    func testDisplayOutputConvertsOffsetAndNegativeAppKitFramesToCoreGraphics() {
        let primary = DisplayOutput(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            appKitVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        XCTAssertEqual(primary.frame, CGRect(x: 0, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(primary.visibleFrame, CGRect(x: 0, y: 37, width: 1920, height: 1043))

        let left = DisplayOutput(
            displayID: 2,
            appKitFrame: CGRect(x: -1440, y: 216, width: 1440, height: 864),
            appKitVisibleFrame: CGRect(x: -1440, y: 216, width: 1440, height: 864),
            appKitReferenceMaxY: 1080
        )
        XCTAssertEqual(left.frame, CGRect(x: -1440, y: 0, width: 1440, height: 864))

        let above = DisplayOutput(
            displayID: 3,
            appKitFrame: CGRect(x: 0, y: 1080, width: 1920, height: 900),
            appKitVisibleFrame: CGRect(x: 0, y: 1080, width: 1920, height: 900),
            appKitReferenceMaxY: 1080
        )
        XCTAssertEqual(above.frame, CGRect(x: 0, y: -900, width: 1920, height: 900))

        let roundTrip = DisplayOutput.cgRect(
            forAppKitFrame: above.appKitFrame,
            referenceMaxY: 1080
        )
        XCTAssertEqual(roundTrip, above.frame)
    }

    func testWindowDetectorDeterministicCoordinateConversionWithVerticalOffsets() {
        let detector = WindowDetector.shared
        let cgFrame = CGRect(x: -1200, y: -640, width: 800, height: 500)

        let appKit = detector.convertToAppKitFrame(cgRect: cgFrame, referenceMaxY: 1080)
        XCTAssertEqual(appKit, CGRect(x: -1200, y: 1220, width: 800, height: 500))

        let roundTrip = detector.convertToCGFrame(appKitRect: appKit, referenceMaxY: 1080)
        XCTAssertEqual(roundTrip, cgFrame)
    }

    func testComputeBoundsForSyntheticSecondaryDisplays() {
        let primary = DisplayOutput(
            displayID: 10,
            appKitFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            appKitVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let above = DisplayOutput(
            displayID: 11,
            appKitFrame: CGRect(x: 1280, y: 1080, width: 1280, height: 720),
            appKitVisibleFrame: CGRect(x: 1280, y: 1080, width: 1280, height: 720),
            appKitReferenceMaxY: 1080
        )

        XCTAssertEqual(
            CompositorDaemon.tilingBounds(for: primary, barBottomY: 37),
            CGRect(x: 0, y: 37, width: 1920, height: 1043)
        )
        XCTAssertEqual(
            CompositorDaemon.tilingBounds(for: above, barBottomY: 37),
            CGRect(x: 1280, y: -683, width: 1280, height: 683)
        )
        XCTAssertEqual(
            CompositorDaemon.fullscreenBounds(for: above),
            CGRect(x: 1280, y: -720, width: 1280, height: 720)
        )
    }

    func testSwitchingWorkspaceOnOneDisplayKeepsOtherDisplayWindowsActive() {
        let manager = WorkspaceManager()
        let leftOutput = DisplayOutput(
            displayID: 100,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let rightOutput = DisplayOutput(
            displayID: 101,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([leftOutput, rightOutput])
        manager.reconcileMonitors(availableDisplays: [100, 101])
        manager.setBounds(leftOutput.visibleFrame, fullscreenBounds: leftOutput.frame, on: 100)
        manager.setBounds(rightOutput.visibleFrame, fullscreenBounds: rightOutput.frame, on: 101)
        manager.setLayoutTarget(.master, on: 100)
        manager.setLayoutTarget(.dwindle, on: 101)
        manager.setActiveWorkspace(2, for: 101)
        manager.setFocusedMonitor(101)

        manager.assignWindow(wid: 11, to: 1, on: 100)
        manager.assignWindow(wid: 12, to: 1, on: 100)
        manager.assignWindow(wid: 13, to: 3, on: 100)
        manager.assignWindow(wid: 21, to: 2, on: 101)
        manager.assignWindow(wid: 22, to: 2, on: 101)

        let rightStoredFrame = CGRect(x: 1940, y: 50, width: 600, height: 400)
        manager.setStoredFrame(rightStoredFrame, for: 21)
        let oldAnimationConfig = AnimationEngine.shared.config
        AnimationEngine.shared.config.animationsEnabled = false
        defer { AnimationEngine.shared.config = oldAnimationConfig }

        manager.switchToWorkspace(number: 3, on: 100, in: leftOutput.visibleFrame)

        XCTAssertEqual(manager.activeWorkspace(for: 100), 3)
        XCTAssertEqual(manager.activeWorkspace(for: 101), 2)
        XCTAssertEqual(manager.previousWorkspace(on: 100), 1)
        XCTAssertEqual(manager.previousWorkspace(on: 101), 1)
        XCTAssertEqual(manager.activeWindowIDs(on: 100), [13])
        XCTAssertEqual(manager.activeWindowIDs(on: 101), [21, 22])
        XCTAssertEqual(Set(manager.activeWindowIDs()), Set([13, 21, 22]))
        XCTAssertEqual(manager.focusedMonitorID, 101)
        XCTAssertEqual(manager.activeWorkspace, 2)
        XCTAssertEqual(manager.layoutTarget(for: 100), .master)
        XCTAssertEqual(manager.layoutTarget(for: 101), .dwindle)
        XCTAssertEqual(manager.storedFrame(for: 21), rightStoredFrame)
        XCTAssertTrue(manager.isSwitchInProgress(on: 100))
        XCTAssertFalse(manager.isSwitchInProgress(on: 101))
    }

    func testHotplugPreservesExistingStateAndRestoresDetachedLayout() {
        let manager = WorkspaceManager()
        let output1 = DisplayOutput(
            displayID: 201,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let output2 = DisplayOutput(
            displayID: 202,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        let output3 = DisplayOutput(
            displayID: 203,
            frame: CGRect(x: -1280, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: -1280, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )

        manager.registerOutputs([output1, output2])
        manager.reconcileMonitors(availableDisplays: [201, 202])
        manager.setActiveWorkspace(2, for: 202)
        manager.setFocusedMonitor(202)
        manager.setLayoutTarget(.master, on: 202)

        manager.registerOutputs([output1, output3])
        manager.reconcileMonitors(availableDisplays: [201, 203])
        XCTAssertEqual(manager.activeWorkspaceByMonitor[201], 1)
        XCTAssertNil(manager.activeWorkspaceByMonitor[202])
        XCTAssertNotNil(manager.activeWorkspaceByMonitor[203])
        XCTAssertEqual(manager.activeWorkspace(for: 203), 1)

        manager.registerOutputs([output1, output2, output3])
        manager.reconcileMonitors(availableDisplays: [201, 202, 203])
        XCTAssertEqual(manager.activeWorkspace(for: 202), 2)
        XCTAssertEqual(manager.layoutTarget(for: 202), .master)
        XCTAssertEqual(manager.activeWorkspace(for: 201), 1)
        XCTAssertEqual(manager.activeWorkspace(for: 203), 1)
    }

    func testMovingWindowToAnActiveTargetMonitorUpdatesOnlyThatMonitor() {
        let manager = WorkspaceManager()
        let output1 = DisplayOutput(
            displayID: 301,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let output2 = DisplayOutput(
            displayID: 302,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([output1, output2])
        manager.reconcileMonitors(availableDisplays: [301, 302])
        manager.setFocusedMonitor(301)
        manager.assignWindow(wid: 311, to: 1, on: 301)
        manager.assignWindow(wid: 321, to: 2, on: 302)

        let oldAnimationConfig = AnimationEngine.shared.config
        AnimationEngine.shared.config.animationsEnabled = false
        defer { AnimationEngine.shared.config = oldAnimationConfig }

        manager.moveWindowToWorkspace(
            windowID: 311,
            targetWorkspace: 2,
            follow: true,
            on: 302
        )

        XCTAssertEqual(manager.focusedMonitorID, 302)
        XCTAssertEqual(manager.activeWorkspace, 2)
        XCTAssertTrue(manager.activeWindowIDs(on: 302).contains(311))
        XCTAssertFalse(manager.activeWindowIDs(on: 301).contains(311))
        XCTAssertTrue(manager.activeWindowIDs(on: 301).isEmpty)
    }

    func testFocusedMonitorRefreshUsesRealWindowGeometry() {
        let manager = WorkspaceManager()
        let output1 = DisplayOutput(
            displayID: 401,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let output2 = DisplayOutput(
            displayID: 402,
            frame: CGRect(x: -1280, y: -120, width: 1280, height: 1024),
            visibleFrame: CGRect(x: -1280, y: -83, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([output1, output2])
        manager.reconcileMonitors(availableDisplays: [401, 402])
        manager.setFocusedMonitor(401)
        let ruleContext = manager.ruleContext(
            forWindow: 499,
            bounds: CGRect(x: -1100, y: 100, width: 600, height: 400)
        )
        XCTAssertEqual(ruleContext.displayID, 402)
        XCTAssertEqual(ruleContext.workspace, manager.activeWorkspace(for: 402))

        manager.refreshFocusedMonitor(
            fromWindowFrame: CGRect(x: -1100, y: 100, width: 600, height: 400)
        )

        XCTAssertEqual(manager.focusedMonitorID, 402)
        XCTAssertEqual(manager.activeWorkspace, manager.activeWorkspace(for: 402))
    }

    func testPerDisplayLayoutEnginesKeepTreesAndFramesIsolated() {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 501,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 502,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [501, 502])
        manager.setLayoutTarget(.dwindle, on: 501)
        manager.setLayoutTarget(.master, on: 502)
        manager.setActiveWorkspace(2, for: 502)

        let engineA = DwindleEngine(gapsIn: 4, gapsOut: 8)
        let masterB = MasterEngine(gapsIn: 6, gapsOut: 12, mfact: 0.6, orientation: .left)
        let unusedDwindleB = DwindleEngine(gapsIn: 2, gapsOut: 4)
        manager.registerDwindleEngine(engineA, on: 501)
        manager.registerDwindleEngine(unusedDwindleB, on: 502)
        manager.registerMasterEngine(masterB, on: 502)

        manager.assignWindow(wid: 511, to: 1, on: 501)
        manager.assignWindow(wid: 512, to: 1, on: 501)
        manager.assignWindow(wid: 521, to: 2, on: 502)
        manager.assignWindow(wid: 522, to: 2, on: 502)
        let framesA = manager.retileMonitor(501, apply: false)
        let framesB = manager.retileMonitor(502, apply: false)

        XCTAssertEqual(Set(framesA.keys), Set([511, 512]))
        XCTAssertEqual(Set(framesB.keys), Set([521, 522]))
        XCTAssertEqual(engineA.managedWindowSet, Set([511, 512]))
        XCTAssertEqual(masterB.managedWindowSet, Set([521, 522]))
        XCTAssertTrue(unusedDwindleB.managedWindowSet.isEmpty)

        manager.assignWindow(wid: 513, to: 3, on: 501)
        let oldAnimationConfig = AnimationEngine.shared.config
        AnimationEngine.shared.config.animationsEnabled = false
        defer { AnimationEngine.shared.config = oldAnimationConfig }
        manager.switchToWorkspace(number: 3, on: 501, in: outputA.visibleFrame)

        XCTAssertEqual(engineA.managedWindowSet, Set([511, 512]))
        XCTAssertEqual(masterB.managedWindowSet, Set([521, 522]))
        XCTAssertEqual(manager.currentFrames(on: 502), framesB)
        XCTAssertEqual(manager.currentFrames(on: 501).keys.sorted(), [513])
        XCTAssertEqual(
            manager.currentFrames(for: WorkspaceID(displayID: 501, number: 1)),
            framesA
        )
        XCTAssertTrue(manager.isSwitchInProgress(on: 501))
        XCTAssertFalse(manager.isSwitchInProgress(on: 502))
        XCTAssertTrue(manager.supportsDwindleSplitResize(on: 501))
        XCTAssertFalse(manager.supportsDwindleSplitResize(on: 502))
    }

    func testMoveWindowTransfersTiledFloatingAndFullscreenWithoutCrossMonitorStateLoss() throws {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 601,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 602,
            frame: CGRect(x: 1920, y: -100, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: -63, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [601, 602])
        manager.setFocusedMonitor(601)
        manager.setLayoutTarget(.dwindle, on: 601)
        manager.setLayoutTarget(.master, on: 602)
        manager.setActiveWorkspace(2, for: 602)
        let engineA = DwindleEngine(gapsIn: 5, gapsOut: 10)
        let engineB = MasterEngine(gapsIn: 5, gapsOut: 10, mfact: 0.6, orientation: .left)
        engineB.isFullscreen = { $0 == 612 || $0 == 614 }
        manager.registerDwindleEngine(engineA, on: 601)
        manager.registerMasterEngine(engineB, on: 602)

        manager.assignWindow(wid: 611, to: 1, on: 601)
        manager.assignWindow(wid: 612, to: 1, on: 601)
        manager.assignWindow(wid: 613, to: 1, on: 601)
        manager.assignWindow(wid: 614, to: 1, on: 601)
        manager.assignWindow(wid: 621, to: 2, on: 602)
        manager.stateStore.setFloating(611, floating: true)
        manager.stateStore.setFullscreen(612, fullscreen: true)
        manager.stateStore.setFloating(614, floating: true)
        manager.stateStore.setFullscreen(
            614,
            fullscreen: true,
            restoreFrame: CGRect(x: 100, y: 100, width: 700, height: 500)
        )
        manager.stateStore.setStoredFrame(CGRect(x: 100, y: 100, width: 700, height: 500), for: 611)
        _ = manager.retileMonitor(601, apply: false)

        let oldAnimationConfig = AnimationEngine.shared.config
        AnimationEngine.shared.config.animationsEnabled = false
        defer { AnimationEngine.shared.config = oldAnimationConfig }

        manager.moveWindowToWorkspace(windowID: 611, targetWorkspace: 2, follow: true, on: 602)
        manager.moveWindowToWorkspace(windowID: 612, targetWorkspace: 2, follow: true, on: 602)
        manager.moveWindowToWorkspace(windowID: 613, targetWorkspace: 2, follow: true, on: 602)
        manager.moveWindowToWorkspace(windowID: 614, targetWorkspace: 2, follow: true, on: 602)

        XCTAssertTrue(engineA.managedWindowSet.isEmpty)
        XCTAssertTrue(manager.currentFrames(on: 601).isEmpty)
        XCTAssertEqual(engineB.managedWindowSet, Set([621, 613, 612]))
        XCTAssertFalse(engineB.managedWindowSet.contains(611))
        XCTAssertTrue(engineB.isFullscreen?(612) == true)

        let floatingFrame = try XCTUnwrap(manager.storedFrame(for: 611))
        XCTAssertTrue(outputB.visibleFrame.contains(CGPoint(x: floatingFrame.midX, y: floatingFrame.midY)))
        XCTAssertEqual(floatingFrame.size, CGSize(width: 700, height: 500))

        let tiledRestore = try XCTUnwrap(manager.stateStore.getFullscreenFrame(612))
        XCTAssertTrue(outputB.frame.contains(CGPoint(x: tiledRestore.midX, y: tiledRestore.midY)))
        XCTAssertEqual(manager.storedFrame(for: 612), tiledRestore)

        let floatingRestore = try XCTUnwrap(manager.stateStore.getFullscreenFrame(614))
        XCTAssertTrue(outputB.visibleFrame.contains(CGPoint(x: floatingRestore.midX, y: floatingRestore.midY)))
        XCTAssertEqual(floatingRestore.size, CGSize(width: 700, height: 500))
        XCTAssertEqual(manager.storedFrame(for: 614), floatingRestore)
        XCTAssertEqual(manager.currentFrames(on: 602)[612], outputB.frame)
        XCTAssertEqual(manager.currentFrames(on: 602)[614], outputB.frame)
        XCTAssertEqual(manager.currentFrames(on: 601)[612], nil)
        XCTAssertEqual(manager.activeWindowIDs(on: 601).count, 0)
    }

    func testHotplugConvergenceHidesAndRestoresPhysicalWindowsAndPreservesBindings() {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 701,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 702,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [701, 702])
        manager.setActiveWorkspace(2, for: 702)
        manager.setFocusedMonitor(702)
        manager.bindWorkspace(2, toDisplay: 702)
        let focusRecorder = WorkspaceChangeRecorder()
        manager.onWorkspaceChange = { workspace in
            focusRecorder.values.append(workspace)
        }
        manager.assignWindow(wid: 711, to: 1, on: 701)
        manager.assignWindow(wid: 712, to: 2, on: 702)
        manager.assignWindow(wid: 713, to: 4, on: 702)

        let hiddenFrame = CGRect(x: -6000, y: -6000, width: 800, height: 600)
        var physicalFrames: [CGWindowID: CGRect] = [
            711: CGRect(x: 100, y: 100, width: 800, height: 600),
            712: CGRect(x: 2000, y: 100, width: 800, height: 600),
            713: CGRect(x: 2200, y: 200, width: 800, height: 600)
        ]
        var hideCalls: [CGWindowID] = []
        var restoreCalls: [(CGWindowID, CGRect)] = []
        let converge: () -> WindowVisibilityConvergence = {
            manager.convergeWindowVisibilityForCurrentTopology(
                getFrame: { physicalFrames[$0] },
                hide: { wid in
                    hideCalls.append(wid)
                    physicalFrames[wid] = hiddenFrame
                },
                restore: { wid, frame in
                    restoreCalls.append((wid, frame))
                    physicalFrames[wid] = frame
                }
            )
        }

        manager.registerOutputs([outputA])
        manager.reconcileMonitors(availableDisplays: [701])
        let afterUnplug = converge()
        XCTAssertEqual(Set(afterUnplug.hidden), Set([712, 713]))
        XCTAssertTrue(restoreCalls.isEmpty)
        XCTAssertEqual(focusRecorder.values.last, 1)
        XCTAssertEqual(manager.workspaceMonitorBindings[2], 702)

        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [701, 702])
        let afterReplug = converge()
        XCTAssertTrue(afterReplug.restored.contains(712))
        XCTAssertFalse(afterReplug.hidden.contains(712))
        XCTAssertEqual(manager.workspaceMonitorBindings[2], 702)
        XCTAssertEqual(manager.activeWorkspace(for: 702), 2)
        XCTAssertEqual(
            CompositorDaemon.reconciledLayoutTarget(existing: .master, configured: .dwindle),
            .master
        )
        XCTAssertEqual(
            CompositorDaemon.reconciledLayoutTarget(existing: nil, configured: .dwindle),
            .dwindle
        )
        XCTAssertTrue(
            WorkspaceManager.framesShareDisplay(
                CGRect(x: 10, y: 10, width: 200, height: 200),
                CGRect(x: 400, y: 400, width: 200, height: 200),
                displays: [outputA.frame, outputB.frame]
            )
        )
        XCTAssertFalse(
            WorkspaceManager.framesShareDisplay(
                CGRect(x: 10, y: 10, width: 200, height: 200),
                CGRect(x: 2000, y: 10, width: 200, height: 200),
                displays: [outputA.frame, outputB.frame]
            )
        )
    }

    func testSwitchToAlreadyVisibleWorkspaceFocusesFirstActiveWindowWithoutLastFocused() {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 801,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 802,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [801, 802])
        manager.setFocusedMonitor(801)
        manager.setActiveWorkspace(2, for: 802)
        manager.assignWindow(wid: 811, to: 2, on: 802)

        manager.switchToWorkspace(number: 2, on: 802)

        XCTAssertEqual(manager.focusedMonitorID, 802)
        XCTAssertEqual(manager.lastFocused(for: 2), 811)
    }

    func testExplicitMissingDisplayAndNativeFullscreenBoundsDoNotFallback() {
        let missingDisplayID = CGDirectDisplayID.max
        XCTAssertEqual(
            CompositorDaemon.computeTilingBounds(displayID: missingDisplayID),
            .zero
        )
        XCTAssertEqual(
            CompositorDaemon.computeFullscreenBounds(displayID: missingDisplayID),
            .zero
        )

        let detector = WindowDetector.shared
        let negativeDisplay = CGRect(x: -1280, y: -720, width: 1280, height: 720)
        XCTAssertTrue(
            detector.isFullscreenFrame(
                CGRect(x: -1280, y: -720, width: 1280, height: 720),
                displayBounds: [negativeDisplay]
            )
        )
        XCTAssertFalse(
            detector.isFullscreenFrame(
                CGRect(x: -1280, y: 0, width: 1280, height: 720),
                displayBounds: [negativeDisplay]
            )
        )
    }

    func testUnregisteredDisplayDoesNotFallbackOrMutateRegisteredDisplayFrames() {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 901,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 902,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([outputA])
        manager.reconcileMonitors(availableDisplays: [901])
        let engineA = DwindleEngine(gapsIn: 5, gapsOut: 10)
        manager.registerDwindleEngine(engineA, on: 901)
        manager.assignWindow(wid: 911, to: 1)
        let framesA = manager.retileMonitor(901, apply: false)
        let globalFallback = CGRect(x: 7000, y: 7000, width: 100, height: 100)
        manager.boundsProvider = { globalFallback }

        XCTAssertEqual(manager.tilingBounds(for: 9999), .zero)
        XCTAssertEqual(manager.fullscreenBounds(for: 9999), .zero)
        XCTAssertNil(manager.resolvedDwindleEngine(on: 9999))
        XCTAssertTrue(manager.retileMonitor(9999, apply: false).isEmpty)
        XCTAssertEqual(manager.currentFrames(on: 901), framesA)

        let preparedEngineB = DwindleEngine(gapsIn: 5, gapsOut: 10)
        manager.registerDwindleEngine(preparedEngineB, on: outputB.displayID)
        XCTAssertNil(manager.resolvedDwindleEngine(on: outputB.displayID))
        XCTAssertTrue(manager.retileMonitor(outputB.displayID, apply: false).isEmpty)
        XCTAssertTrue(preparedEngineB.managedWindowSet.isEmpty)
        XCTAssertEqual(manager.currentFrames(on: 901), framesA)

        let legacyManager = WorkspaceManager()
        legacyManager.boundsProvider = { globalFallback }
        XCTAssertEqual(legacyManager.tilingBounds(for: 9999), globalFallback)
    }

    func testDisconnectedBindingIsNotResolvedAndUnregisteredFocusIsRejected() {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 1001,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 1002,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [1001, 1002])
        manager.bindWorkspace(2, toDisplay: 1002)
        manager.setFocusedMonitor(1002)

        manager.registerOutputs([outputA])
        manager.reconcileMonitors(availableDisplays: [1001])

        XCTAssertNil(manager.displayID(forWorkspace: 2))
        XCTAssertEqual(
            manager.targetDisplayForWorkspaceAssignment(2, resolvedDisplayID: 1001),
            1001
        )
        let focusedBefore = manager.focusedMonitorID
        XCTAssertFalse(manager.setFocusedMonitor(1002))
        XCTAssertEqual(manager.focusedMonitorID, focusedBefore)

        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [1001, 1002])
        XCTAssertEqual(manager.displayID(forWorkspace: 2), 1002)
        XCTAssertTrue(manager.setFocusedMonitor(1002))
    }

    func testFocusResolutionDoesNotBorrowTiledWindowFromAnotherDisplay() {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 1101,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 1102,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [1101, 1102])
        let engineA = DwindleEngine(gapsIn: 5, gapsOut: 10)
        manager.registerDwindleEngine(engineA, on: 1101)
        manager.assignWindow(wid: 1111, to: 1, on: 1101, pid: 9001)
        manager.assignWindow(wid: 1121, to: 2, on: 1102, pid: 9001)
        manager.stateStore.setFloating(1121, floating: true)
        _ = manager.retileMonitor(1101, apply: false)

        let resolution = manager.resolveFocus(
            windowID: 1121,
            bounds: CGRect(x: 2000, y: 100, width: 600, height: 400),
            pid: 9001
        )
        XCTAssertEqual(resolution?.displayID, 1102)
        XCTAssertEqual(resolution?.realWindowID, 1121)
        XCTAssertNil(resolution?.tiledWindowID)

        manager.setFocusedMonitor(1101)
        let ruleContext = manager.ruleContext(
            forWindow: 1199,
            bounds: CGRect(x: 2100, y: 200, width: 500, height: 400)
        )
        XCTAssertEqual(ruleContext.displayID, 1102)
        XCTAssertEqual(
            manager.targetDisplayForWorkspaceAssignment(
                7,
                resolvedDisplayID: ruleContext.displayID
            ),
            1102
        )
        XCTAssertEqual(manager.focusedMonitorID, 1101)
    }

    func testDisconnectAndReconnectPreservesWorkspaceLayoutTree() {
        let manager = WorkspaceManager()
        let outputA = DisplayOutput(
            displayID: 1201,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let outputB = DisplayOutput(
            displayID: 1202,
            frame: CGRect(x: 1920, y: 0, width: 1280, height: 1024),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1280, height: 987),
            appKitReferenceMaxY: 1024
        )
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [1201, 1202])
        manager.setLayoutTarget(.dwindle, on: 1202)
        manager.setActiveWorkspace(2, for: 1202)
        let oldEngine = DwindleEngine(gapsIn: 4, gapsOut: 8)
        manager.registerDwindleEngine(oldEngine, on: 1202)
        manager.assignWindow(wid: 1211, to: 2, on: 1202)
        _ = manager.retileMonitor(1202, apply: false)
        XCTAssertEqual(oldEngine.managedWindowSet, Set([1211]))
        let oldFrames = manager.currentFrames(on: 1202)

        manager.registerOutputs([outputA])
        manager.reconcileMonitors(availableDisplays: [1201])
        XCTAssertTrue(manager.currentFrames(on: 1202).isEmpty)
        XCTAssertTrue(oldEngine.managedWindowSet.isSuperset(of: [1211]))

        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [1201, 1202])
        XCTAssertEqual(manager.activeWorkspace(for: 1202), 2)
        XCTAssertTrue(manager.resolvedDwindleEngine(on: 1202) === oldEngine)
        XCTAssertEqual(oldEngine.managedWindowSet, Set([1211]))
        XCTAssertEqual(manager.currentFrames(on: 1202), oldFrames)
    }

    func testExplicitDisconnectedLayoutRemovalDropsWorkspaceState() {
        let manager = WorkspaceManager()
        let output = DisplayOutput(
            displayID: 1301,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([output])
        manager.reconcileMonitors(availableDisplays: [1301])
        let engine = DwindleEngine(gapsIn: 4, gapsOut: 8)
        manager.registerDwindleEngine(engine, on: 1301)
        manager.assignWindow(wid: 1311, to: 1, on: 1301)
        _ = manager.retileMonitor(1301, apply: false)
        manager.registerOutputs([])
        XCTAssertTrue(manager.removeDisconnectedDisplayLayoutState(1301))
        XCTAssertNil(manager.resolvedDwindleEngine(
            for: WorkspaceID(displayID: 1301, number: 1)
        ))
        XCTAssertTrue(manager.currentFrames(on: 1301).isEmpty)
    }
}

