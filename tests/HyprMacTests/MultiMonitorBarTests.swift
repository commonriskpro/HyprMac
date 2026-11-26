import XCTest
import Cocoa
@testable import HyprMac

@MainActor
final class MultiMonitorBarTests: XCTestCase {
    func testTopologyReconcileAddsRemovesAndClosesRemovedPopover() {
        var topology = BarDisplayTopology(displayIDs: [101, 102])
        topology.presentPopover(on: 102)

        let transition = topology.reconcile(activeDisplayIDs: [101, 103])

        XCTAssertEqual(transition.added, [103])
        XCTAssertEqual(transition.removed, [102])
        XCTAssertEqual(transition.retained, [101])
        XCTAssertTrue(transition.popoverClosed)
        XCTAssertEqual(topology.displayIDs, [101, 103])
        XCTAssertNil(topology.popoverSession.displayID)
    }

    func testTopologyKeepsPopoverWhenAnchoredDisplayRemains() {
        var topology = BarDisplayTopology(displayIDs: [201, 202])
        topology.presentPopover(on: 202)

        let transition = topology.reconcile(activeDisplayIDs: [202])

        XCTAssertEqual(transition.added, [])
        XCTAssertEqual(transition.removed, [201])
        XCTAssertEqual(transition.retained, [202])
        XCTAssertFalse(transition.popoverClosed)
        XCTAssertEqual(topology.popoverSession.displayID, 202)
    }

