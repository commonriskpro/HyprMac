import XCTest
@testable import HyprMac

final class HyprCtlTests: XCTestCase {

    // MARK: - Request parsing

    func testParsePlainCommand() {
        XCTAssertEqual(HyprCtlRequest.parse("clients"), HyprCtlRequest(command: "clients"))
        XCTAssertEqual(HyprCtlRequest.parse("  Clients \n"), HyprCtlRequest(command: "clients"))
    }

    func testParseJsonFlagForms() {
        XCTAssertEqual(HyprCtlRequest.parse("j/clients"), HyprCtlRequest(command: "clients", json: true))
        XCTAssertEqual(HyprCtlRequest.parse("-j monitors"), HyprCtlRequest(command: "monitors", json: true))
        XCTAssertEqual(HyprCtlRequest.parse("/clients"), HyprCtlRequest(command: "/clients"))
    }

    func testParseDispatchKeepsArgsVerbatim() {
        let request = HyprCtlRequest.parse("dispatch exec open -a /Applications/Safari.app")
        XCTAssertEqual(request?.command, "dispatch")
        XCTAssertEqual(request?.args, "exec open -a /Applications/Safari.app")
        XCTAssertEqual(request?.json, false)
    }

    func testParseDoesNotTreatPathSlashAsFlagSeparator() {
        let request = HyprCtlRequest.parse("dispatch exec /usr/bin/true")
        XCTAssertEqual(request?.command, "dispatch")
        XCTAssertEqual(request?.args, "exec /usr/bin/true")
    }

    func testParseRejectsEmpty() {
        XCTAssertNil(HyprCtlRequest.parse(""))
        XCTAssertNil(HyprCtlRequest.parse("   "))
        XCTAssertNil(HyprCtlRequest.parse("j/"))
        XCTAssertNil(HyprCtlRequest.parse("-j"))
    }

    func testParseBatch() {
        let requests = HyprCtlRequest.parseBatch("[[BATCH]]j/clients; dispatch workspace 2 ;;version")
        XCTAssertEqual(requests, [
            HyprCtlRequest(command: "clients", json: true),
            HyprCtlRequest(command: "dispatch", args: "workspace 2"),
            HyprCtlRequest(command: "version")
        ])
        XCTAssertEqual(HyprCtlRequest.parseBatch("version"), [HyprCtlRequest(command: "version")])
        XCTAssertTrue(HyprCtlRequest.parseBatch("").isEmpty)
    }

    func testWireStringRoundTrips() {
        let request = HyprCtlRequest(command: "dispatch", args: "movetoworkspace 3", json: true)
        XCTAssertEqual(HyprCtlRequest.parse(request.wireString), request)
    }

    // MARK: - Command routing

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _dispatched: [(String, String)] = []
        private var _reloads = 0

