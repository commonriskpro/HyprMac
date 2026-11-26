import XCTest
import Cocoa
import CoreGraphics
@testable import HyprMac

@MainActor
final class MouseAwareWorkspaceTests: XCTestCase {
    private let primaryID: CGDirectDisplayID = 2001
    private let rightID: CGDirectDisplayID = 2002

    private var primary: DisplayOutput {
        DisplayOutput(
            displayID: primaryID,
            appKitFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            appKitVisibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1043),
            appKitReferenceMaxY: 1080
        )
    }

    private var right: DisplayOutput {
        DisplayOutput(
            displayID: rightID,
            appKitFrame: CGRect(x: 1920, y: -360, width: 2560, height: 1440),
            appKitVisibleFrame: CGRect(x: 1920, y: -360, width: 2560, height: 1403),
            appKitReferenceMaxY: 1080
        )
    }

    private var rightPoint: CGPoint {
        CGPoint(x: 2500, y: 400)
    }

    private func makeManager() -> WorkspaceManager {
        let manager = WorkspaceManager()
        manager.registerOutputs([primary, right])
        manager.reconcileMonitors(availableDisplays: [primaryID, rightID])
        manager.setLayoutTarget(.dwindle, on: primaryID)
        manager.setLayoutTarget(.dwindle, on: rightID)
        manager.setFocusedMonitor(primaryID)
        return manager
    }

    private func withoutAnimations<T>(_ body: () throws -> T) rethrows -> T {
        let oldConfig = AnimationEngine.shared.config
        AnimationEngine.shared.config.animationsEnabled = false
        defer { AnimationEngine.shared.config = oldConfig }
        return try body()
    }

    private func withoutAnimations<T>(_ body: () async throws -> T) async rethrows -> T {
        let oldConfig = AnimationEngine.shared.config
        AnimationEngine.shared.config.animationsEnabled = false
        defer { AnimationEngine.shared.config = oldConfig }
        return try await body()
    }

    func testPointConversionAndAppKitPointerHitTesting() {
        let cgPoint = DisplayOutput.cgPoint(
            forAppKitPoint: CGPoint(x: 2400, y: 600),
            referenceMaxY: 1080
        )
        XCTAssertEqual(cgPoint, CGPoint(x: 2400, y: 480))
        XCTAssertEqual(
            DisplayOutput.appKitPoint(forCGPoint: cgPoint, referenceMaxY: 1080),
            CGPoint(x: 2400, y: 600)
        )

        let left = DisplayOutput(
            displayID: 10,
            appKitFrame: CGRect(x: -1440, y: 216, width: 1440, height: 864),
            appKitVisibleFrame: CGRect(x: -1440, y: 216, width: 1440, height: 864),
            appKitReferenceMaxY: 1080
        )
        let above = DisplayOutput(
            displayID: 11,
            appKitFrame: CGRect(x: 0, y: 1080, width: 1920, height: 900),
            appKitVisibleFrame: CGRect(x: 0, y: 1080, width: 1920, height: 900),
            appKitReferenceMaxY: 1080
        )

        XCTAssertEqual(
            DisplayOutput.resolveAppKitPointer(
                point: CGPoint(x: -100, y: 500),
                displays: [primary, left, above],
                focusedDisplayID: primaryID
            )?.displayID,
            left.displayID
        )
        XCTAssertEqual(
            DisplayOutput.resolveAppKitPointer(
                point: CGPoint(x: 500, y: 1200),
                displays: [primary, left, above],
                focusedDisplayID: primaryID
            )?.displayID,
            above.displayID
        )
        XCTAssertEqual(
            DisplayOutput.resolveAppKitPointer(
                point: CGPoint(x: 1920, y: 500),
                displays: [primary, right],
                focusedDisplayID: rightID
            )?.displayID,
            rightID
        )
        XCTAssertEqual(
            DisplayOutput.resolveAppKitPointer(
                point: CGPoint(x: 1919.5, y: 500),
                displays: [primary, right],
                focusedDisplayID: rightID
            )?.displayID,
            primaryID
        )
        XCTAssertEqual(
            DisplayOutput.resolveAppKitPointer(
                point: CGPoint(x: 1920, y: 500),
                displays: [primary, right],
                focusedDisplayID: primaryID
            )?.displayID,
            rightID
        )
        XCTAssertEqual(
            DisplayOutput.resolveAppKitPointer(
                point: CGPoint(x: 500, y: 1079.5),
                displays: [primary, above],
                focusedDisplayID: above.displayID
            )?.displayID,
            primaryID
        )
        XCTAssertEqual(
            DisplayOutput.resolveAppKitPointer(
                point: CGPoint(x: 500, y: 1080),
                displays: [primary, above],
                focusedDisplayID: primaryID
            )?.displayID,
            above.displayID
        )
    }

    func testPointerFallbackUsesFocusedThenPrimaryAndNeverUnknownIDs() {
        let manager = makeManager()
        manager.setFocusedMonitor(rightID)

        let outside = CGPoint(x: 7000, y: 7000)
        let focusedFallback = manager.pointerDisplayResolution(at: outside)
        XCTAssertEqual(focusedFallback?.displayID, rightID)
        XCTAssertEqual(focusedFallback?.source, .focusedFallback)

        manager.registerOutputs([primary])
        manager.reconcileMonitors(availableDisplays: [primaryID])
        let disappearedDisplayFallback = manager.pointerDisplayResolution(at: rightPoint)
        XCTAssertEqual(disappearedDisplayFallback?.displayID, primaryID)
        XCTAssertEqual(disappearedDisplayFallback?.source, .focusedFallback)

        manager.focusedMonitorID = 99_999

        let primaryFallback = manager.pointerDisplayResolution(at: outside)
        XCTAssertEqual(primaryFallback?.displayID, primaryID)
        XCTAssertEqual(primaryFallback?.source, .primaryFallback)
        XCTAssertNil(manager.activeWorkspaceByMonitor[99_999])

        manager.registerOutputs([])
        XCTAssertNil(manager.displayIDUnderPointer(at: outside))
    }

    func testFallbackNeverCreatesWorkspaceOwnershipForPointerCommands() {
        withoutAnimations {
            let manager = makeManager()
            manager.assignWindow(wid: 450, to: 1, on: primaryID)
            manager.setLastFocused(450, for: 1)
            let outside = CGPoint(x: 7000, y: 7000)

            XCTAssertNil(manager.switchToWorkspaceUsingPointer(number: 8, at: outside))
            XCTAssertNil(
                manager.moveWindowToWorkspaceUsingPointer(
                    windowID: 450,
                    targetWorkspace: 8,
                    follow: true,
                    at: outside
                )
            )
            XCTAssertNil(
                manager.moveWindowToPointerMonitor(
                    windowID: 450,
                    follow: true,
                    at: outside
                )
            )
            XCTAssertNil(manager.focusMonitorUsingPointer(at: outside))
            XCTAssertNil(manager.workspaceMonitorBindings[8])
            XCTAssertEqual(manager.workspace(for: 450), 1)
            XCTAssertEqual(manager.focusedMonitorID, primaryID)

            manager.switchToWorkspace(number: 9, on: rightID)
            XCTAssertNil(manager.switchToWorkspaceUsingPointer(number: 9, at: outside))
            XCTAssertEqual(manager.activeWorkspace(for: rightID), 9)
            XCTAssertEqual(manager.focusedMonitorID, primaryID)
        }
    }

    func testSameWorkspaceNumberCanBeActiveOnBothMonitors() {
        withoutAnimations {
            let manager = makeManager()

            XCTAssertEqual(
                manager.switchToWorkspaceUsingPointer(number: 3, at: rightPoint),
                rightID
            )
            XCTAssertEqual(manager.activeWorkspace(for: rightID), 3)
            XCTAssertEqual(manager.focusedMonitorID, rightID)

            manager.switchToWorkspace(number: 5, on: primaryID)
            manager.switchToWorkspace(number: 2, on: rightID)
            manager.setFocusedMonitor(rightID)

            XCTAssertEqual(
                manager.switchToWorkspaceUsingPointer(number: 5, at: rightPoint),
                rightID
            )
            XCTAssertEqual(manager.activeWorkspace(for: primaryID), 5)
            XCTAssertEqual(manager.activeWorkspace(for: rightID), 5)
            XCTAssertEqual(manager.focusedMonitorID, rightID)
        }
    }

    func testMoveToWorkspaceAnchorsUnownedWorkspaceToPointer() {
        withoutAnimations {
            let manager = makeManager()
            manager.assignWindow(wid: 101, to: 1, on: primaryID)
            manager.setLastFocused(101, for: 1)

            XCTAssertEqual(
                manager.moveWindowToWorkspaceUsingPointer(
                    windowID: 101,
                    targetWorkspace: 4,
                    follow: true,
                    at: rightPoint
                ),
                rightID
            )
            XCTAssertEqual(manager.workspace(for: 101), 4)
            XCTAssertEqual(manager.activeWorkspace(for: rightID), 4)
            XCTAssertEqual(
                manager.workspaceID(for: 101),
                WorkspaceID(displayID: rightID, number: 4)
            )
            XCTAssertEqual(manager.focusedMonitorID, rightID)
        }
    }

    func testMoveToWorkspaceSilentKeepsPointerOwnershipWithoutFollowing() {
        withoutAnimations {
            let manager = makeManager()
            manager.assignWindow(wid: 102, to: 1, on: primaryID)
            manager.setLastFocused(102, for: 1)

            XCTAssertEqual(
                manager.moveWindowToWorkspaceUsingPointer(
                    windowID: 102,
                    targetWorkspace: 6,
                    follow: false,
                    at: rightPoint
                ),
                rightID
            )
            XCTAssertEqual(manager.workspace(for: 102), 6)
            XCTAssertEqual(
                manager.workspaceID(for: 102),
                WorkspaceID(displayID: rightID, number: 6)
            )
            XCTAssertEqual(manager.activeWorkspace(for: primaryID), 1)
            XCTAssertEqual(manager.activeWorkspace(for: rightID), 1)
            XCTAssertEqual(manager.focusedMonitorID, primaryID)
            XCTAssertFalse(manager.activeWindowIDs(on: rightID).contains(102))
        }
    }

    func testSilentMoveRestoresDeterministicSourceFocus() {
        withoutAnimations {
            let manager = makeManager()
            manager.assignWindow(wid: 460, to: 1, on: primaryID)
            manager.assignWindow(wid: 461, to: 1, on: primaryID)
            manager.setLastFocused(999, for: 1)
            manager.setFocusedMonitor(primaryID)

            XCTAssertEqual(
                manager.moveWindowToWorkspaceUsingPointer(
                    windowID: 460,
                    targetWorkspace: 8,
                    follow: false,
                    at: rightPoint,
                    restoreSourceFocus: true
                ),
                rightID
            )
            XCTAssertEqual(manager.workspace(for: 460), 8)
            XCTAssertEqual(manager.activeWorkspace(for: primaryID), 1)
            XCTAssertEqual(manager.focusedMonitorID, primaryID)
            XCTAssertEqual(manager.lastFocused(for: 1), 461)
        }
    }

    func testMoveToWorkspaceUsesPointerMonitorEvenWhenNumberExistsElsewhere() {
        withoutAnimations {
            let manager = makeManager()
            manager.switchToWorkspace(number: 3, on: primaryID)
            manager.switchToWorkspace(number: 2, on: rightID)
            manager.assignWindow(wid: 202, to: 2, on: rightID)
            manager.setFocusedMonitor(rightID)

            XCTAssertEqual(
                manager.moveWindowToWorkspaceUsingPointer(
                    windowID: 202,
                    targetWorkspace: 3,
                    follow: true,
                    at: rightPoint
                ),
                rightID
            )
            XCTAssertEqual(manager.workspace(for: 202), 3)
            XCTAssertEqual(manager.activeWorkspace(for: primaryID), 3)
            XCTAssertEqual(manager.activeWorkspace(for: rightID), 3)
            XCTAssertEqual(manager.focusedMonitorID, rightID)
        }
    }

    func testMoveWindowToPointerMonitorUsesItsActiveWorkspace() {
        withoutAnimations {
            let manager = makeManager()
            manager.setActiveWorkspace(2, for: rightID)
            manager.assignWindow(wid: 301, to: 1, on: primaryID)
            manager.setLastFocused(301, for: 1)

            XCTAssertEqual(
                manager.moveWindowToPointerMonitor(
                    windowID: 301,
                    follow: true,
                    at: rightPoint
                ),
                rightID
            )
            XCTAssertEqual(manager.activeWorkspace(for: rightID), 2)
            XCTAssertEqual(manager.workspace(for: 301), 2)
            XCTAssertEqual(manager.focusedMonitorID, rightID)
        }
    }

    func testPointerCommandsAreSafeWithoutRegisteredTopology() {
        withoutAnimations {
            let manager = WorkspaceManager()
            manager.assignWindow(wid: 401, to: 1)

            XCTAssertNil(
                manager.switchToWorkspaceUsingPointer(number: 3, at: rightPoint)
            )
            XCTAssertNil(
                manager.moveWindowToWorkspaceUsingPointer(
                    windowID: 401,
                    targetWorkspace: 3,
                    follow: true,
                    at: rightPoint
                )
            )
            XCTAssertEqual(manager.workspace(for: 401), 1)
        }
    }

    func testDefaultBindingForMoveWindowToPointerMonitor() {
        let binding = HyprConfig.defaultDesktop.bindings.first {
            $0.dispatcher == "movewindow" && $0.args == "mon:mouse"
        }
        XCTAssertNotNil(binding)
        XCTAssertEqual(binding?.mod, "ALT CTRL")
        XCTAssertEqual(binding?.key, "M")
    }

    func testKeybindManagerCapturesPointerBeforeAsyncDispatch() async {
        let recorder = PointerContextRecorder()
        let expectation = expectation(description: "pointer-aware keybinding dispatched")
        let expectedPoint = CGPoint(x: 2222, y: 333)
        let expectedWindow = FocusedWindowInfo(
            windowID: 501,
            processID: 50,
            appName: "Test",
            title: "Test",
            bounds: CGRect(x: 100, y: 100, width: 400, height: 300),
            appkitFrame: CGRect(x: 100, y: 100, width: 400, height: 300)
        )
        let manager = KeybindManager(
            pointerLocationProvider: { expectedPoint },
            focusedWindowProvider: { expectedWindow }
        )

        let keyCode = KeyCodeMapping.keyCode(for: "M")!
        _ = manager.register(
            flags: .maskAlternate,
            keyCode: keyCode,
            action: {},
            pointerAction: { context in
                recorder.point = context.appKitLocation
                recorder.windowID = context.focusedWindow?.windowID
                expectation.fulfill()
            }
        )

        let event = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true)!
        event.flags = .maskAlternate
        _ = manager.handleEvent(proxy: nil, type: .keyDown, event: event)

        await fulfillment(of: [expectation], timeout: 1.0)
        XCTAssertEqual(recorder.point, expectedPoint)
        XCTAssertEqual(recorder.windowID, expectedWindow.windowID)
    }

    func testCapturedTopologyAbortsAfterHotplugBeforeAsyncDispatch() async {
        await withoutAnimations {
            let shared = WorkspaceManager.shared
            shared.reset()
            defer {
                shared.onWorkspaceChange = nil
                shared.onMoveToWorkspace = nil
                shared.reset()
            }

            shared.registerOutputs([primary, right])
            shared.reconcileMonitors(availableDisplays: [primaryID, rightID])
            shared.setLayoutTarget(.dwindle, on: primaryID)
            shared.setLayoutTarget(.dwindle, on: rightID)
            shared.setFocusedMonitor(primaryID)

            let workspaceChange = expectation(description: "stale pointer command must not run")
            workspaceChange.isInverted = true
            shared.onWorkspaceChange = { _ in workspaceChange.fulfill() }

            let pointer = rightPoint
            let manager = KeybindManager(
                pointerLocationProvider: { pointer },
                focusedWindowProvider: { nil }
            )
            manager.register(
                binding: HyprBinding(
                    mod: "ALT",
                    key: "3",
                    dispatcher: "workspace",
                    args: "3"
                )
            )

            let event = CGEvent(
                keyboardEventSource: nil,
                virtualKey: KeyCodeMapping.keyCode(for: "3")!,
                keyDown: true
            )!
            event.flags = .maskAlternate
            _ = manager.handleEvent(proxy: nil, type: .keyDown, event: event)

            shared.registerOutputs([primary])
            shared.reconcileMonitors(availableDisplays: [primaryID])

            await fulfillment(of: [workspaceChange], timeout: 0.15)
            XCTAssertEqual(shared.activeWorkspace(for: primaryID), 1)
            XCTAssertNil(shared.workspaceMonitorBindings[3])
        }
    }

    func testMissingFocusedWindowCaptureAbortsRequiredWindowCommand() async {
        await withoutAnimations {
            let shared = WorkspaceManager.shared
            shared.reset()
            defer {
                shared.onWorkspaceChange = nil
                shared.onMoveToWorkspace = nil
                shared.reset()
            }

            shared.registerOutputs([primary, right])
            shared.reconcileMonitors(availableDisplays: [primaryID, rightID])
            shared.setLayoutTarget(.dwindle, on: primaryID)
            shared.setLayoutTarget(.dwindle, on: rightID)
            shared.assignWindow(wid: 701, to: 1, on: primaryID)
            shared.setFocusedMonitor(primaryID)

            let move = expectation(description: "move must not run without captured focus")
            move.isInverted = true
            shared.onMoveToWorkspace = { _, _ in move.fulfill() }

            let pointer = rightPoint
            let manager = KeybindManager(
                pointerLocationProvider: { pointer },
                focusedWindowProvider: { nil }
            )
            manager.register(
                binding: HyprBinding(
                    mod: "ALT SHIFT",
                    key: "8",
                    dispatcher: "movetoworkspace",
                    args: "8"
                )
            )

            let event = CGEvent(
                keyboardEventSource: nil,
                virtualKey: KeyCodeMapping.keyCode(for: "8")!,
                keyDown: true
            )!
            event.flags = [.maskAlternate, .maskShift]
            _ = manager.handleEvent(proxy: nil, type: .keyDown, event: event)

            await fulfillment(of: [move], timeout: 0.15)
            XCTAssertEqual(shared.workspace(for: 701), 1)
            XCTAssertNil(shared.workspaceMonitorBindings[8])
        }
    }

    func testKeybindDispatcherSupportsMouseMonitorAndMoveWindowSyntax() {
        withoutAnimations {
            let shared = WorkspaceManager.shared
            shared.reset()
            defer {
                shared.onWorkspaceChange = nil
                shared.onMoveToWorkspace = nil
                shared.reset()
            }

            shared.registerOutputs([primary, right])
            shared.reconcileMonitors(availableDisplays: [primaryID, rightID])
            shared.setLayoutTarget(.dwindle, on: primaryID)
            shared.setLayoutTarget(.dwindle, on: rightID)
            shared.setActiveWorkspace(2, for: rightID)
            shared.setFocusedMonitor(primaryID)
            shared.assignWindow(wid: 601, to: 1, on: primaryID)
            shared.setLastFocused(601, for: 1)

            let focusedWindow = FocusedWindowInfo(
                windowID: 601,
                processID: 60,
                appName: "Test",
                title: "Test",
                bounds: CGRect(x: 100, y: 100, width: 400, height: 300),
                appkitFrame: CGRect(x: 100, y: 100, width: 400, height: 300)
            )
            let context = PointerBindingContext(
                appKitLocation: rightPoint,
                focusedWindow: focusedWindow
            )
            let pointer = rightPoint
            let manager = KeybindManager(
                pointerLocationProvider: { pointer },
                focusedWindowProvider: { focusedWindow }
            )

            manager.dispatch(
                binding: HyprBinding(
                    mod: "ALT CTRL",
                    key: "M",
                    dispatcher: "focusmonitor",
                    args: "mouse"
                ),
                pointerContext: context
            )
            XCTAssertEqual(shared.focusedMonitorID, rightID)

            manager.dispatch(
                binding: HyprBinding(
                    mod: "ALT CTRL",
                    key: "M",
                    dispatcher: "movewindow",
                    args: "mon:mouse"
                ),
                pointerContext: context
            )
            XCTAssertEqual(shared.activeWorkspace(for: rightID), 2)
            XCTAssertEqual(shared.workspace(for: 601), 2)
            XCTAssertEqual(shared.focusedMonitorID, rightID)

            let silentContext = PointerBindingContext(
                appKitLocation: CGPoint(x: 500, y: 500),
                focusedWindow: focusedWindow
            )
            manager.dispatch(
                binding: HyprBinding(
                    mod: "ALT SHIFT",
                    key: "7",
                    dispatcher: "movetoworkspacesilent",
                    args: "7"
                ),
                pointerContext: silentContext
            )
            XCTAssertEqual(shared.workspace(for: 601), 7)
            XCTAssertEqual(
                shared.workspaceID(for: 601),
                WorkspaceID(displayID: primaryID, number: 7)
            )
            XCTAssertEqual(shared.activeWorkspace(for: primaryID), 1)
            XCTAssertEqual(shared.focusedMonitorID, rightID)
        }
    }

    func testParsedBindingsEndToEndRespectOwnerSilentAndPointerMove() async {
        await withoutAnimations {
            let shared = WorkspaceManager.shared
            shared.reset()
            defer {
                shared.onWorkspaceChange = nil
                shared.onMoveToWorkspace = nil
                shared.reset()
            }

            let config = ConfigParser.parse(text: """
            bind = ALT, 1, workspace, 1
            bind = ALT SHIFT, 1, movetoworkspace, 1
            bind = ALT SHIFT, 4, movetoworkspacesilent, 4
            bind = ALT CTRL, M, movewindow, mon:mouse
            bind = ALT CTRL, F, focusmonitor, mouse
            """)
            XCTAssertEqual(config.bindings.count, 5)

            shared.registerOutputs([primary, right])
            shared.reconcileMonitors(availableDisplays: [primaryID, rightID])
            shared.setLayoutTarget(.dwindle, on: primaryID)
            shared.setLayoutTarget(.dwindle, on: rightID)
            shared.switchToWorkspace(number: 3, on: primaryID)
            shared.switchToWorkspace(number: 1, on: rightID)
            shared.assignWindow(wid: 801, to: 3, on: primaryID)
            shared.setLastFocused(801, for: 3)
            shared.setFocusedMonitor(primaryID)

            let pointer = CGPoint(x: 500, y: 500)
            let focusBox = MutableFocusBox(window: windowInfo(id: 801))
            let manager = KeybindManager(
                pointerLocationProvider: { pointer },
                focusedWindowProvider: { focusBox.window }
            )
            manager.register(bindings: config.bindings)

            let workspaceOwner = expectation(description: "Alt+1 switches local workspace")
            shared.onWorkspaceChange = { _ in workspaceOwner.fulfill() }
            dispatchKey(manager, key: "1", flags: .maskAlternate)
            await fulfillment(of: [workspaceOwner], timeout: 1.0)
            shared.onWorkspaceChange = nil
            XCTAssertEqual(shared.activeWorkspace(for: primaryID), 1)
            XCTAssertEqual(shared.activeWorkspace(for: rightID), 1)
            XCTAssertEqual(shared.focusedMonitorID, primaryID)

            let moveToOwner = expectation(description: "Alt+Shift+1 moves to local workspace")
            shared.onMoveToWorkspace = { wid, ws in
                if wid == 801 && ws == 1 { moveToOwner.fulfill() }
            }
            dispatchKey(manager, key: "1", flags: [.maskAlternate, .maskShift])
            await fulfillment(of: [moveToOwner], timeout: 1.0)
            shared.onMoveToWorkspace = nil
            XCTAssertEqual(shared.workspace(for: 801), 1)
            XCTAssertEqual(shared.activeWorkspace(for: primaryID), 1)
            XCTAssertEqual(shared.activeWorkspace(for: rightID), 1)
            XCTAssertEqual(shared.focusedMonitorID, primaryID)
            XCTAssertTrue(shared.activeWindowIDs(on: primaryID).contains(801))

            shared.setFocusedMonitor(primaryID)
            shared.assignWindow(wid: 802, to: 3, on: primaryID)
            shared.setLastFocused(802, for: 3)
            focusBox.window = windowInfo(id: 802)

            let silentMove = expectation(description: "silent move keeps source focus")
            shared.onMoveToWorkspace = { wid, ws in
                if wid == 802 && ws == 4 { silentMove.fulfill() }
            }
            dispatchKey(manager, key: "4", flags: [.maskAlternate, .maskShift])
            await fulfillment(of: [silentMove], timeout: 1.0)
            shared.onMoveToWorkspace = nil
            XCTAssertEqual(shared.workspace(for: 802), 4)
            XCTAssertEqual(
                shared.workspaceID(for: 802),
                WorkspaceID(displayID: primaryID, number: 4)
            )
            XCTAssertEqual(shared.focusedMonitorID, primaryID)
            XCTAssertFalse(shared.activeWindowIDs(on: primaryID).contains(802))

            shared.switchToWorkspace(number: 3, on: primaryID)
            shared.switchToWorkspace(number: 1, on: rightID)
            shared.assignWindow(wid: 803, to: 1, on: rightID)
            shared.setLastFocused(803, for: 1)
            shared.setFocusedMonitor(rightID)
            focusBox.window = windowInfo(id: 803)

            let pointerMove = expectation(description: "mon:mouse moves active window to A")
            shared.onMoveToWorkspace = { wid, ws in
                if wid == 803 && ws == 3 { pointerMove.fulfill() }
            }
            manager.dispatch(
                binding: HyprBinding(
                    mod: "ALT CTRL",
                    key: "M",
                    dispatcher: "movewindow",
                    args: "mon:mouse"
                ),
                pointerContext: PointerBindingContext(
                    appKitLocation: CGPoint(x: 500, y: 500),
                    focusedWindow: windowInfo(id: 803)
                )
            )
            await fulfillment(of: [pointerMove], timeout: 1.0)
            shared.onMoveToWorkspace = nil
            XCTAssertEqual(shared.workspace(for: 803), 3)
            XCTAssertEqual(shared.activeWorkspace(for: primaryID), 3)
            XCTAssertEqual(shared.focusedMonitorID, primaryID)
            XCTAssertTrue(shared.activeWindowIDs(on: primaryID).contains(803))

            shared.setFocusedMonitor(rightID)
            let focusPointer = expectation(description: "focusmonitor mouse focuses A")
            shared.onWorkspaceChange = { _ in focusPointer.fulfill() }
            dispatchKey(
                manager,
                key: "F",
                flags: [.maskAlternate, .maskControl]
            )
            await fulfillment(of: [focusPointer], timeout: 1.0)
            shared.onWorkspaceChange = nil
            XCTAssertEqual(shared.focusedMonitorID, primaryID)
        }
    }

    private func dispatchKey(
        _ manager: KeybindManager,
        key: String,
        flags: CGEventFlags
    ) {
        let event = CGEvent(
            keyboardEventSource: nil,
            virtualKey: KeyCodeMapping.keyCode(for: key)!,
            keyDown: true
        )!
        event.flags = flags
        _ = manager.handleEvent(proxy: nil, type: .keyDown, event: event)
    }

    private func windowInfo(id: CGWindowID) -> FocusedWindowInfo {
        FocusedWindowInfo(
            windowID: id,
            processID: 80,
            appName: "Test",
            title: "Test \(id)",
            bounds: CGRect(x: 100, y: 100, width: 400, height: 300),
            appkitFrame: CGRect(x: 100, y: 100, width: 400, height: 300)
        )
    }
}

private final class PointerContextRecorder: @unchecked Sendable {
    var point: CGPoint?
    var windowID: CGWindowID?
}

private final class MutableFocusBox: @unchecked Sendable {
    var window: FocusedWindowInfo?

    init(window: FocusedWindowInfo?) {
        self.window = window
    }
}
