import XCTest
import CoreGraphics
@testable import HyprMac

@MainActor
final class IndependentMonitorWorkspaceTests: XCTestCase {
    private let displayA: CGDirectDisplayID = 3001
    private let displayB: CGDirectDisplayID = 3002

    private var outputA: DisplayOutput {
        DisplayOutput(
            displayID: displayA,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
    }

    private var outputB: DisplayOutput {
        DisplayOutput(
            displayID: displayB,
            frame: CGRect(x: 1920, y: 0, width: 1600, height: 1200),
            visibleFrame: CGRect(x: 1920, y: 37, width: 1600, height: 1163),
            appKitReferenceMaxY: 1200
        )
    }

    private var pointOnB: CGPoint {
        CGPoint(x: 2400, y: 500)
    }

    private func makeManager() -> WorkspaceManager {
        let manager = WorkspaceManager()
        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [displayA, displayB])
        manager.setLayoutTarget(.dwindle, on: displayA)
        manager.setLayoutTarget(.dwindle, on: displayB)
        manager.setFocusedMonitor(displayA)
        return manager
    }

    private func withoutAnimations<T>(_ body: () throws -> T) rethrows -> T {
        let previous = AnimationEngine.shared.config
        AnimationEngine.shared.config.animationsEnabled = false
        defer { AnimationEngine.shared.config = previous }
        return try body()
    }

    func testBothMonitorsCanShowWorkspaceOneAndSwitchIndependently() {
        let manager = makeManager()
        manager.setActiveWorkspace(1, for: displayA)
        manager.setActiveWorkspace(1, for: displayB)
        manager.assignWindow(wid: 3101, to: 1, on: displayA)
        manager.assignWindow(wid: 3201, to: 1, on: displayB)

        XCTAssertEqual(manager.activeWorkspace(for: displayA), 1)
        XCTAssertEqual(manager.activeWorkspace(for: displayB), 1)
        XCTAssertEqual(manager.activeWindowIDs(on: displayA), [3101])
        XCTAssertEqual(manager.activeWindowIDs(on: displayB), [3201])

        withoutAnimations {
            manager.switchToWorkspace(number: 2, on: displayA)
        }

        XCTAssertEqual(manager.activeWorkspace(for: displayA), 2)
        XCTAssertEqual(manager.activeWorkspace(for: displayB), 1)
        XCTAssertEqual(manager.activeWindowIDs(on: displayB), [3201])
    }

    func testLegacyNumberOnlyAssignmentRefusesAmbiguousMultiMonitorTopology() {
        let manager = makeManager()
        manager.assignWindow(wid: 3091, to: 1)

        XCTAssertNil(manager.workspaceID(for: 3091))
    }

    func testPointerSwitchDoesNotChangeOtherMonitor() {
        let manager = makeManager()
        manager.setActiveWorkspace(1, for: displayA)
        manager.setActiveWorkspace(1, for: displayB)

        withoutAnimations {
            XCTAssertEqual(
                manager.switchToWorkspaceUsingPointer(number: 4, at: pointOnB),
                displayB
            )
        }

        XCTAssertEqual(manager.activeWorkspace(for: displayA), 1)
        XCTAssertEqual(manager.activeWorkspace(for: displayB), 4)
        XCTAssertEqual(manager.focusedMonitorID, displayB)
    }

    func testPointerMoveUsesSameNumberOnTargetMonitor() {
        let manager = makeManager()
        manager.setActiveWorkspace(2, for: displayA)
        manager.setActiveWorkspace(1, for: displayB)
        manager.assignWindow(wid: 3111, to: 1, on: displayA)

        withoutAnimations {
            XCTAssertEqual(
                manager.moveWindowToWorkspaceUsingPointer(
                    windowID: 3111,
                    targetWorkspace: 2,
                    follow: true,
                    at: pointOnB
                ),
                displayB
            )
        }

        XCTAssertEqual(
            manager.workspaceID(for: 3111),
            WorkspaceID(displayID: displayB, number: 2)
        )
        XCTAssertEqual(manager.activeWorkspace(for: displayA), 2)
        XCTAssertEqual(manager.activeWorkspace(for: displayB), 2)
        XCTAssertEqual(manager.focusedMonitorID, displayB)
        XCTAssertTrue(manager.activeWindowIDs(on: displayB).contains(3111))
    }