    func testWorkspaceAndWindowTitleAreResolvedPerDisplay() {
        let manager = WorkspaceManager(stateStore: WindowStateStore())
        let left = DisplayOutput(
            displayID: 301,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 37, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
        let right = DisplayOutput(
            displayID: 302,
            frame: CGRect(x: 1920, y: -360, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 1920, y: -323, width: 2560, height: 1403),
            appKitReferenceMaxY: 1080
        )
        manager.registerOutputs([left, right])
        manager.setActiveWorkspace(3, for: 301)
        manager.setActiveWorkspace(5, for: 302)

        var cache = BarDisplayStateCache()
        cache.updateWindow(
            BarWindowContent(title: "Left", appName: "Terminal"),
            for: 301,
            workspace: 3
        )
        cache.updateWindow(
            BarWindowContent(title: "Right", appName: "Safari"),
            for: 302,
            workspace: 5
        )

        let leftBar = BarView(frame: NSRect(x: 0, y: 0, width: 1920, height: 32), workspaceCount: 6)
        let rightBar = BarView(frame: NSRect(x: 0, y: 0, width: 2560, height: 32), workspaceCount: 6)
        defer {
            leftBar.stopTimers()
            rightBar.stopTimers()
        }

        let leftContent = cache.content(
            for: 301,
            activeWorkspace: manager.activeWorkspace(for: 301)
        )
        let rightContent = cache.content(
            for: 302,
            activeWorkspace: manager.activeWorkspace(for: 302)
        )
        leftBar.updateActiveWorkspace(leftContent.workspace)
        leftBar.updateActiveWindow(
            title: leftContent.window.title,
            app: leftContent.window.appName
        )
        rightBar.updateActiveWorkspace(rightContent.workspace)
        rightBar.updateActiveWindow(
            title: rightContent.window.title,
            app: rightContent.window.appName
        )

        XCTAssertEqual(leftBar.activeWorkspaceID, 3)
        XCTAssertEqual(leftBar.currentAppName, "Terminal")
        XCTAssertEqual(leftBar.currentWindowTitle, "Left")
        XCTAssertEqual(rightBar.activeWorkspaceID, 5)
        XCTAssertEqual(rightBar.currentAppName, "Safari")
        XCTAssertEqual(rightBar.currentWindowTitle, "Right")
    }

    func testEveryBarExposesNineLocalWorkspacePills() {
        let bar = BarView(
            frame: NSRect(x: 0, y: 0, width: 1920, height: 32),
            workspaceCount: 9
        )
        defer { bar.stopTimers() }

        XCTAssertEqual(bar.workspaceIDs, Array(1...9))
        bar.updateActiveWorkspace(4)
        XCTAssertEqual(bar.activeWorkspaceID, 4)
    }

    func testWindowCacheMovesBetweenDisplaysAndClearsOnReconnect() {
        var cache = BarDisplayStateCache()
        let movedBounds = CGRect(x: 2100, y: 120, width: 900, height: 600)
        let content = BarWindowContent(
            title: "Same Window",
            appName: "Editor",
            windowID: 4242,
            bounds: movedBounds
        )

        XCTAssertNil(cache.updateWindow(content, for: 401, workspace: 1))
        XCTAssertEqual(cache.displayID(forWindow: 4242), 401)
        XCTAssertEqual(cache.updateWindow(content, for: 402, workspace: 2), 401)
        XCTAssertEqual(cache.displayID(forWindow: 4242), 402)
        XCTAssertEqual(cache.content(for: 401, activeWorkspace: 1).window, .empty)
        XCTAssertEqual(cache.content(for: 402, activeWorkspace: 2).window, content)

        cache.removeDisplay(402)
        XCTAssertNil(cache.displayID(forWindow: 4242))
        XCTAssertEqual(cache.content(for: 402, activeWorkspace: 3).window, .empty)

        XCTAssertNil(cache.updateWindow(content, for: 402, workspace: 1))
        XCTAssertEqual(cache.displayID(forWindow: 4242), 402)
        XCTAssertEqual(cache.content(for: 402, activeWorkspace: 1).window.title, "Same Window")
    }

    func testBarTitleClearsWhenActiveLocalWorkspaceIsEmpty() {
        let displayID: CGDirectDisplayID = 450
        var cache = BarDisplayStateCache()
        cache.updateWindow(
            BarWindowContent(title: "Workspace One", appName: "Editor"),
            for: displayID,
            workspace: 1
        )

        let bar = BarView(
            frame: NSRect(x: 0, y: 0, width: 1920, height: 32),
            workspaceCount: 9
        )
        defer { bar.stopTimers() }

        let first = cache.content(for: displayID, activeWorkspace: 1)
        bar.updateActiveWindow(title: first.window.title, app: first.window.appName)
        XCTAssertEqual(bar.currentWindowTitle, "Workspace One")

        let empty = cache.content(for: displayID, activeWorkspace: 2)
        bar.updateActiveWindow(title: empty.window.title, app: empty.window.appName)
        XCTAssertEqual(bar.currentWindowTitle, "")
        XCTAssertEqual(bar.currentAppName, "")
    }

    func testSecondaryNegativeScreenOffsetGeometry() {
        let screenFrame = NSRect(x: -2560, y: -1440, width: 2560, height: 1440)
        let frame = BarWindowGeometry.restingFrame(
            screenFrame: screenFrame,
            style: .floatingPill(horizontalMargin: 8, topMargin: 5),
            height: 32
        )

        XCTAssertEqual(frame.origin.x, -2552, accuracy: 0.01)
        XCTAssertEqual(frame.origin.y, -37, accuracy: 0.01)
        XCTAssertEqual(frame.width, 2544, accuracy: 0.01)
        XCTAssertEqual(frame.height, 32, accuracy: 0.01)
    }

    func testSecondaryOffsetGeometryWithSafeAreaTopInset() {
        let screenFrame = NSRect(x: 1920, y: -200, width: 2560, height: 1440)
        let frame = BarWindowGeometry.restingFrame(
            screenFrame: screenFrame,
            safeAreaInsets: BarSafeAreaInsets(top: 32),
            style: .floatingPill(horizontalMargin: 8, topMargin: 5),
            height: 32
        )

        XCTAssertEqual(frame.origin.x, 1928, accuracy: 0.01)
        XCTAssertEqual(frame.origin.y, 1171, accuracy: 0.01)
        XCTAssertEqual(frame.width, 2544, accuracy: 0.01)
    }

    func testDockedBarRespectsNotchSafeArea() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let frame = BarWindowGeometry.restingFrame(
            screenFrame: screenFrame,
            safeAreaInsets: BarSafeAreaInsets(top: 74),
            style: .docked,
            height: 32
        )

        XCTAssertEqual(frame.origin.x, 0, accuracy: 0.01)
        XCTAssertEqual(frame.origin.y, 876, accuracy: 0.01)
        XCTAssertEqual(frame.width, 1512, accuracy: 0.01)
        XCTAssertEqual(frame.height, 32, accuracy: 0.01)
    }

    func testSafeAreaReservedHeightMatchesBarBottomAndTilingReservation() {
        let screenFrame = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let safeArea = BarSafeAreaInsets(top: 74)
        let style: HyprBarStyle = .floatingPill(horizontalMargin: 8, topMargin: 5)
        let resting = BarWindowGeometry.restingFrame(
            screenFrame: screenFrame,
            safeAreaInsets: safeArea,
            style: style,
            height: 32
        )
        let reserved = BarWindowGeometry.reservedHeight(
            safeAreaInsets: safeArea,
            style: style,
            height: 32
        )

        XCTAssertEqual(reserved, 111, accuracy: 0.01)
        XCTAssertEqual(screenFrame.maxY - resting.minY, reserved, accuracy: 0.01)

        let output = DisplayOutput(
            displayID: 501,
            frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visibleFrame: CGRect(x: 0, y: 37, width: 1512, height: 945),
            appKitReferenceMaxY: 982
        )
        let tiling = CompositorDaemon.tilingBounds(for: output, barBottomY: reserved)
        XCTAssertEqual(tiling.origin.y, reserved, accuracy: 0.01)
        XCTAssertEqual(tiling.height, screenFrame.height - reserved, accuracy: 0.01)
    }

