import AppKit
import CoreGraphics
import Foundation

// MARK: - Snapshot model

public struct HyprCtlWorkspaceRef: Codable, Sendable, Equatable {
    public var id: Int
    public var name: String

    public init(id: Int, name: String) {
        self.id = id
        self.name = name
    }
}

public struct HyprCtlClientInfo: Codable, Sendable, Equatable {
    public var address: String
    public var mapped: Bool
    public var hidden: Bool
    public var at: [Int]
    public var size: [Int]
    public var workspace: HyprCtlWorkspaceRef
    public var floating: Bool
    public var monitor: UInt32
    public var `class`: String
    public var title: String
    public var pid: Int32
    public var fullscreen: Bool
    public var pinned: Bool
    public var focused: Bool

    public init(
        windowID: UInt32,
        hidden: Bool,
        frame: CGRect,
        workspace: HyprCtlWorkspaceRef,
        floating: Bool,
        monitor: UInt32,
        appClass: String,
        title: String,
        pid: Int32,
        fullscreen: Bool,
        pinned: Bool,
        focused: Bool
    ) {
        self.address = HyprCtlFormat.address(windowID)
        self.mapped = true
        self.hidden = hidden
        self.at = [Int(frame.origin.x.rounded()), Int(frame.origin.y.rounded())]
        self.size = [Int(frame.width.rounded()), Int(frame.height.rounded())]
        self.workspace = workspace
        self.floating = floating
        self.monitor = monitor
        self.class = appClass
        self.title = title
        self.pid = pid
        self.fullscreen = fullscreen
        self.pinned = pinned
        self.focused = focused
    }
}

public struct HyprCtlWorkspaceInfo: Codable, Sendable, Equatable {
    public var id: Int
    public var name: String
    public var monitor: String
    public var monitorID: UInt32
    public var windows: Int
    public var lastwindow: String
    public var active: Bool

    public init(
        id: Int, name: String, monitor: String, monitorID: UInt32,
        windows: Int, lastwindow: String, active: Bool
    ) {
        self.id = id
        self.name = name
        self.monitor = monitor
        self.monitorID = monitorID
        self.windows = windows
        self.lastwindow = lastwindow
        self.active = active
    }
}

public struct HyprCtlMonitorInfo: Codable, Sendable, Equatable {
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var x: Int
    public var y: Int
    public var scale: Double
    public var activeWorkspace: HyprCtlWorkspaceRef
    public var focused: Bool

    public init(
        id: UInt32, name: String, frame: CGRect, scale: Double,
        activeWorkspace: HyprCtlWorkspaceRef, focused: Bool
    ) {
        self.id = id
        self.name = name
        self.width = Int(frame.width.rounded())
        self.height = Int(frame.height.rounded())
        self.x = Int(frame.origin.x.rounded())
        self.y = Int(frame.origin.y.rounded())
        self.scale = scale
        self.activeWorkspace = activeWorkspace
        self.focused = focused
    }
}

public struct HyprCtlSnapshot: Sendable, Equatable {
    public var clients: [HyprCtlClientInfo]
    public var workspaces: [HyprCtlWorkspaceInfo]
    public var monitors: [HyprCtlMonitorInfo]

    public init(
        clients: [HyprCtlClientInfo] = [],
        workspaces: [HyprCtlWorkspaceInfo] = [],
        monitors: [HyprCtlMonitorInfo] = []
    ) {
        self.clients = clients
        self.workspaces = workspaces
        self.monitors = monitors
    }

    public var activeWindow: HyprCtlClientInfo? {
        clients.first { $0.focused }
    }

    public var activeWorkspace: HyprCtlWorkspaceInfo? {
        guard let monitor = monitors.first(where: { $0.focused }) ?? monitors.first else { return nil }
        return workspaces.first { $0.monitorID == monitor.id && $0.active }
    }
}

// MARK: - Formatting

public enum HyprCtlFormat {
    public static let specialWorkspaceID = -99

    public static func address(_ windowID: UInt32) -> String {
        "0x" + String(windowID, radix: 16)
    }

    public static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func text(_ c: HyprCtlClientInfo) -> String {
        """
        Window \(c.address.dropFirst(2)) -> \(c.title):
        \tmapped: \(c.mapped ? 1 : 0)
        \thidden: \(c.hidden ? 1 : 0)
        \tat: \(c.at[0]),\(c.at[1])
        \tsize: \(c.size[0]),\(c.size[1])
        \tworkspace: \(c.workspace.id) (\(c.workspace.name))
        \tfloating: \(c.floating ? 1 : 0)
        \tmonitor: \(c.monitor)
        \tclass: \(c.class)
        \ttitle: \(c.title)
        \tpid: \(c.pid)
        \tfullscreen: \(c.fullscreen ? 1 : 0)
        \tpinned: \(c.pinned ? 1 : 0)
        \tfocused: \(c.focused ? 1 : 0)
        """
    }