    func testMoveWorkspaceOneFromMonitorAToWorkspaceOneOnMonitorB() {
        let manager = makeManager()
        manager.setActiveWorkspace(1, for: displayA)
        manager.setActiveWorkspace(1, for: displayB)
        manager.assignWindow(wid: 3115, to: 1, on: displayA)

        withoutAnimations {
            manager.moveWindowToWorkspace(
                windowID: 3115,
                targetWorkspace: 1,
                follow: true,
                on: displayB
            )
        }

        XCTAssertEqual(
            manager.workspaceID(for: 3115),
            WorkspaceID(displayID: displayB, number: 1)
        )
        XCTAssertEqual(manager.activeWorkspace(for: displayA), 1)
        XCTAssertEqual(manager.activeWorkspace(for: displayB), 1)
        XCTAssertFalse(manager.activeWindowIDs(on: displayA).contains(3115))
        XCTAssertTrue(manager.activeWindowIDs(on: displayB).contains(3115))
        XCTAssertEqual(manager.focusedMonitorID, displayB)
    }

    func testSilentPointerMoveKeepsSourceMonitorFocused() {
        let manager = makeManager()
        manager.assignWindow(wid: 3121, to: 1, on: displayA)
        manager.setLastFocused(3121, for: WorkspaceID(displayID: displayA, number: 1))
        manager.setFocusedMonitor(displayA)

        withoutAnimations {
            _ = manager.moveWindowToWorkspaceUsingPointer(
                windowID: 3121,
                targetWorkspace: 3,
                follow: false,
                at: pointOnB,
                restoreSourceFocus: true
            )
        }

        XCTAssertEqual(
            manager.workspaceID(for: 3121),
            WorkspaceID(displayID: displayB, number: 3)
        )
        XCTAssertEqual(manager.activeWorkspace(for: displayA), 1)
        XCTAssertEqual(manager.activeWorkspace(for: displayB), 1)
        XCTAssertEqual(manager.focusedMonitorID, displayA)
    }

    func testLastFocusedHistoryIsKeyedByDisplayAndNumber() {
        let manager = makeManager()
        let keyA1 = WorkspaceID(displayID: displayA, number: 1)
        let keyB1 = WorkspaceID(displayID: displayB, number: 1)

        manager.setLastFocused(3151, for: keyA1)
        manager.setLastFocused(3251, for: keyB1)

        XCTAssertEqual(manager.lastFocused(for: keyA1), 3151)
        XCTAssertEqual(manager.lastFocused(for: keyB1), 3251)
    }

    func testUnminimizeUsesMinimizedWindowsDisplayWhenAnotherMonitorIsFocused() {
        let manager = makeManager()
        manager.setActiveWorkspace(1, for: displayA)
        manager.setActiveWorkspace(1, for: displayB)
        manager.assignWindow(wid: 3161, to: 1, on: displayB)
        manager.setWindowMinimized(3161, minimized: true)
        manager.setFocusedMonitor(displayA)

        let workspaceID = manager.unminimizeWindow(
            wid: 3161,
            on: displayB
        )

        XCTAssertEqual(workspaceID, WorkspaceID(displayID: displayB, number: 1))
        XCTAssertEqual(
            manager.workspaceID(for: 3161),
            WorkspaceID(displayID: displayB, number: 1)
        )
        XCTAssertFalse(manager.isMinimized(3161))
        XCTAssertEqual(manager.focusedMonitorID, displayA)
    }