        func record(_ dispatcher: String, _ args: String) {
            lock.lock(); _dispatched.append((dispatcher, args)); lock.unlock()
        }
        func recordReload() {
            lock.lock(); _reloads += 1; lock.unlock()
        }
        var dispatched: [(String, String)] {
            lock.lock(); defer { lock.unlock() }
            return _dispatched
        }
        var reloads: Int {
            lock.lock(); defer { lock.unlock() }
            return _reloads
        }
    }

    private func makeSnapshot() -> HyprCtlSnapshot {
        let ws1 = HyprCtlWorkspaceRef(id: 1, name: "1")
        let ws2 = HyprCtlWorkspaceRef(id: 2, name: "2")
        return HyprCtlSnapshot(
            clients: [
                HyprCtlClientInfo(
                    windowID: 0x1a2, hidden: false,
                    frame: CGRect(x: 10, y: 50, width: 800, height: 600),
                    workspace: ws1, floating: false, monitor: 1,
                    appClass: "com.mitchellh.ghostty", title: "zsh", pid: 111,
                    fullscreen: false, pinned: false, focused: true
                ),
                HyprCtlClientInfo(
                    windowID: 77, hidden: true,
                    frame: CGRect(x: 0, y: 0, width: 400, height: 300),
                    workspace: ws2, floating: true, monitor: 1,
                    appClass: "com.apple.Safari", title: "Start Page", pid: 222,
                    fullscreen: false, pinned: false, focused: false
                )
            ],
            workspaces: [
                HyprCtlWorkspaceInfo(id: 1, name: "1", monitor: "Built-in", monitorID: 1,
                                     windows: 1, lastwindow: "0x1a2", active: true),
                HyprCtlWorkspaceInfo(id: 2, name: "2", monitor: "Built-in", monitorID: 1,
                                     windows: 1, lastwindow: "0x4d", active: false)
            ],
            monitors: [
                HyprCtlMonitorInfo(id: 1, name: "Built-in",
                                   frame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                                   scale: 2.0, activeWorkspace: ws1, focused: true)
            ]
        )
    }

    private func makeBackend(_ recorder: Recorder, snapshot: HyprCtlSnapshot? = nil) -> HyprCtlBackend {
        let snap = snapshot ?? makeSnapshot()
        return HyprCtlBackend(
            snapshot: { snap },
            dispatch: { dispatcher, args in
                guard dispatcher != "bogus" else { return false }
                recorder.record(dispatcher, args)
                return true
            },
            reload: { recorder.recordReload() },
            version: { "HyprMac test" }
        )
    }

    private func run(_ raw: String, backend: HyprCtlBackend) -> String {
        HyprCtlCommands.handle(HyprCtlRequest.parse(raw)!, backend: backend)
    }

    func testDispatchRoutesNameAndArgs() {
        let recorder = Recorder()
        let backend = makeBackend(recorder)

        XCTAssertEqual(run("dispatch Workspace 3", backend: backend), "ok")
        XCTAssertEqual(run("dispatch exec open -a Safari", backend: backend), "ok")
        XCTAssertEqual(run("dispatch killactive", backend: backend), "ok")

        let calls = recorder.dispatched
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls[0].0, "workspace"); XCTAssertEqual(calls[0].1, "3")
        XCTAssertEqual(calls[1].0, "exec"); XCTAssertEqual(calls[1].1, "open -a Safari")
        XCTAssertEqual(calls[2].0, "killactive"); XCTAssertEqual(calls[2].1, "")
    }

    func testDispatchErrors() {
        let recorder = Recorder()
        let backend = makeBackend(recorder)
        XCTAssertEqual(run("dispatch bogus 1", backend: backend), "Invalid dispatcher: bogus")
        XCTAssertEqual(run("dispatch", backend: backend), "dispatch: missing dispatcher")
        XCTAssertTrue(recorder.dispatched.isEmpty)
    }

    func testReloadVersionAndUnknown() {
        let recorder = Recorder()
        let backend = makeBackend(recorder)
        XCTAssertEqual(run("reload", backend: backend), "ok")
        XCTAssertEqual(recorder.reloads, 1)
        XCTAssertEqual(run("version", backend: backend), "HyprMac test")
        XCTAssertEqual(run("nonsense", backend: backend), "unknown request")
    }

    func testClientsJson() throws {
        let backend = makeBackend(Recorder())
        let output = run("j/clients", backend: backend)
        let decoded = try JSONDecoder().decode([HyprCtlClientInfo].self, from: Data(output.utf8))
        XCTAssertEqual(decoded, makeSnapshot().clients)
        XCTAssertEqual(decoded[0].address, "0x1a2")
        XCTAssertEqual(decoded[0].at, [10, 50])
        XCTAssertEqual(decoded[0].size, [800, 600])
        XCTAssertTrue(output.contains("\"class\" : \"com.mitchellh.ghostty\""))
    }

    func testClientsText() {
        let output = run("clients", backend: makeBackend(Recorder()))
        XCTAssertTrue(output.contains("Window 1a2 -> zsh:"))
        XCTAssertTrue(output.contains("\tworkspace: 2 (2)"))
        XCTAssertTrue(output.contains("\tfloating: 1"))
    }

    func testActiveWindowAndWorkspace() throws {
        let backend = makeBackend(Recorder())
        let window = try JSONDecoder().decode(
            HyprCtlClientInfo.self, from: Data(run("j/activewindow", backend: backend).utf8))
        XCTAssertEqual(window.address, "0x1a2")

        let workspace = try JSONDecoder().decode(
            HyprCtlWorkspaceInfo.self, from: Data(run("j/activeworkspace", backend: backend).utf8))
        XCTAssertEqual(workspace.id, 1)
        XCTAssertTrue(workspace.active)

        let empty = makeBackend(Recorder(), snapshot: HyprCtlSnapshot())
        XCTAssertEqual(run("j/activewindow", backend: empty), "{}")
        XCTAssertEqual(run("activewindow", backend: empty), "Invalid")
        XCTAssertEqual(run("j/clients", backend: empty).filter { !$0.isWhitespace }, "[]")
    }

    func testMonitorsAndWorkspacesJson() throws {
        let backend = makeBackend(Recorder())
        let monitors = try JSONDecoder().decode(
            [HyprCtlMonitorInfo].self, from: Data(run("j/monitors", backend: backend).utf8))
        XCTAssertEqual(monitors.first?.width, 1728)
        XCTAssertEqual(monitors.first?.activeWorkspace.id, 1)

        let workspaces = try JSONDecoder().decode(
            [HyprCtlWorkspaceInfo].self, from: Data(run("j/workspaces", backend: backend).utf8))
        XCTAssertEqual(workspaces.map(\.id), [1, 2])
    }

    func testSupportedDispatchersCoverConfigDefaults() {
        for name in ["exec", "killactive", "workspace", "movetoworkspace", "movefocus",
                     "togglefloating", "fullscreen", "togglespecialworkspace", "exit"] {
            XCTAssertTrue(KeybindManager.supportedDispatchers.contains(name), name)
        }
        XCTAssertFalse(KeybindManager.supportedDispatchers.contains("bogus"))
    }

    // MARK: - Socket round trip

    private func makeSocketPath() -> String {
        // Keep it short: sun_path is limited to 104 bytes.
        let dir = "/tmp/hmt-\(getpid())-\(UInt32.random(in: 0..<UInt32.max))"
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return dir + "/s.sock"
    }

    func testServerRoundTrip() throws {
        let path = makeSocketPath()
        let recorder = Recorder()
        let backend = makeBackend(recorder)
        let server = HyprCtlServer()
        try server.start(socketPath: path) { HyprCtlCommands.handle($0, backend: backend) }
        defer { server.stop() }
        XCTAssertTrue(server.isRunning)

        XCTAssertEqual(try HyprCtlClient.send("version", socketPath: path), "HyprMac test")
        XCTAssertEqual(try HyprCtlClient.send("dispatch workspace 4", socketPath: path), "ok")
        XCTAssertEqual(recorder.dispatched.first?.1, "4")
        XCTAssertEqual(try HyprCtlClient.send("\n", socketPath: path), "unknown request")

        let batch = try HyprCtlClient.send("[[BATCH]]version;reload", socketPath: path)
        XCTAssertEqual(batch, "HyprMac test\n\n\nok")
        XCTAssertEqual(recorder.reloads, 1)
    }

    func testSocketAndDirectoryArePrivate() throws {
        let path = makeSocketPath()
        let server = HyprCtlServer()
        try server.start(socketPath: path) { _ in "ok" }
        defer { server.stop() }

        var st = stat()
        XCTAssertEqual(stat(path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o077, 0, "socket must not be accessible to group/others")
        XCTAssertEqual(stat((path as NSString).deletingLastPathComponent, &st), 0)
        XCTAssertEqual(st.st_mode & 0o077, 0, "socket directory must be 0700")
    }

    func testStopRemovesSocketAndClientReportsDaemonDown() throws {
        let path = makeSocketPath()
        let server = HyprCtlServer()
        try server.start(socketPath: path) { _ in "ok" }
        server.stop()
        XCTAssertFalse(server.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))

        XCTAssertThrowsError(try HyprCtlClient.send("version", socketPath: path)) { error in
            XCTAssertEqual(error as? HyprCtlError, .daemonNotRunning(path))
        }
    }

    func testRestartReplacesStaleSocket() throws {
        let path = makeSocketPath()
        let first = HyprCtlServer()
        try first.start(socketPath: path) { _ in "first" }
        // Simulate a crashed daemon: the socket file is left behind with no listener cleanup.
        let second = HyprCtlServer()
        try second.start(socketPath: path) { _ in "second" }
        defer { second.stop(); first.stop() }
        XCTAssertEqual(try HyprCtlClient.send("version", socketPath: path), "second")
    }

    func testOverlongSocketPathIsRejected() {
        let path = "/tmp/" + String(repeating: "x", count: 200) + "/s.sock"
        XCTAssertThrowsError(try HyprCtlServer().start(socketPath: path) { _ in "" }) { error in
            XCTAssertEqual(error as? HyprCtlError, .pathTooLong(path))
        }
    }

    func testConcurrentClients() throws {
        let path = makeSocketPath()
        let server = HyprCtlServer()
        try server.start(socketPath: path) { "echo \($0.args)" }
        defer { server.stop() }

        let failures = Recorder()
        DispatchQueue.concurrentPerform(iterations: 24) { index in
            let reply = try? HyprCtlClient.send("dispatch n\(index)", socketPath: path)
            if reply != "echo n\(index)" { failures.recordReload() }
        }
        XCTAssertEqual(failures.reloads, 0)
    }
}
