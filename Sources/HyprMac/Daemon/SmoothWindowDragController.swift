import Foundation
import CoreGraphics
import os

/// Drives VSync-synchronized, GPU-composited window dragging during `bindm`
/// modifier+mouse gestures.
///
/// Pointer samples arrive directly from the `CGEventTap` thread into an unfair
/// lock (zero `MainActor` hops). A `DisplayLinkDriver` wakes at the display's
/// native refresh rate (60/120 Hz) and coalesces updates onto a dedicated
/// `.userInteractive` queue, applying a pure GPU `CGAffineTransform` via
/// `SkyLightBridge` / `HyprServerBridge` (no per-frame Accessibility IPC).
/// When `HyprServerBridge` is unavailable, falls back to coalesced
/// `setWindowPosition` on the same off-main queue so `MainActor` never stalls.
public final class SmoothWindowDragController: @unchecked Sendable {
    public struct CompletedDrag: Sendable, Equatable {
        public let windowID: CGWindowID
        public let pid: pid_t?
        public let startFrame: CGRect
        public let droppedFrame: CGRect
        public let usedGPUTransform: Bool
        public let restoredAlpha: Float
    }

    public typealias GPUTransformApplier = @Sendable (CGWindowID, CGAffineTransform, Float) -> Void
    public typealias GPUResetApplier = @Sendable (CGWindowID, Float) -> Void
    public typealias FallbackPositionApplier = @Sendable (CGWindowID, CGPoint, pid_t?) -> Void

    private struct DragState {
        var windowID: CGWindowID? = nil
        var pid: pid_t? = nil
        var startCGPoint: CGPoint = .zero
        var startFrame: CGRect = .zero
        var latestCGPoint: CGPoint = .zero
        var lastAppliedCGPoint: CGPoint = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
        var useGPUTransform: Bool = false
        var dragAlpha: Float = 0.88
        var restoredAlpha: Float = 1.0
        var isApplyScheduled: Bool = false
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: DragState())
    private let renderQueue = DispatchQueue(
        label: "org.hyprland.hyprmac.smoothdrag",
        qos: .userInteractive
    )
    private let displayLink: DisplayLinkDriver
    private let applyGPUTransform: GPUTransformApplier
    private let resetGPUTransform: GPUResetApplier
    private let applyFallbackPosition: FallbackPositionApplier

    public init(
        displayLink: DisplayLinkDriver = DisplayLinkDriver(),
        applyGPUTransform: GPUTransformApplier? = nil,
        resetGPUTransform: GPUResetApplier? = nil,
        applyFallbackPosition: FallbackPositionApplier? = nil
    ) {
        self.displayLink = displayLink
        self.applyGPUTransform = applyGPUTransform ?? Self.defaultGPUTransformApplier
        self.resetGPUTransform = resetGPUTransform ?? Self.defaultGPUResetApplier
        self.applyFallbackPosition = applyFallbackPosition ?? { wid, origin, pid in
            _ = WindowDetector.shared.setWindowPosition(windowID: wid, point: origin, pid: pid)
        }
    }

    deinit {
        displayLink.stop()
    }

    public var activeWindowID: CGWindowID? {
        stateLock.withLock { $0.windowID }
    }

    public func begin(
        windowID: CGWindowID,
        pid: pid_t?,
        startCGPoint: CGPoint,
        startFrame: CGRect,
        useGPUTransform: Bool = HyprServerBridge.shared.isAvailable,
        dragAlpha: Float = 0.88,
        restoredAlpha: Float = 1.0,
        startDisplayLink: Bool = true
    ) {
        stateLock.withLock { state in
            state.windowID = windowID
            state.pid = pid
            state.startCGPoint = startCGPoint
            state.startFrame = startFrame
            state.latestCGPoint = startCGPoint
            state.lastAppliedCGPoint = CGPoint(x: CGFloat.nan, y: CGFloat.nan)
            state.useGPUTransform = useGPUTransform
            state.dragAlpha = dragAlpha
            state.restoredAlpha = restoredAlpha
            state.isApplyScheduled = false
        }

        if useGPUTransform {
            let applier = applyGPUTransform
            renderQueue.async {
                applier(windowID, .identity, dragAlpha)
            }
        }

        if startDisplayLink {
            displayLink.start { [weak self] _, _ in
                self?.handleVBlankTick()
            }
        }
    }

    /// Non-blocking pointer sample ingestion called directly from `CGEventTap`.
    public func updatePointerSample(_ cgPoint: CGPoint) {
        stateLock.withLock { state in
            guard state.windowID != nil else { return }
            state.latestCGPoint = cgPoint
        }
    }

    /// Executes one VSync frame (invoked by `DisplayLinkDriver` or directly in tests).
    public func handleVBlankTick() {
        let shouldSchedule: Bool = stateLock.withLock { state in
            guard state.windowID != nil else { return false }
            if state.latestCGPoint == state.lastAppliedCGPoint {
                return false
            }
            if state.isApplyScheduled {
                return false
            }
            state.isApplyScheduled = true
            return true
        }

        guard shouldSchedule else { return }

        renderQueue.async { [weak self] in
            self?.flushLatestSample()
        }
    }

