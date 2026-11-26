import Cocoa
import CoreWLAN
import CoreLocation
import Network

public struct WiFiNetwork: Identifiable, Equatable, Sendable {
    public var id: String { ssid }
    public let ssid: String
    public let rssi: Int
    public let isSecure: Bool
    public let isEnterprise: Bool
    public let isKnown: Bool

    public init(ssid: String, rssi: Int, isSecure: Bool, isEnterprise: Bool, isKnown: Bool) {
        self.ssid = ssid
        self.rssi = rssi
        self.isSecure = isSecure
        self.isEnterprise = isEnterprise
        self.isKnown = isKnown
    }
}

public enum NetworkMonitorError: LocalizedError, Sendable {
    case interfaceUnavailable
    case poweredOff
    case locationAuthorizationRequired
    case networkNotFound(String)
    case associationFailed(String)
    case operationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .interfaceUnavailable:
            return "Wi-Fi interface unavailable"
        case .poweredOff:
            return "Wi-Fi is turned off"
        case .locationAuthorizationRequired:
            return "Allow Location Services for HyprMac to list nearby Wi-Fi networks"
        case .networkNotFound(let ssid):
            return "Network \"\(ssid)\" is no longer available"
        case .associationFailed(let message):
            return message
        case .operationFailed(let message):
            return message
        }
    }
}

/// Reader for active Wi-Fi network SSID
final class LocationDelegate: NSObject, CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        NetworkMonitor.resetCache()
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: NetworkMonitor.locationAuthorizationDidChangeNotification,
                object: nil
            )
        }
    }
}

final class WiFiEventObserver: NSObject, CWEventDelegate, @unchecked Sendable {
    func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        NetworkMonitor.refreshAsync()
    }
    func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        NetworkMonitor.refreshAsync()
    }
    func modeDidChangeForWiFiInterface(withName interfaceName: String) {
        NetworkMonitor.refreshAsync()
    }
    func bssidDidChangeForWiFiInterface(withName interfaceName: String) {
        NetworkMonitor.refreshAsync()
    }
}

public enum NetworkMonitor {
    public static let stateDidChangeNotification = Notification.Name("org.hyprmac.network-state-did-change")
    public static let locationAuthorizationDidChangeNotification = Notification.Name(
        "org.hyprmac.location-authorization-did-change"
    )

    nonisolated(unsafe) private static var cachedSSID: String = "Wi-Fi"
    nonisolated(unsafe) private static var cachedPowerOn: Bool = true
    nonisolated(unsafe) private static var isInitialized: Bool = false
    nonisolated(unsafe) private static var wifiObserver: WiFiEventObserver?
    nonisolated(unsafe) private static var locationManager: CLLocationManager?
    nonisolated(unsafe) private static var locationDelegate: LocationDelegate?
    nonisolated(unsafe) private static var pathMonitor: NWPathMonitor?
    private static let monitorQueue = DispatchQueue(label: "org.hyprmac.network-monitor", qos: .utility)

    public static func resetCache() {
        refreshAsync()
    }

    @MainActor
    public static func requestAuthorizationIfNeeded() {
        ensureLocationManager()
        if let lm = locationManager, lm.authorizationStatus == .notDetermined {
            lm.requestWhenInUseAuthorization()
        }
    }

    @MainActor
    public static func locationAuthorizationStatus() -> CLAuthorizationStatus {
        ensureLocationManager()
        return locationManager?.authorizationStatus ?? .notDetermined
    }

    @MainActor
    private static func ensureLocationManager() {
        if locationManager == nil {
            let lm = CLLocationManager()
            let del = LocationDelegate()
            lm.delegate = del
            locationDelegate = del
            locationManager = lm
        }
    }