    public static func text(_ w: HyprCtlWorkspaceInfo) -> String {
        """
        workspace ID \(w.id) (\(w.name)) on monitor \(w.monitor):
        \tmonitorID: \(w.monitorID)
        \twindows: \(w.windows)
        \tlastwindow: \(w.lastwindow)
        \tactive: \(w.active ? 1 : 0)
        """
    }

    public static func text(_ m: HyprCtlMonitorInfo) -> String {
        """
        Monitor \(m.name) (ID \(m.id)):
        \t\(m.width)x\(m.height) at \(m.x)x\(m.y)
        \tactive workspace: \(m.activeWorkspace.id) (\(m.activeWorkspace.name))
        \tscale: \(String(format: "%.2f", m.scale))
        \tfocused: \(m.focused ? "yes" : "no")
        """
    }
}

// MARK: - Command routing

/// Everything a request needs from the running daemon, injectable for tests.
public struct HyprCtlBackend: Sendable {
    public var snapshot: @Sendable () -> HyprCtlSnapshot
    /// Runs a dispatcher. Returns false when the dispatcher name is unknown.
    public var dispatch: @Sendable (_ dispatcher: String, _ args: String) -> Bool
    public var reload: @Sendable () -> Void
    public var version: @Sendable () -> String

    public init(
        snapshot: @escaping @Sendable () -> HyprCtlSnapshot,
        dispatch: @escaping @Sendable (String, String) -> Bool,
        reload: @escaping @Sendable () -> Void,
        version: @escaping @Sendable () -> String = { HyprCtlCommands.versionString }
    ) {
        self.snapshot = snapshot
        self.dispatch = dispatch
        self.reload = reload
        self.version = version
    }
}

public enum HyprCtlCommands {
    public static let supportedCommands: [String] = [
        "activewindow", "activeworkspace", "clients", "dispatch",
        "monitors", "reload", "version", "workspaces"
    ]

    public static var versionString: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "HyprMac \(version ?? "dev")"
    }

    public static func handle(_ request: HyprCtlRequest, backend: HyprCtlBackend) -> String {
        switch request.command {
        case "version":
            let version = backend.version()
            return request.json ? HyprCtlFormat.json(["version": version]) : version

        case "reload":
            backend.reload()
            return "ok"

        case "dispatch":
            let parts = request.args.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let name = parts.first else { return "dispatch: missing dispatcher" }
            let dispatcherArgs = parts.count > 1
                ? String(parts[1]).trimmingCharacters(in: .whitespaces)
                : ""
            let dispatcher = name.lowercased()
            return backend.dispatch(dispatcher, dispatcherArgs)
                ? "ok"
                : "Invalid dispatcher: \(dispatcher)"

        case "clients":
            let clients = backend.snapshot().clients
            return request.json
                ? HyprCtlFormat.json(clients)
                : clients.map(HyprCtlFormat.text).joined(separator: "\n\n")

        case "activewindow":
            guard let window = backend.snapshot().activeWindow else {
                return request.json ? "{}" : "Invalid"
            }
            return request.json ? HyprCtlFormat.json(window) : HyprCtlFormat.text(window)

        case "workspaces":
            let workspaces = backend.snapshot().workspaces
            return request.json
                ? HyprCtlFormat.json(workspaces)
                : workspaces.map(HyprCtlFormat.text).joined(separator: "\n\n")

        case "activeworkspace":
            guard let workspace = backend.snapshot().activeWorkspace else {
                return request.json ? "{}" : "Invalid"
            }
            return request.json ? HyprCtlFormat.json(workspace) : HyprCtlFormat.text(workspace)

        case "monitors":
            let monitors = backend.snapshot().monitors
            return request.json
                ? HyprCtlFormat.json(monitors)
                : monitors.map(HyprCtlFormat.text).joined(separator: "\n\n")

        default:
            return "unknown request"
        }
    }

    /// Backend bound to the live daemon singletons. Hops to the main actor per call.
    public static let liveBackend = HyprCtlBackend(
        snapshot: {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated { HyprCtlLiveState.snapshot() }
            }
        },
        dispatch: { dispatcher, args in
            guard KeybindManager.supportedDispatchers.contains(dispatcher) else { return false }
            // Async: dispatchers such as `exit` must not block the reply.
            DispatchQueue.main.async {
                KeybindManager.shared.dispatch(
                    binding: HyprBinding(mod: "", key: "", dispatcher: dispatcher, args: args),
                    pointerContext: nil
                )
            }
            return true
        },
        reload: {
            DispatchQueue.main.async {
                KeybindManager.shared.reloadConfig()
            }
        }
    )

    public static let liveHandler: HyprCtlServer.Handler = { request in
        handle(request, backend: liveBackend)
    }
}

// MARK: - Live state collection

