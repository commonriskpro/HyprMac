import Foundation
import os.log

/// Unix-domain socket server speaking a hyprctl-compatible request/response protocol.
///
/// One request (or `[[BATCH]]` of requests) per connection; the reply is written and the
/// connection closed. Only peers running as the same user are served, because `dispatch exec`
/// runs arbitrary commands.
public final class HyprCtlServer: @unchecked Sendable {
    public typealias Handler = @Sendable (HyprCtlRequest) -> String

    public static let shared = HyprCtlServer()

    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.hyprmac.hyprctl.accept")
    private let clientQueue = DispatchQueue(label: "com.hyprmac.hyprctl.client", attributes: .concurrent)
    private let log = OSLog(subsystem: "com.hyprmac", category: "hyprctl")

    private var listenFd: Int32 = -1
    private var source: DispatchSourceRead?
    private var boundPath: String?

    public init() {}

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return source != nil
    }

    public func start(
        socketPath: String = HyprCtlSocket.defaultPath,
        handler: @escaping Handler
    ) throws {
        lock.lock()
        defer { lock.unlock() }
        guard source == nil else { return }

        var addr = try HyprCtlSocket.makeAddress(path: socketPath)
        try Self.prepareDirectory(for: socketPath)

        // A stale socket from a crashed daemon would make bind fail with EADDRINUSE.
        var st = stat()
        if lstat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK {
            unlink(socketPath)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HyprCtlError.socketFailure("socket", errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        let previousMask = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let bindErrno = errno
        umask(previousMask)
        guard bound == 0 else {
            close(fd)
            throw HyprCtlError.socketFailure("bind", bindErrno)
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(socketPath)
            throw HyprCtlError.socketFailure("listen", code)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        let clientQueue = self.clientQueue
        let log = self.log
        readSource.setEventHandler {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    break
                }
                clientQueue.async {
                    Self.serve(client: client, handler: handler, log: log)
                }
            }
        }
        readSource.setCancelHandler {
            close(fd)
        }
        readSource.resume()

        listenFd = fd
        source = readSource
        boundPath = socketPath
        os_log(.info, log: log, "hyprctl socket listening at %{public}@", socketPath)
    }

    public func stop() {
        lock.lock()
        let activeSource = source
        let path = boundPath
        source = nil
        boundPath = nil
        listenFd = -1
        lock.unlock()

        activeSource?.cancel()
        if let path { unlink(path) }
    }

    // MARK: - Internals

    /// Creates the socket's parent directory 0700 and refuses a directory someone else controls.
    static func prepareDirectory(for socketPath: String) throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        guard !dir.isEmpty else { return }

        try? FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var st = stat()
        guard stat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw HyprCtlError.insecureDirectory(dir)
        }
        guard st.st_uid == geteuid() else {
            throw HyprCtlError.insecureDirectory(dir)
        }
        // Tighten a directory we own but that was left group/world-writable.
        if (st.st_mode & 0o022) != 0 {
            guard chmod(dir, st.st_mode & 0o7755) == 0 else {
                throw HyprCtlError.insecureDirectory(dir)
            }
        }
    }

    private static func serve(client: Int32, handler: Handler, log: OSLog) {
        defer { close(client) }

        var noSigPipe: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var peerUid: uid_t = 0
        var peerGid: gid_t = 0
        guard getpeereid(client, &peerUid, &peerGid) == 0, peerUid == geteuid() else {
            os_log(.error, log: log, "rejected hyprctl connection from uid %u", peerUid)
            return
        }

        guard let payload = readRequest(fd: client) else { return }
        let requests = HyprCtlRequest.parseBatch(payload)
        let reply: String
        if requests.isEmpty {
            reply = "unknown request"
        } else {
            reply = requests.map(handler).joined(separator: "\n\n\n")
        }
        _ = HyprCtlSocket.writeAll(fd: client, data: Array(reply.utf8))
    }

    /// Reads one request. Clients that half-close are read to EOF; clients that keep the
    /// write side open (the reference hyprctl does) are considered done after a short idle gap.
    private static func readRequest(fd: Int32) -> String? {
        var data = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        var waitMs: Int32 = 2000

        while data.count < HyprCtlSocket.maxRequestBytes {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, waitMs)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { break }

            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                data.append(contentsOf: buffer[0..<n])
                waitMs = 25
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                break
            }
        }
        guard !data.isEmpty, data.count <= HyprCtlSocket.maxRequestBytes else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
