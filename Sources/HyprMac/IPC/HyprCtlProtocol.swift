import Foundation

/// A single parsed hyprctl request, e.g. `j/clients` or `dispatch workspace 2`.
public struct HyprCtlRequest: Sendable, Equatable {
    public let command: String
    public let args: String
    public let json: Bool

    public init(command: String, args: String = "", json: Bool = false) {
        self.command = command
        self.args = args
        self.json = json
    }

    /// Parses the Hyprland wire format: `[flags/]command [args]`.
    /// The only flag honoured is `j` (JSON output); `-j` as a leading word is accepted too.
    public static func parse(_ raw: String) -> HyprCtlRequest? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var json = false
        if let slash = text.firstIndex(of: "/") {
            let prefix = text[text.startIndex..<slash]
            // Flags are a short run of letters with no whitespace; anything else is a path in args.
            if !prefix.isEmpty, prefix.count <= 4, prefix.allSatisfy({ $0.isLetter }) {
                json = prefix.contains("j")
                text = String(text[text.index(after: slash)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        while text.hasPrefix("-j ") || text == "-j" {
            json = true
            text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }

        let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        let command = parts[0].lowercased()
        let args = parts.count > 1
            ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        return HyprCtlRequest(command: command, args: args, json: json)
    }

    /// Splits a raw payload into individual requests, honouring `[[BATCH]]a;b;c`.
    public static func parseBatch(_ raw: String) -> [HyprCtlRequest] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = "[[BATCH]]"
        guard trimmed.hasPrefix(marker) else {
            return parse(trimmed).map { [$0] } ?? []
        }
        return trimmed.dropFirst(marker.count)
            .split(separator: ";", omittingEmptySubsequences: true)
            .compactMap { parse(String($0)) }
    }

    /// Wire representation understood by `parse`.
    public var wireString: String {
        let body = args.isEmpty ? command : "\(command) \(args)"
        return json ? "j/\(body)" : body
    }
}

public enum HyprCtlError: Error, CustomStringConvertible, Equatable {
    case pathTooLong(String)
    case insecureDirectory(String)
    case socketFailure(String, Int32)
    case daemonNotRunning(String)

    public var description: String {
        switch self {
        case .pathTooLong(let path):
            return "socket path too long: \(path)"
        case .insecureDirectory(let path):
            return "socket directory is not owned by the current user or is accessible to others: \(path)"
        case .socketFailure(let op, let code):
            return "\(op) failed: \(String(cString: strerror(code)))"
        case .daemonNotRunning(let path):
            return "HyprMac daemon is not running (no socket at \(path))"
        }
    }
}

public enum HyprCtlSocket {
    public static let environmentOverride = "HYPRMAC_SOCKET"
    public static let maxRequestBytes = 16 * 1024

    /// Per-user socket path. The parent directory is created 0700 by the server.
    public static var defaultPath: String {
        if let override = ProcessInfo.processInfo.environment[environmentOverride],
           !override.isEmpty {
            return override
        }
        return NSHomeDirectory() + "/Library/Caches/hyprmac/.socket.sock"
    }

    static func makeAddress(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else { throw HyprCtlError.pathTooLong(path) }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    static func writeAll(fd: Int32, data: [UInt8]) -> Bool {
        var offset = 0
        while offset < data.count {
            let n = data[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

/// Synchronous client used by the `hyprmac hyprctl` CLI.
public enum HyprCtlClient {
    public static func send(
        _ payload: String,
        socketPath: String = HyprCtlSocket.defaultPath,
        timeout: TimeInterval = 5.0
    ) throws -> String {
        var addr = try HyprCtlSocket.makeAddress(path: socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HyprCtlError.socketFailure("socket", errno) }
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED {
                throw HyprCtlError.daemonNotRunning(socketPath)
            }
            throw HyprCtlError.socketFailure("connect", code)
        }

        guard HyprCtlSocket.writeAll(fd: fd, data: Array(payload.utf8)) else {
            throw HyprCtlError.socketFailure("write", errno)
        }
        shutdown(fd, SHUT_WR)

        var response = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                response.append(contentsOf: buffer[0..<n])
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                if n < 0 { throw HyprCtlError.socketFailure("read", errno) }
                break
            }
        }
        return String(decoding: response, as: UTF8.self)
    }
}
