import AppKit
import CoreGraphics

/// A display in both CoreGraphics and AppKit global coordinate spaces.
///
/// `frame` and `visibleFrame` use CoreGraphics' top-left global origin. The
/// matching AppKit properties use its bottom-left global origin.
public struct DisplayOutput: Identifiable, Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let frame: CGRect
    public let visibleFrame: CGRect
    public let appKitFrame: CGRect
    public let appKitVisibleFrame: CGRect

    public var id: CGDirectDisplayID { displayID }

    public init(
        displayID: CGDirectDisplayID,
        frame: CGRect,
        visibleFrame: CGRect,
        appKitReferenceMaxY: CGFloat
    ) {
        self.displayID = displayID
        self.frame = frame
        self.visibleFrame = visibleFrame
        self.appKitFrame = Self.appKitRect(forCGFrame: frame, referenceMaxY: appKitReferenceMaxY)
        self.appKitVisibleFrame = Self.appKitRect(forCGFrame: visibleFrame, referenceMaxY: appKitReferenceMaxY)
    }

    public init(
        displayID: CGDirectDisplayID,
        appKitFrame: CGRect,
        appKitVisibleFrame: CGRect,
        appKitReferenceMaxY: CGFloat
    ) {
        self.displayID = displayID
        self.frame = Self.cgRect(forAppKitFrame: appKitFrame, referenceMaxY: appKitReferenceMaxY)
        self.visibleFrame = Self.cgRect(forAppKitFrame: appKitVisibleFrame, referenceMaxY: appKitReferenceMaxY)
        self.appKitFrame = appKitFrame
        self.appKitVisibleFrame = appKitVisibleFrame
    }

    public func contains(_ point: CGPoint) -> Bool {
        frame.contains(point)
    }

    public func containsCGPoint(_ point: CGPoint) -> Bool {
        Self.containsHalfOpen(frame, point: point)
    }

    public func containsAppKitPoint(_ point: CGPoint) -> Bool {
        Self.containsHalfOpen(appKitFrame, point: point)
    }

    public func intersectionArea(with rect: CGRect) -> CGFloat {
        let width = max(0, min(frame.maxX, rect.maxX) - max(frame.minX, rect.minX))
        let height = max(0, min(frame.maxY, rect.maxY) - max(frame.minY, rect.minY))
        return width * height
    }

    public static func appKitRect(forCGFrame rect: CGRect, referenceMaxY: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: referenceMaxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func cgRect(forAppKitFrame rect: CGRect, referenceMaxY: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: referenceMaxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    public static func cgPoint(forAppKitPoint point: CGPoint, referenceMaxY: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: referenceMaxY - point.y)
    }

    public static func appKitPoint(forCGPoint point: CGPoint, referenceMaxY: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: referenceMaxY - point.y)
    }

    /// Returns the display containing an AppKit-global point using stable
    /// half-open bounds: min edges are inclusive and max edges are exclusive.
    /// The focus does not participate in hit-testing.
    public static func displayID(
        hitTestingAppKitPoint point: CGPoint,
        displays: [DisplayOutput]
    ) -> CGDirectDisplayID? {
        var match: DisplayOutput?
        for display in displays where display.containsAppKitPoint(point) {
            if let current = match {
                if display.appKitFrame.minX != current.appKitFrame.minX {
                    if display.appKitFrame.minX < current.appKitFrame.minX {
                        match = display
                    }
                } else if display.appKitFrame.minY != current.appKitFrame.minY {
                    if display.appKitFrame.minY < current.appKitFrame.minY {
                        match = display
                    }
                } else if display.displayID < current.displayID {
                    match = display
                }
            } else {
                match = display
            }
        }
        return match?.displayID
    }

    /// Returns the display containing a CoreGraphics-global point using stable
    /// half-open bounds: min edges are inclusive and max edges are exclusive.
    public static func display(
        hitTestingCGPoint point: CGPoint,
        displays: [DisplayOutput]
    ) -> DisplayOutput? {
        var match: DisplayOutput?
        for display in displays where display.containsCGPoint(point) {
            if let current = match {
                if display.frame.minX != current.frame.minX {
                    if display.frame.minX < current.frame.minX {
                        match = display
                    }
                } else if display.frame.minY != current.frame.minY {
                    if display.frame.minY < current.frame.minY {
                        match = display
                    }
                } else if display.displayID < current.displayID {
                    match = display
                }
            } else {
                match = display
            }
        }
        return match
    }

    /// Resolves an AppKit-global pointer position. Focus is used only when the
    /// pointer is outside every registered full display frame.
    public static func resolveAppKitPointer(
        point: CGPoint,
        displays: [DisplayOutput],
        focusedDisplayID: CGDirectDisplayID?
    ) -> PointerDisplayResolution? {
        guard !displays.isEmpty else { return nil }

        if let displayID = displayID(hitTestingAppKitPoint: point, displays: displays) {
            return PointerDisplayResolution(
                displayID: displayID,
                source: .pointer,
                candidates: [displayID]
            )
        }

        if let focusedDisplayID,
           displays.contains(where: { $0.displayID == focusedDisplayID }) {
            return PointerDisplayResolution(
                displayID: focusedDisplayID,
                source: .focusedFallback,
                candidates: []
            )
        }

        return PointerDisplayResolution(
            displayID: displays[0].displayID,
            source: .primaryFallback,
            candidates: []
        )
    }

    /// The AppKit top edge of the primary display. This is the reflection axis
    /// between AppKit's bottom-left and CoreGraphics' top-left global spaces.
    @MainActor
    public static func currentReferenceMaxY() -> CGFloat {
        if let primaryFrame = NSScreen.screens.first?.frame {
            return primaryFrame.maxY
        }
        if let mainFrame = NSScreen.main?.frame {
            return mainFrame.maxY
        }
        return 0
    }

    /// Enumerates screens in `NSScreen.screens` order (primary first).
    @MainActor
    public static func currentDisplays() -> [DisplayOutput] {
        let referenceMaxY = currentReferenceMaxY()
        return NSScreen.screens.compactMap { screen in
            guard let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? CGDirectDisplayID else {
                return nil
            }
            return DisplayOutput(
                displayID: displayID,
                appKitFrame: screen.frame,
                appKitVisibleFrame: screen.visibleFrame,
                appKitReferenceMaxY: referenceMaxY
            )
        }
    }

    private static func containsHalfOpen(_ rect: CGRect, point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x < rect.maxX &&
            point.y >= rect.minY && point.y < rect.maxY
    }
}