@MainActor
enum HyprCtlLiveState {
    static func snapshot() -> HyprCtlSnapshot {
        let manager = WorkspaceManager.shared
        let store = manager.stateStore
        let focusedMonitor = manager.focusedMonitorID
        let focusedWindow = WindowDetector.shared.fastFocusedWindow()
        let outputs = PointerTopologyRegistry.shared.allOutputs()

        var screensByID: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                screensByID[number.uint32Value] = screen
            }
        }
        func monitorName(_ id: CGDirectDisplayID) -> String {
            screensByID[id]?.localizedName ?? "display-\(id)"
        }

        let monitors = outputs.map { output -> HyprCtlMonitorInfo in
            let active = manager.activeWorkspace(for: output.displayID)
            return HyprCtlMonitorInfo(
                id: output.displayID,
                name: monitorName(output.displayID),
                frame: output.frame,
                scale: Double(screensByID[output.displayID]?.backingScaleFactor ?? 1.0),
                activeWorkspace: HyprCtlWorkspaceRef(id: active, name: String(active)),
                focused: output.displayID == focusedMonitor
            )
        }

        // One WindowServer round trip for owner, pid, title and bounds of every window.
        var cgInfo: [CGWindowID: [String: Any]] = [:]
        if let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] {
            for entry in list {
                if let number = entry[kCGWindowNumber as String] as? NSNumber {
                    cgInfo[number.uint32Value] = entry
                }
            }
        }
        var classByPid: [pid_t: String] = [:]

        var clients: [HyprCtlClientInfo] = []
        for wid in manager.windowOrder {
            let info = cgInfo[wid]
            let pid = (info?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            let isFocused = focusedWindow?.windowID == wid

            var frame = store.getStoredFrame(wid) ?? .zero
            if let boundsDict = info?[kCGWindowBounds as String] as? NSDictionary,
               let live = CGRect(dictionaryRepresentation: boundsDict) {
                if frame == .zero || !HiddenWindowPlacement.isParkedOrHidden(live) {
                    frame = live
                }
            }

            let appClass: String
            if let cached = classByPid[pid] {
                appClass = cached
            } else {
                let resolved = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                    ?? (info?[kCGWindowOwnerName as String] as? String)
                    ?? ""
                classByPid[pid] = resolved
                appClass = resolved
            }

            var title = (info?[kCGWindowName as String] as? String) ?? ""
            if title.isEmpty, isFocused, let focusedTitle = focusedWindow?.title {
                title = focusedTitle
            }

            let pinned = store.isPinned(wid)
            let workspaceRef: HyprCtlWorkspaceRef
            let monitor: CGDirectDisplayID
            let hidden: Bool
            if let special = manager.specialWorkspaceName(for: wid) {
                workspaceRef = HyprCtlWorkspaceRef(
                    id: HyprCtlFormat.specialWorkspaceID,
                    name: "special:\(special)"
                )
                monitor = store.workspaceID(for: wid)?.displayID ?? focusedMonitor
                hidden = !manager.activeSpecialWorkspaces.contains(special)
            } else if let workspaceID = store.workspaceID(for: wid) {
                workspaceRef = HyprCtlWorkspaceRef(id: workspaceID.number, name: String(workspaceID.number))
                monitor = workspaceID.displayID
                hidden = !pinned && manager.activeWorkspaceID(for: workspaceID.displayID) != workspaceID
            } else {
                continue
            }

            clients.append(HyprCtlClientInfo(
                windowID: wid,
                hidden: hidden,
                frame: frame,
                workspace: workspaceRef,
                floating: store.isFloating(wid),
                monitor: monitor,
                appClass: appClass,
                title: title,
                pid: pid,
                fullscreen: store.isFullscreen(wid),
                pinned: pinned,
                focused: isFocused
            ))
        }

        var workspaces: [HyprCtlWorkspaceInfo] = []
        for output in outputs {
            let active = manager.activeWorkspace(for: output.displayID)
            for number in 1...9 {
                let workspaceID = WorkspaceID(displayID: output.displayID, number: number)
                let windows = manager.windows(in: workspaceID).filter {
                    manager.specialWorkspaceName(for: $0) == nil
                }
                guard !windows.isEmpty || number == active else { continue }
                let last = manager.lastFocused(for: workspaceID) ?? windows.last
                workspaces.append(HyprCtlWorkspaceInfo(
                    id: number,
                    name: String(number),
                    monitor: monitorName(output.displayID),
                    monitorID: output.displayID,
                    windows: windows.count,
                    lastwindow: last.map(HyprCtlFormat.address) ?? "0x0",
                    active: number == active
                ))
            }
        }
        for name in manager.specialWorkspaces.keys.sorted() {
            let windows = manager.specialWindows(for: name)
            guard !windows.isEmpty else { continue }
            workspaces.append(HyprCtlWorkspaceInfo(
                id: HyprCtlFormat.specialWorkspaceID,
                name: "special:\(name)",
                monitor: monitorName(focusedMonitor),
                monitorID: focusedMonitor,
                windows: windows.count,
                lastwindow: windows.last.map(HyprCtlFormat.address) ?? "0x0",
                active: manager.activeSpecialWorkspaces.contains(name)
            ))
        }

        return HyprCtlSnapshot(clients: clients, workspaces: workspaces, monitors: monitors)
    }
}