    public static func initializeEventMonitoringIfNeeded() {
        guard !isInitialized else { return }
        isInitialized = true

        let observer = WiFiEventObserver()
        wifiObserver = observer

        // CWWiFiClient talks to configd over XPC; keep its first call off the
        // main runloop so launch is not blocked by Wi-Fi daemon latency.
        monitorQueue.async {
            let client = CWWiFiClient.shared()
            client.delegate = observer
            _ = try? client.startMonitoringEvent(with: .ssidDidChange)
            _ = try? client.startMonitoringEvent(with: .linkDidChange)
            _ = try? client.startMonitoringEvent(with: .powerDidChange)
            _ = try? client.startMonitoringEvent(with: .bssidDidChange)
        }

        // Reactive kernel-level network path monitoring via NWPathMonitor (zero subprocesses, zero ipconfig polling)
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { path in
            DispatchQueue.main.async {
                if path.status != .satisfied {
                    updateCachedSSID("Disconnected")
                } else {
                    refreshAsync()
                }
            }
        }
        monitor.start(queue: monitorQueue)

        refreshAsync()
    }

    public static func stopMonitoring() {
        guard isInitialized else { return }
        isInitialized = false

        pathMonitor?.cancel()
        pathMonitor = nil
        wifiObserver = nil

        // Keep all CoreWLAN teardown on the same serial queue that started it.
        monitorQueue.async {
            let client = CWWiFiClient.shared()
            client.delegate = nil
            try? client.stopMonitoringAllEvents()
        }
    }

    public static func refreshAsync() {
        // Request location permission so macOS allows SSID reading
        Task { @MainActor in
            requestAuthorizationIfNeeded()
        }

        monitorQueue.async {
            refreshNow()
        }
    }

    private static func refreshNow() {
        // 1. Direct CoreWLAN interface reading
        if let wifiIface = CWWiFiClient.shared().interface() {
            cachedPowerOn = wifiIface.powerOn()
            if !cachedPowerOn {
                updateCachedSSID("Off")
                return
            }
            if let ssid = wifiIface.ssid(), !ssid.isEmpty, ssid != "<redacted>" {
                updateCachedSSID(ssid)
                return
            }
        }

        // 2. Reactive Network.framework state fallback (zero fork/exec subprocesses)
        if let currentPath = pathMonitor?.currentPath {
            if currentPath.status != .satisfied {
                updateCachedSSID("Disconnected")
            } else if currentPath.usesInterfaceType(.wiredEthernet) {
                updateCachedSSID("Ethernet")
            } else if currentPath.usesInterfaceType(.wifi) {
                updateCachedSSID("Wi-Fi")
            } else {
                updateCachedSSID("Connected")
            }
        } else {
            updateCachedSSID("Wi-Fi")
        }
    }

    public static func currentSSID() -> String {
        initializeEventMonitoringIfNeeded()
        return cachedSSID
    }

    public static func isWiFiPoweredOn() -> Bool {
        cachedPowerOn
    }

    /// Scans visible Wi-Fi networks without blocking the main thread.
    public static func availableNetworks() async throws -> [WiFiNetwork] {
        let locationStatus = await MainActor.run {
            requestAuthorizationIfNeeded()
            return locationAuthorizationStatus()
        }
        guard locationStatus != .denied, locationStatus != .restricted else {
            throw NetworkMonitorError.locationAuthorizationRequired
        }
        guard locationStatus != .notDetermined else {
            throw NetworkMonitorError.locationAuthorizationRequired
        }

        do {
            return try await Task.detached(priority: .userInitiated) {
                try scanAvailableNetworks()
            }.value
        } catch let error as NetworkMonitorError {
            throw error
        } catch {
            throw NetworkMonitorError.operationFailed(error.localizedDescription)
        }
    }