public struct PointerTopologyCapture: Sendable, Equatable {
    public let appKitLocation: CGPoint
    public let displayID: CGDirectDisplayID?
    public let topologyVersion: UInt64

    public init(
        appKitLocation: CGPoint,
        displayID: CGDirectDisplayID?,
        topologyVersion: UInt64
    ) {
        self.appKitLocation = appKitLocation
        self.displayID = displayID
        self.topologyVersion = topologyVersion
    }
}

public final class PointerTopologyRegistry: @unchecked Sendable {
    public static let shared = PointerTopologyRegistry()

    private let lock = NSLock()
    private var outputs: [DisplayOutput] = []
    private var version: UInt64 = 0

    public init() {}

    public func update(outputs: [DisplayOutput]) {
        lock.lock()
        if self.outputs != outputs {
            self.outputs = outputs
            version &+= 1
        }
        lock.unlock()
    }

    public func capture(at appKitPoint: CGPoint) -> PointerTopologyCapture {
        lock.lock()
        let outputs = self.outputs
        let version = self.version
        lock.unlock()
        return PointerTopologyCapture(
            appKitLocation: appKitPoint,
            displayID: DisplayOutput.displayID(
                hitTestingAppKitPoint: appKitPoint,
                displays: outputs
            ),
            topologyVersion: version
        )
    }

    public func currentVersion() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return version
    }

    public func isRegistered(_ displayID: CGDirectDisplayID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return outputs.contains { $0.displayID == displayID }
    }

    public func display(containingCGPoint cgPoint: CGPoint) -> DisplayOutput? {
        lock.lock()
        let outputs = self.outputs
        lock.unlock()
        return DisplayOutput.display(hitTestingCGPoint: cgPoint, displays: outputs)
    }

    public func allOutputs() -> [DisplayOutput] {
        lock.lock()
        defer { lock.unlock() }
        return outputs
    }
}

public enum PointerDisplaySource: Sendable, Equatable {
    case pointer
    case focusedFallback
    case primaryFallback
}

public struct PointerDisplayResolution: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    public let source: PointerDisplaySource
    public let candidates: [CGDirectDisplayID]

    public init(
        displayID: CGDirectDisplayID,
        source: PointerDisplaySource,
        candidates: [CGDirectDisplayID]
    ) {
        self.displayID = displayID
        self.source = source
        self.candidates = candidates
    }
}