    /// Waits for any scheduled render work to complete (used by deterministic tests).
    public func flushPendingUpdates() {
        renderQueue.sync {}
    }

    private func flushLatestSample() {
        while true {
            let snapshot: (
                wid: CGWindowID,
                pid: pid_t?,
                dx: CGFloat,
                dy: CGFloat,
                startOrigin: CGPoint,
                useGPU: Bool,
                alpha: Float
            )? = stateLock.withLock { state in
                guard let wid = state.windowID else {
                    state.isApplyScheduled = false
                    return nil
                }
                let target = state.latestCGPoint
                if target == state.lastAppliedCGPoint {
                    state.isApplyScheduled = false
                    return nil
                }
                state.lastAppliedCGPoint = target
                return (
                    wid: wid,
                    pid: state.pid,
                    dx: target.x - state.startCGPoint.x,
                    dy: target.y - state.startCGPoint.y,
                    startOrigin: state.startFrame.origin,
                    useGPU: state.useGPUTransform,
                    alpha: state.dragAlpha
                )
            }

            guard let work = snapshot else { return }

            if work.useGPU {
                let transform = CGAffineTransform(translationX: work.dx, y: work.dy)
                applyGPUTransform(work.wid, transform, work.alpha)
            } else {
                let origin = CGPoint(
                    x: work.startOrigin.x + work.dx,
                    y: work.startOrigin.y + work.dy
                )
                applyFallbackPosition(work.wid, origin, work.pid)
            }
        }
    }

    /// Ends the active drag session, stops VSync ticks, drains any in-flight
    /// render work, and returns the final dropped geometry.
    public func end(finalCGPoint: CGPoint) -> CompletedDrag? {
        let captured: (
            wid: CGWindowID,
            pid: pid_t?,
            startCGPoint: CGPoint,
            startFrame: CGRect,
            useGPU: Bool,
            restoredAlpha: Float
        )? = stateLock.withLock { state in
            guard let wid = state.windowID else { return nil }
            let info = (
                wid: wid,
                pid: state.pid,
                startCGPoint: state.startCGPoint,
                startFrame: state.startFrame,
                useGPU: state.useGPUTransform,
                restoredAlpha: state.restoredAlpha
            )
            state.windowID = nil
            state.pid = nil
            state.isApplyScheduled = false
            return info
        }

        displayLink.stop()
        // Ensure no in-flight GPU transform or AX move executes after end().
        renderQueue.sync {}

        guard let info = captured else { return nil }
        let dx = finalCGPoint.x - info.startCGPoint.x
        let dy = finalCGPoint.y - info.startCGPoint.y
        let droppedFrame = CGRect(
            x: info.startFrame.origin.x + dx,
            y: info.startFrame.origin.y + dy,
            width: info.startFrame.width,
            height: info.startFrame.height
        )
        return CompletedDrag(
            windowID: info.wid,
            pid: info.pid,
            startFrame: info.startFrame,
            droppedFrame: droppedFrame,
            usedGPUTransform: info.useGPU,
            restoredAlpha: info.restoredAlpha
        )
    }

    /// Resets the dragged window's GPU transform and restores its opacity.
    public func resetVisualState(windowID: CGWindowID, restoredAlpha: Float) {
        resetGPUTransform(windowID, restoredAlpha)
    }

    private static func defaultGPUTransformApplier(
        windowID: CGWindowID,
        transform: CGAffineTransform,
        alpha: Float
    ) {
        let skyLight = SkyLightBridge.shared
        if let txRef = skyLight.transactionCreate() {
            skyLight.transactionSetWindowTransform(
                transaction: txRef,
                windowID: windowID,
                transform: transform
            )
            skyLight.transactionCommit(transaction: txRef, sync: false)
        } else {
            skyLight.setWindowTransform(windowID: windowID, transform: transform)
        }
        skyLight.setWindowAlpha(windowID: windowID, alpha: alpha)
        if HyprServerBridge.shared.isAvailable {
            HyprServerBridge.shared.setWorkspaceTransformAsync(
                entries: [(windowID: windowID, transform: transform, alpha: alpha)]
            )
        }
    }

    private static func defaultGPUResetApplier(
        windowID: CGWindowID,
        restoredAlpha: Float
    ) {
        let skyLight = SkyLightBridge.shared
        if let txRef = skyLight.transactionCreate() {
            skyLight.transactionSetWindowTransform(
                transaction: txRef,
                windowID: windowID,
                transform: .identity
            )
            skyLight.transactionCommit(transaction: txRef, sync: true)
        } else {
            skyLight.setWindowTransform(windowID: windowID, transform: .identity)
        }
        skyLight.setWindowAlpha(windowID: windowID, alpha: restoredAlpha)
        if HyprServerBridge.shared.isAvailable {
            _ = HyprServerBridge.shared.resetWorkspaceTransforms(windowIDs: [windowID])
        }
    }
}
