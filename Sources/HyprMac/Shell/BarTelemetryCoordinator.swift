import Cocoa

/// Owns the single set of global telemetry subscriptions shared by every HyprBar.
///
/// `BarView` instances still own their labels and layout, but none of them owns a
/// timer, monitor callback, or notification observer. Those sources live here and
/// broadcast snapshots to every registered bar.
@MainActor
public final class BarTelemetryCoordinator {
    public static let shared = BarTelemetryCoordinator()

    private final class WeakBarView {
        weak var value: BarView?

        init(_ value: BarView) {
            self.value = value
        }
    }

    private var subscribers: [ObjectIdentifier: WeakBarView] = [:]
    private var updateTimer: Timer?
    private var notificationTokens: [any NSObjectProtocol] = []
    private var workspaceTokens: [any NSObjectProtocol] = []
    private var isRunning = false

    private init() {}

    /// Registers a bar view and starts the shared sources only for the first subscriber.
    public func subscribe(_ view: BarView) {
        pruneDeadSubscribers()
        let key = ObjectIdentifier(view)
        if subscribers[key]?.value === view {
            return
        }

        let wasEmpty = subscribers.isEmpty
        subscribers[key] = WeakBarView(view)
        if wasEmpty {
            startSharedSources()
        } else {
            refresh(view)
        }
    }

    /// Unregisters one bar view. Shared sources stop when the last view leaves.
    public func unsubscribe(_ view: BarView) {
        subscribers.removeValue(forKey: ObjectIdentifier(view))
        pruneDeadSubscribers()
        if subscribers.isEmpty {
            stopSharedSources()
        }
    }

    /// Requests an immediate refresh without creating an additional timer.
    public func refreshAll() {
        let views = liveSubscribers()
        for view in views {
            refresh(view)
        }
    }

    private func startSharedSources() {
        guard !isRunning else { return }
        isRunning = true

        BatteryMonitor.startMonitoring { [weak self] status in
            Task { @MainActor [weak self] in
                self?.liveSubscribers().forEach { $0.applyBattery(status) }
            }
        }
        VolumeMonitor.startMonitoring { [weak self] volume in
            Task { @MainActor [weak self] in
                self?.liveSubscribers().forEach { $0.applyVolume(volume) }
            }
        }

        MusicMonitor.shared.onTrackChange = { [weak self] track in
            self?.liveSubscribers().forEach { $0.updateMusicTrack(track) }
        }
        MusicMonitor.shared.start()

        let center = NotificationCenter.default
        notificationTokens.append(
            center.addObserver(
                forName: NotificationCenterManager.stateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.liveSubscribers().forEach { $0.updateNotificationIndicator() }
                }
            }
        )
        notificationTokens.append(
            center.addObserver(
                forName: NetworkMonitor.stateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.liveSubscribers().forEach { $0.updateNetwork() }
                }
            }
        )

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.stopTimer()
                }
            }
        )
        workspaceTokens.append(
            workspaceCenter.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.startTimerIfNeeded()
                    self?.refreshAll()
                }
            }
        )

        refreshAll()
        startTimerIfNeeded()
    }

    private func stopSharedSources() {
        guard isRunning else { return }
        isRunning = false
        stopTimer()

        BatteryMonitor.stopMonitoring()
        VolumeMonitor.stopMonitoring()
        NetworkMonitor.stopMonitoring()
        MusicMonitor.shared.onTrackChange = nil
        MusicMonitor.shared.stop()

        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
        notificationTokens.removeAll()

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            workspaceCenter.removeObserver(token)
        }
        workspaceTokens.removeAll()
    }

    private func startTimerIfNeeded() {
        guard isRunning, updateTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let views = self.pruneDeadSubscribers()
                guard !views.isEmpty else {
                    self.stopSharedSources()
                    return
                }
                let cpu = HardwareMonitor.currentCPULoad()
                let memory = HardwareMonitor.currentMemoryLoad()
                for view in views {
                    view.updateClock()
                    view.applyHardware(cpu: cpu, memory: memory)
                }
            }
        }
        // Let the system coalesce this wakeup with other timers instead of
        // waking the CPU at an exact 1.000 s cadence forever.
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }

    private func stopTimer() {
        updateTimer?.invalidate()
        updateTimer = nil
    }

    private func refresh(_ view: BarView) {
        view.updateClock()
        view.applyBattery(BatteryMonitor.currentStatus())
        view.applyVolume(VolumeMonitor.currentVolume())
        view.applyHardware(
            cpu: HardwareMonitor.currentCPULoad(),
            memory: HardwareMonitor.currentMemoryLoad()
        )
        view.updateNetwork()
        view.updateNotificationIndicator()
        view.updateMusicTrack(MusicMonitor.shared.currentTrack)
    }

    @discardableResult
    private func pruneDeadSubscribers() -> [BarView] {
        let deadKeys = subscribers.compactMap { key, entry in
            entry.value == nil ? key : nil
        }
        deadKeys.forEach { subscribers.removeValue(forKey: $0) }
        return liveSubscribers()
    }

    private func liveSubscribers() -> [BarView] {
        subscribers.values.compactMap(\.value)
    }
}