    func testDisconnectedDisplayDoesNotUnparkWithZeroFrame() {
        let manager = makeManager()
        manager.setActiveWorkspace(1, for: displayB)
        manager.assignWindow(wid: 3171, to: 1, on: displayB)
        manager.setStoredFrame(outputB.visibleFrame, for: 3171)

        manager.registerOutputs([outputA])
        manager.reconcileMonitors(availableDisplays: [displayA])

        XCTAssertNil(
            manager.unparkFrame(
                forHiddenWindow: 3171,
                fallbackDisplayID: displayA
            )
        )
        XCTAssertFalse(manager.activeWindowIDs(on: displayA).contains(3171))
        XCTAssertEqual(
            manager.workspaceID(for: 3171),
            WorkspaceID(displayID: displayB, number: 1)
        )
    }

    func testPinnedWindowIsParkedWhileDisplayIsDisconnectedAndRestoredOnReconnect() {
        let manager = makeManager()
        manager.setActiveWorkspace(1, for: displayB)
        manager.assignWindow(wid: 3181, to: 1, on: displayB)
        manager.pinWindow(3181)
        manager.setStoredFrame(outputB.visibleFrame, for: 3181)

        var physicalFrames: [CGWindowID: CGRect] = [3181: outputB.visibleFrame]
        var hideCalls: [CGWindowID] = []
        var restoreCalls: [(CGWindowID, CGRect)] = []

        manager.registerOutputs([outputA])
        manager.reconcileMonitors(availableDisplays: [displayA])
        let disconnected = manager.convergeWindowVisibilityForCurrentTopology(
            getFrame: { physicalFrames[$0] },
            hide: { windowID in
                hideCalls.append(windowID)
                physicalFrames[windowID] = CGRect(
                    x: -6000,
                    y: -6000,
                    width: 600,
                    height: 400
                )
            },
            restore: { windowID, frame in
                restoreCalls.append((windowID, frame))
                physicalFrames[windowID] = frame
            }
        )

        XCTAssertTrue(disconnected.hidden.contains(3181))
        XCTAssertTrue(hideCalls.contains(3181))
        XCTAssertFalse(manager.activeWindowIDs().contains(3181))

        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [displayA, displayB])
        let reconnected = manager.convergeWindowVisibilityForCurrentTopology(
            getFrame: { physicalFrames[$0] },
            hide: { windowID in
                hideCalls.append(windowID)
                physicalFrames[windowID] = CGRect(
                    x: -6000,
                    y: -6000,
                    width: 600,
                    height: 400
                )
            },
            restore: { windowID, frame in
                restoreCalls.append((windowID, frame))
                physicalFrames[windowID] = frame
            }
        )