    func testNotificationDrawerAnchorsToProvidedScreenAndBar() {
        let screenFrame = NSRect(x: 2560, y: -300, width: 1920, height: 1080)
        let barFrame = NSRect(
            x: screenFrame.minX + 8,
            y: screenFrame.maxY - 37,
            width: screenFrame.width - 16,
            height: 32
        )
        let geometry = NotificationCenterDrawer.frameGeometry(
            screenFrame: screenFrame,
            anchorBarFrame: barFrame
        )

        XCTAssertEqual(
            geometry.openFrame.maxX,
            screenFrame.maxX - NotificationCenterDrawer.drawerMarginRight,
            accuracy: 0.01
        )
        XCTAssertEqual(geometry.openFrame.maxY, barFrame.minY - 10, accuracy: 0.01)
        XCTAssertEqual(geometry.closedFrame.origin.x, screenFrame.maxX, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(geometry.openFrame.height, 300)
    }

    func testWiFiAsyncResultRequiresOpenMatchingGeneration() {
        XCTAssertTrue(
            WiFiPopoverPanel.shouldApplyAsyncResult(
                isOpen: true,
                isCancelled: false,
                generation: 7,
                currentGeneration: 7
            )
        )
        XCTAssertFalse(
            WiFiPopoverPanel.shouldApplyAsyncResult(
                isOpen: false,
                isCancelled: false,
                generation: 7,
                currentGeneration: 7
            )
        )
        XCTAssertFalse(
            WiFiPopoverPanel.shouldApplyAsyncResult(
                isOpen: true,
                isCancelled: true,
                generation: 7,
                currentGeneration: 7
            )
        )
        XCTAssertFalse(
            WiFiPopoverPanel.shouldApplyAsyncResult(
                isOpen: true,
                isCancelled: false,
                generation: 6,
                currentGeneration: 7
            )
        )
    }

    func testRegistryWorkspaceCallbackSwitchesItsDisplayOnly() throws {
        guard let screen = NSScreen.screens.first,
              let displayID = screen.hyprDisplayID else {
            throw XCTSkip("No NSScreen available")
        }
        let manager = WorkspaceManager(stateStore: WindowStateStore())
        let outputs = DisplayOutput.currentDisplays()
        manager.registerOutputs(outputs)
        manager.reconcileMonitors(availableDisplays: outputs.map(\.displayID))
        XCTAssertTrue(manager.setFocusedMonitor(displayID))

        let otherActiveWorkspaces = outputs
            .filter { $0.displayID != displayID }
            .map { manager.activeWorkspace(for: $0.displayID) }
        let initialWorkspace = manager.activeWorkspace(for: displayID)
        let targetWorkspace = try XCTUnwrap(
            (1...9).first {
                $0 != initialWorkspace && !otherActiveWorkspaces.contains($0)
            }
        )

        let registry = HyprBarRegistry(workspaceManager: manager)
        defer {
            registry.hideAllBars()
        }
        registry.synchronize(screens: [screen])
        let bar = try XCTUnwrap(registry.bar(for: displayID))
        XCTAssertNotNil(bar.barView.onWorkspaceSelected)
        XCTAssertEqual(bar.barView.workspaceIDs, Array(1...9))

        bar.barView.onWorkspaceSelected?(targetWorkspace)

        XCTAssertEqual(manager.activeWorkspace(for: displayID), targetWorkspace)
        XCTAssertEqual(manager.focusedMonitorID, displayID)
        XCTAssertEqual(bar.barView.activeWorkspaceID, targetWorkspace)
        for output in outputs where output.displayID != displayID {
            XCTAssertTrue(otherActiveWorkspaces.contains(manager.activeWorkspace(for: output.displayID)))
        }

        bar.barView.openCalendarPopover()
        XCTAssertNotNil(bar.barView.calendarPopover)
        bar.setFullscreenAutoHide(true, animated: false)
        XCTAssertNil(bar.barView.calendarPopover)
        bar.setFullscreenAutoHide(false, animated: false)

        bar.barView.openCalendarPopover()
        XCTAssertNotNil(bar.barView.calendarPopover)
        registry.synchronize(screens: [screen])
        XCTAssertNotNil(bar.barView.calendarPopover)
        bar.closeAllPopovers(animate: false)
    }
}
