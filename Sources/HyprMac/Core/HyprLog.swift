import Foundation
import os

/// Single logging entry point for the daemon.
///
/// Every message goes to the unified log (`log stream --predicate 'subsystem == "com.hyprmac"'`,
/// filterable by category) and is mirrored to stdout/stderr, which launchd redirects to
/// `/tmp/hyprmac-agent.log`. CLI subcommands keep using `print` for their own output.
public enum HyprLog {
    public static let subsystem = "com.hyprmac"

    public enum Category: String, CaseIterable, Sendable {
        case daemon = "HyprMac"
        case keybind = "KeybindManager"
        case decoration = "ClientDecoration"
        case wallpaper = "WallpaperWatcher"
        case wallpaperApplier = "WallpaperApplier"
        case session = "SessionManager"
        case volume = "VolumeMonitor"
        case hardware = "HardwareMonitor"
        case music = "MusicMonitor"
        case launcher = "Rofi"
        case ipc = "hyprctl"
    }

    public enum Level: Sendable {
        case info, warning, error

        var marker: String {
            switch self {
            case .info: return "[+]"
            case .warning: return "[!]"
            case .error: return "[-]"
            }
        }
    }

    private static let loggers: [Category: Logger] = Dictionary(
        uniqueKeysWithValues: Category.allCases.map {
            ($0, Logger(subsystem: subsystem, category: $0.rawValue))
        }
    )

    public static func info(_ category: Category, _ message: @autoclosure () -> String) {
        emit(.info, category, message())
    }

    public static func warning(_ category: Category, _ message: @autoclosure () -> String) {
        emit(.warning, category, message())
    }

    public static func error(_ category: Category, _ message: @autoclosure () -> String) {
        emit(.error, category, message())
    }

    /// The line mirrored to the agent log file.
    static func formatted(_ level: Level, _ category: Category, _ message: String) -> String {
        // Daemon lifecycle lines keep their historical "[HyprMac] ..." shape.
        if category == .daemon, level == .info {
            return "[\(category.rawValue)] \(message)"
        }
        return "\(level.marker) [\(category.rawValue)] \(message)"
    }

    private static func emit(_ level: Level, _ category: Category, _ message: String) {
        if let logger = loggers[category] {
            switch level {
            case .info: logger.info("\(message, privacy: .public)")
            case .warning: logger.warning("\(message, privacy: .public)")
            case .error: logger.error("\(message, privacy: .public)")
            }
        }
        let line = formatted(level, category, message)
        if level == .info {
            print(line)
        } else {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }
    }
}