    /// Associates with a visible network. Passing nil lets macOS use a saved credential when available.
    public static func connect(to ssid: String, password: String?) async throws {
        do {
            try await Task.detached(priority: .userInitiated) {
                guard let wifiInterface = CWWiFiClient.shared().interface() else {
                    throw NetworkMonitorError.interfaceUnavailable
                }
                guard wifiInterface.powerOn() else {
                    throw NetworkMonitorError.poweredOff
                }

                let results = try wifiInterface.scanForNetworks(withName: ssid, includeHidden: false)
                guard let network = results
                    .filter({ $0.ssid == ssid })
                    .max(by: { $0.rssiValue < $1.rssiValue }) else {
                    throw NetworkMonitorError.networkNotFound(ssid)
                }

                do {
                    try wifiInterface.associate(to: network, password: password)
                } catch {
                    throw NetworkMonitorError.associationFailed(error.localizedDescription)
                }
            }.value
        } catch let error as NetworkMonitorError {
            throw error
        } catch {
            throw NetworkMonitorError.operationFailed(error.localizedDescription)
        }

        updateCachedSSID(ssid)
        refreshAsync()
    }

    /// Powers the Wi-Fi radio on or off without opening System Settings.
    public static func setPower(_ enabled: Bool) async throws {
        do {
            try await Task.detached(priority: .userInitiated) {
                guard let wifiInterface = CWWiFiClient.shared().interface() else {
                    throw NetworkMonitorError.interfaceUnavailable
                }
                try wifiInterface.setPower(enabled)
            }.value
        } catch let error as NetworkMonitorError {
            throw error
        } catch {
            throw NetworkMonitorError.operationFailed(error.localizedDescription)
        }

        cachedPowerOn = enabled
        updateCachedSSID(enabled ? "Disconnected" : "Off")
        refreshAsync()
    }

    private static func scanAvailableNetworks() throws -> [WiFiNetwork] {
        guard let wifiInterface = CWWiFiClient.shared().interface() else {
            throw NetworkMonitorError.interfaceUnavailable
        }
        guard wifiInterface.powerOn() else {
            throw NetworkMonitorError.poweredOff
        }

        let networks = try wifiInterface.scanForNetworks(withSSID: nil, includeHidden: false)
        let knownSSIDData = Set(
            wifiInterface.configuration()?.networkProfiles.compactMap { profile in
                (profile as? CWNetworkProfile)?.ssidData
            } ?? []
        )

        let personalSecurityTypes: [CWSecurity] = [
            .WEP,
            .wpaPersonal,
            .wpaPersonalMixed,
            .wpa2Personal,
            .personal,
            .wpa3Personal,
            .wpa3Transition,
            .OWE,
            .oweTransition
        ]
        let enterpriseSecurityTypes: [CWSecurity] = [
            .wpaEnterprise,
            .wpaEnterpriseMixed,
            .wpa2Enterprise,
            .enterprise,
            .wpa3Enterprise
        ]

        var strongestBySSID: [String: WiFiNetwork] = [:]
        for network in networks {
            guard let ssid = network.ssid, !ssid.isEmpty, ssid != "<redacted>" else {
                continue
            }

            let isEnterprise = enterpriseSecurityTypes.contains {
                network.supportsSecurity($0)
            }
            let isSecure = isEnterprise || personalSecurityTypes.contains {
                network.supportsSecurity($0)
            }
            let isKnown = network.ssidData.map { knownSSIDData.contains($0) } ?? false
            let candidate = WiFiNetwork(
                ssid: ssid,
                rssi: network.rssiValue,
                isSecure: isSecure,
                isEnterprise: isEnterprise,
                isKnown: isKnown
            )

            if let existing = strongestBySSID[ssid], existing.rssi >= candidate.rssi {
                continue
            }
            strongestBySSID[ssid] = candidate
        }

        if strongestBySSID.isEmpty && !networks.isEmpty {
            throw NetworkMonitorError.locationAuthorizationRequired
        }

        return strongestBySSID.values.sorted {
            if $0.rssi == $1.rssi {
                return $0.ssid.localizedCaseInsensitiveCompare($1.ssid) == .orderedAscending
            }
            return $0.rssi > $1.rssi
        }
    }

    private static func updateCachedSSID(_ value: String) {
        guard cachedSSID != value else { return }
        cachedSSID = value
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: stateDidChangeNotification, object: nil)
        }
    }
}