        XCTAssertTrue(reconnected.restored.contains(3181))
        XCTAssertTrue(restoreCalls.contains { $0.0 == 3181 })
        XCTAssertTrue(manager.activeWindowIDs(on: displayB).contains(3181))
    }

    func testHomonymousWorkspaceLayoutsRemainIsolated() {
        let manager = makeManager()
        let keyA1 = WorkspaceID(displayID: displayA, number: 1)
        let keyB1 = WorkspaceID(displayID: displayB, number: 1)
        let keyA2 = WorkspaceID(displayID: displayA, number: 2)
        let engineA1 = DwindleEngine(gapsIn: 4, gapsOut: 8)
        let engineB1 = DwindleEngine(gapsIn: 6, gapsOut: 12)
        let engineA2 = DwindleEngine(gapsIn: 4, gapsOut: 8)
        manager.registerDwindleEngine(engineA1, for: keyA1)
        manager.registerDwindleEngine(engineB1, for: keyB1)
        manager.registerDwindleEngine(engineA2, for: keyA2)

        manager.assignWindow(wid: 3131, to: 1, on: displayA)
        manager.assignWindow(wid: 3132, to: 1, on: displayA)
        manager.assignWindow(wid: 3231, to: 1, on: displayB)
        manager.assignWindow(wid: 3232, to: 1, on: displayB)
        let framesA1 = manager.retileWorkspace(keyA1, apply: false)
        let framesB1 = manager.retileWorkspace(keyB1, apply: false)

        manager.assignWindow(wid: 3133, to: 2, on: displayA)
        withoutAnimations {
            manager.switchToWorkspace(number: 2, on: displayA)
        }
        _ = manager.retileWorkspace(keyA2, apply: false)

        XCTAssertEqual(manager.currentFrames(for: keyA1), framesA1)
        XCTAssertEqual(manager.currentFrames(for: keyB1), framesB1)
        XCTAssertEqual(engineA1.managedWindowSet, Set([3131, 3132]))
        XCTAssertEqual(engineB1.managedWindowSet, Set([3231, 3232]))
        XCTAssertEqual(manager.currentFrames(on: displayA).keys.sorted(), [3133])
    }

    func testHotplugPreservesHomonymousNumbersWithoutRenumbering() {
        let manager = makeManager()
        manager.setActiveWorkspace(2, for: displayB)
        manager.assignWindow(wid: 3141, to: 1, on: displayA)
        manager.assignWindow(wid: 3241, to: 2, on: displayB)

        manager.registerOutputs([outputA])
        manager.reconcileMonitors(availableDisplays: [displayA])

        XCTAssertEqual(manager.activeWorkspace(for: displayA), 1)
        XCTAssertEqual(manager.activeWindowIDs(on: displayA), [3141])
        XCTAssertFalse(manager.activeWindowIDs().contains(3241))
        XCTAssertEqual(
            manager.workspaceID(for: 3241),
            WorkspaceID(displayID: displayB, number: 2)
        )

        manager.registerOutputs([outputA, outputB])
        manager.reconcileMonitors(availableDisplays: [displayA, displayB])

        XCTAssertEqual(manager.activeWorkspace(for: displayB), 2)
        XCTAssertEqual(manager.activeWindowIDs(on: displayB), [3241])
        XCTAssertEqual(
            manager.workspaceID(for: 3241),
            WorkspaceID(displayID: displayB, number: 2)
        )
    }

    func testRuleContextUsesWindowGeometryDisplayAndLocalActiveWorkspace() {
        let manager = makeManager()
        manager.setActiveWorkspace(3, for: displayB)
        manager.setFocusedMonitor(displayA)

        let context = manager.ruleContext(
            forWindow: 3999,
            bounds: CGRect(x: 2300, y: 200, width: 600, height: 400)
        )

        XCTAssertEqual(context.workspaceID, WorkspaceID(displayID: displayB, number: 3))
        XCTAssertEqual(
            manager.targetDisplayForWorkspaceAssignment(
                3,
                resolvedDisplayID: context.displayID
            ),
            displayB
        )
        XCTAssertEqual(manager.focusedMonitorID, displayA)
    }

    func testFocusResolutionBorrowsOnlyTiledWindowFromActiveWorkspace() {
        let manager = makeManager()
        let activeB = WorkspaceID(displayID: displayB, number: 1)
        let inactiveB = WorkspaceID(displayID: displayB, number: 2)
        manager.registerDwindleEngine(DwindleEngine(), for: activeB)
        manager.registerDwindleEngine(DwindleEngine(), for: inactiveB)
        manager.assignWindow(wid: 3281, to: activeB, pid: 9101)
        manager.assignWindow(wid: 3282, to: inactiveB, pid: 9101)
        manager.assignWindow(wid: 3283, to: inactiveB, pid: 9101)
        manager.stateStore.setFloating(3283, floating: true)
        _ = manager.retileWorkspace(activeB, apply: false)
        _ = manager.retileWorkspace(inactiveB, apply: false)

        let resolution = manager.resolveFocus(
            windowID: 3283,
            bounds: CGRect(x: 2200, y: 200, width: 600, height: 400),
            pid: 9101
        )

        XCTAssertEqual(resolution?.displayID, displayB)
        XCTAssertEqual(resolution?.tiledWindowID, 3281)
        XCTAssertNotEqual(resolution?.tiledWindowID, 3282)
    }
}
