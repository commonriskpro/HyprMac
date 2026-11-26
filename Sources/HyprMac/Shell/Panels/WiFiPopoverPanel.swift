import Cocoa
import QuartzCore

/// Floating Wi-Fi picker anchored below the network capsule in HyprBar.
@MainActor
public final class WiFiPopoverPanel: NSPanel {
    public static let panelWidth: CGFloat = 320.0
    public static let panelHeight: CGFloat = 424.0
    public static let passwordPanelHeight: CGFloat = 500.0

    public private(set) var isOpen: Bool = false
    public private(set) var networks: [WiFiNetwork] = []
    public var onClose: (() -> Void)?

    private let capsuleView = FloatingCapsuleView(cornerRadius: 10.0, surfaceAlpha: 0.65)

    private let wifiIconLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "Wi-Fi")
    public let powerSwitch = NSSwitch()
    private let refreshButton = ClickablePill()
    private let refreshLabel = NSTextField(labelWithString: "󰑓")

    private let currentNetworkIconLabel = NSTextField(labelWithString: "󰤭")
    private let currentNetworkLabel = NSTextField(labelWithString: "Wi-Fi is off")
    private let currentNetworkDetailLabel = NSTextField(labelWithString: "Turn it on to scan nearby networks")

    private let topDivider = NSView()
    private let networksHeaderLabel = NSTextField(labelWithString: "NETWORKS")
    private let networksScrollView = NSScrollView()
    private let networksDocumentView = WiFiFlippedView()
    private let networksStack = NSStackView()
    private let emptyStateLabel = NSTextField(labelWithString: "")

    private let passwordPromptView = NSView()
    private let passwordTitleLabel = NSTextField(labelWithString: "")
    private let passwordHintLabel = NSTextField(labelWithString: "")
    private let passwordField = NSSecureTextField()
    private let passwordCancelButton = ClickablePill()
    private let passwordCancelLabel = NSTextField(labelWithString: "Cancel")
    private let passwordJoinButton = ClickablePill()
    private let passwordJoinLabel = NSTextField(labelWithString: "Join")
    private var selectedNetwork: WiFiNetwork?

    private let bottomDivider = NSView()
    private let settingsButton = ClickablePill()
    private let settingsLabel = NSTextField(labelWithString: "Open Network Settings")

    private var currentBarColors = HyprBarColors()
    private var currentSSID = NetworkMonitor.currentSSID()
    private var isLoadingNetworks = false
    private var isConnecting = false
    private var networkErrorMessage: String?
    private var scanTask: Task<Void, Never>?
    private var connectTask: Task<Void, Never>?
    private var powerTask: Task<Void, Never>?
    private var operationGeneration: Int = 0
    private var networkStateObserver: Any?
    private var locationAuthorizationObserver: Any?
    private var outsideClickMonitor: Any?
    private var globalClickMonitor: Any?

    public init(anchorFrame: NSRect, screen: NSScreen?) {
        let targetScreen = screen ?? NSScreen.screens.first
        let screenFrame = targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)

        let popoverX = min(
            max(screenFrame.origin.x + 10.0, anchorFrame.midX - (Self.panelWidth / 2.0)),
            screenFrame.origin.x + screenFrame.width - Self.panelWidth - 10.0
        )
        let popoverY = anchorFrame.minY - Self.panelHeight - 6.0
        let initialFrame = NSRect(x: popoverX, y: popoverY, width: Self.panelWidth, height: Self.panelHeight)

        super.init(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .popUpMenu
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        setupUI()
    }

    public override var canBecomeKey: Bool { true }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            if passwordPromptView.isHidden {
                dismissPopover()
            } else {
                hidePasswordPrompt()
            }
            return
        }
        super.keyDown(with: event)
    }

    private func setupUI() {
        guard let content = contentView else { return }

        capsuleView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(capsuleView)

        NSLayoutConstraint.activate([
            capsuleView.topAnchor.constraint(equalTo: content.topAnchor),
            capsuleView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            capsuleView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            capsuleView.trailingAnchor.constraint(equalTo: content.trailingAnchor)
        ])

        let container = capsuleView.contentView
        let mainStack = NSStackView()
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        mainStack.orientation = .vertical
        mainStack.alignment = .width
        mainStack.spacing = 10.0
        container.addSubview(mainStack)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: container.topAnchor, constant: 14.0),
            mainStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -14.0),
            mainStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14.0),
            mainStack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14.0)
        ])

        setupHeader(in: mainStack)
        setupCurrentNetworkRow(in: mainStack)

        topDivider.wantsLayer = true
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topDivider.heightAnchor.constraint(equalToConstant: 1.0).isActive = true
        mainStack.addArrangedSubview(topDivider)

        setupNetworksList(in: mainStack)
        setupPasswordPrompt(in: mainStack)

        bottomDivider.wantsLayer = true
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        bottomDivider.heightAnchor.constraint(equalToConstant: 1.0).isActive = true
        mainStack.addArrangedSubview(bottomDivider)
        setupFooter(in: mainStack)

        applyTheme()
        refreshData()
    }

    private func setupHeader(in mainStack: NSStackView) {
        wifiIconLabel.stringValue = ""
        titleLabel.stringValue = "Wi-Fi"

        let headerRow = NSStackView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 7.0

        wifiIconLabel.translatesAutoresizingMaskIntoConstraints = false
        wifiIconLabel.font = .barFont(ofSize: 14, weight: .bold)
        headerRow.addArrangedSubview(wifiIconLabel)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = .barFont(ofSize: 12, weight: .bold)
        headerRow.addArrangedSubview(titleLabel)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(spacer)

        configureActionButton(refreshButton, label: refreshLabel, width: 24.0, height: 22.0)
        refreshLabel.font = .barFont(ofSize: 11, weight: .bold)
        refreshLabel.stringValue = "󰑓"
        refreshButton.toolTip = "Scan again"
        refreshButton.onClick = { [weak self] in
            self?.refreshNetworks()
        }
        headerRow.addArrangedSubview(refreshButton)

        powerSwitch.translatesAutoresizingMaskIntoConstraints = false
        powerSwitch.controlSize = .small
        powerSwitch.target = self
        powerSwitch.action = #selector(powerSwitchChanged(_:))
        powerSwitch.toolTip = "Turn Wi-Fi on or off"
        headerRow.addArrangedSubview(powerSwitch)

        mainStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
    }

    private func setupCurrentNetworkRow(in mainStack: NSStackView) {
        let row = NSStackView()
        row.translatesAutoresizingMaskIntoConstraints = false
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 9.0

        currentNetworkIconLabel.translatesAutoresizingMaskIntoConstraints = false
        currentNetworkIconLabel.font = .barFont(ofSize: 18, weight: .medium)
        row.addArrangedSubview(currentNetworkIconLabel)

        let textStack = NSStackView()
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1.0

        currentNetworkLabel.translatesAutoresizingMaskIntoConstraints = false
        currentNetworkLabel.font = .barFont(ofSize: 11.5, weight: .bold)
        currentNetworkLabel.lineBreakMode = .byTruncatingTail
        currentNetworkLabel.maximumNumberOfLines = 1
        textStack.addArrangedSubview(currentNetworkLabel)

        currentNetworkDetailLabel.translatesAutoresizingMaskIntoConstraints = false
        currentNetworkDetailLabel.font = .barFont(ofSize: 9.5, weight: .medium)
        currentNetworkDetailLabel.lineBreakMode = .byTruncatingTail
        currentNetworkDetailLabel.maximumNumberOfLines = 1
        textStack.addArrangedSubview(currentNetworkDetailLabel)

        row.addArrangedSubview(textStack)
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: 34.0).isActive = true
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        mainStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
    }

    private func setupNetworksList(in mainStack: NSStackView) {
        networksScrollView.drawsBackground = false
        networksScrollView.hasVerticalScroller = true
        networksScrollView.autohidesScrollers = true
        networksScrollView.borderType = .noBorder
        networksScrollView.translatesAutoresizingMaskIntoConstraints = false
        networksHeaderLabel.stringValue = "NETWORKS"

        let sectionRow = NSStackView()
        sectionRow.translatesAutoresizingMaskIntoConstraints = false
        sectionRow.orientation = .horizontal
        sectionRow.alignment = .centerY
        networksHeaderLabel.translatesAutoresizingMaskIntoConstraints = false
        networksHeaderLabel.font = .barFont(ofSize: 9.5, weight: .bold)
        sectionRow.addArrangedSubview(networksHeaderLabel)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sectionRow.addArrangedSubview(spacer)

        mainStack.addArrangedSubview(sectionRow)
        sectionRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true

        networksDocumentView.translatesAutoresizingMaskIntoConstraints = false
        networksScrollView.documentView = networksDocumentView

        networksStack.translatesAutoresizingMaskIntoConstraints = false
        networksStack.orientation = .vertical
        networksStack.alignment = .width
        networksStack.distribution = .fill
        networksStack.spacing = 5.0
        networksDocumentView.addSubview(networksStack)

        emptyStateLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyStateLabel.font = .barFont(ofSize: 11, weight: .medium)
        emptyStateLabel.alignment = .center
        emptyStateLabel.maximumNumberOfLines = 2
        emptyStateLabel.lineBreakMode = .byWordWrapping
        emptyStateLabel.cell?.wraps = true
        emptyStateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        emptyStateLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        networksDocumentView.addSubview(emptyStateLabel)

        NSLayoutConstraint.activate([
            networksDocumentView.topAnchor.constraint(equalTo: networksScrollView.contentView.topAnchor),
            networksDocumentView.leadingAnchor.constraint(equalTo: networksScrollView.contentView.leadingAnchor),
            networksDocumentView.trailingAnchor.constraint(equalTo: networksScrollView.contentView.trailingAnchor),
            networksDocumentView.heightAnchor.constraint(greaterThanOrEqualTo: networksScrollView.contentView.heightAnchor),

            networksStack.topAnchor.constraint(equalTo: networksDocumentView.topAnchor),
            networksStack.leadingAnchor.constraint(equalTo: networksDocumentView.leadingAnchor),
            networksStack.trailingAnchor.constraint(equalTo: networksDocumentView.trailingAnchor),
            networksStack.bottomAnchor.constraint(equalTo: networksDocumentView.bottomAnchor),
            networksStack.widthAnchor.constraint(equalTo: networksScrollView.contentView.widthAnchor),

            emptyStateLabel.centerYAnchor.constraint(equalTo: networksDocumentView.centerYAnchor, constant: 28.0),
            emptyStateLabel.leadingAnchor.constraint(equalTo: networksDocumentView.leadingAnchor, constant: 16.0),
            emptyStateLabel.trailingAnchor.constraint(equalTo: networksDocumentView.trailingAnchor, constant: -16.0)
        ])

        mainStack.addArrangedSubview(networksScrollView)
        networksScrollView.heightAnchor.constraint(equalToConstant: 230.0).isActive = true
        networksScrollView.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
    }

    private func setupPasswordPrompt(in mainStack: NSStackView) {
        passwordPromptView.translatesAutoresizingMaskIntoConstraints = false
        passwordPromptView.isHidden = true

        passwordTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        passwordTitleLabel.font = .barFont(ofSize: 10.5, weight: .bold)
        passwordTitleLabel.maximumNumberOfLines = 1
        passwordTitleLabel.lineBreakMode = .byTruncatingTail
        passwordPromptView.addSubview(passwordTitleLabel)

        passwordHintLabel.translatesAutoresizingMaskIntoConstraints = false
        passwordHintLabel.font = .barFont(ofSize: 9, weight: .medium)
        passwordHintLabel.maximumNumberOfLines = 1
        passwordHintLabel.lineBreakMode = .byTruncatingTail
        passwordPromptView.addSubview(passwordHintLabel)

        passwordField.translatesAutoresizingMaskIntoConstraints = false
        passwordField.placeholderString = "Password"
        passwordField.target = self
        passwordField.action = #selector(joinPassword(_:))
        passwordPromptView.addSubview(passwordField)

        configureActionButton(passwordCancelButton, label: passwordCancelLabel, width: 58.0, height: 22.0)
        passwordCancelButton.onClick = { [weak self] in
            self?.hidePasswordPrompt()
        }
        passwordPromptView.addSubview(passwordCancelButton)

        configureActionButton(passwordJoinButton, label: passwordJoinLabel, width: 50.0, height: 22.0)
        passwordJoinButton.onClick = { [weak self] in
            self?.joinSelectedNetwork()
        }
        passwordPromptView.addSubview(passwordJoinButton)

        NSLayoutConstraint.activate([
            passwordTitleLabel.topAnchor.constraint(equalTo: passwordPromptView.topAnchor),
            passwordTitleLabel.leadingAnchor.constraint(equalTo: passwordPromptView.leadingAnchor),
            passwordTitleLabel.trailingAnchor.constraint(equalTo: passwordPromptView.trailingAnchor),

            passwordHintLabel.topAnchor.constraint(equalTo: passwordTitleLabel.bottomAnchor, constant: 1.0),
            passwordHintLabel.leadingAnchor.constraint(equalTo: passwordPromptView.leadingAnchor),
            passwordHintLabel.trailingAnchor.constraint(equalTo: passwordPromptView.trailingAnchor),

            passwordField.topAnchor.constraint(equalTo: passwordHintLabel.bottomAnchor, constant: 6.0),
            passwordField.leadingAnchor.constraint(equalTo: passwordPromptView.leadingAnchor),
            passwordField.heightAnchor.constraint(equalToConstant: 24.0),

            passwordCancelButton.leadingAnchor.constraint(equalTo: passwordField.trailingAnchor, constant: 6.0),
            passwordCancelButton.centerYAnchor.constraint(equalTo: passwordField.centerYAnchor),

            passwordJoinButton.leadingAnchor.constraint(equalTo: passwordCancelButton.trailingAnchor, constant: 5.0),
            passwordJoinButton.trailingAnchor.constraint(equalTo: passwordPromptView.trailingAnchor),
            passwordJoinButton.centerYAnchor.constraint(equalTo: passwordField.centerYAnchor),

            passwordField.bottomAnchor.constraint(equalTo: passwordPromptView.bottomAnchor)
        ])

        mainStack.addArrangedSubview(passwordPromptView)
        passwordPromptView.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
    }

    private func setupFooter(in mainStack: NSStackView) {
        configureActionButton(settingsButton, label: settingsLabel, width: 160.0, height: 22.0)
        settingsButton.onClick = { [weak self] in
            self?.handleSettingsAction()
        }

        let footerRow = NSStackView()
        footerRow.translatesAutoresizingMaskIntoConstraints = false
        footerRow.orientation = .horizontal
        footerRow.alignment = .centerY
        footerRow.addArrangedSubview(settingsButton)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        footerRow.addArrangedSubview(spacer)

        mainStack.addArrangedSubview(footerRow)
        footerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor).isActive = true
    }

    private func configureActionButton(
        _ button: ClickablePill,
        label: NSTextField,
        width: CGFloat,
        height: CGFloat
    ) {
        button.translatesAutoresizingMaskIntoConstraints = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 5.0
        button.layer?.borderWidth = 1.0

        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .barFont(ofSize: 9.5, weight: .bold)
        label.alignment = .center
        button.addSubview(label)

        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: width),
            button.heightAnchor.constraint(equalToConstant: height),
            label.centerXAnchor.constraint(equalTo: button.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: button.centerYAnchor)
        ])
    }

    public func applyTheme(barColors: HyprBarColors = HyprBarColors()) {
        currentBarColors = barColors
        let theme = HyprTheme.shared
        let capsuleAlpha = HyprBarWindow.shared?.barView.capsuleAlpha ?? 0.65
        capsuleView.theme = theme
        capsuleView.surfaceAlpha = capsuleAlpha
        capsuleView.updateTheme()

        let accent = theme.resolveColor(barColors.network, fallback: theme.primary)
        let primary = theme.resolveColor(barColors.windowTitle, fallback: theme.onSurface)
        let secondary = theme.resolveColor(barColors.clock, fallback: theme.secondary)
        let border = theme.resolveColor(nil, fallback: theme.outline)

        wifiIconLabel.textColor = accent
        titleLabel.textColor = primary
        currentNetworkIconLabel.textColor = currentSSID == "Off" ? secondary : accent
        currentNetworkLabel.textColor = primary
        currentNetworkDetailLabel.textColor = secondary.withAlphaComponent(0.72)
        networksHeaderLabel.textColor = secondary.withAlphaComponent(0.58)
        emptyStateLabel.textColor = secondary.withAlphaComponent(0.65)
        passwordTitleLabel.textColor = primary
        passwordHintLabel.textColor = secondary.withAlphaComponent(0.72)
        topDivider.layer?.backgroundColor = border.withAlphaComponent(0.18).cgColor
        bottomDivider.layer?.backgroundColor = border.withAlphaComponent(0.18).cgColor

        styleActionButton(refreshButton, label: refreshLabel, accent: accent, border: border)
        styleActionButton(settingsButton, label: settingsLabel, accent: accent, border: border)
        styleActionButton(passwordCancelButton, label: passwordCancelLabel, accent: secondary, border: border)
        styleActionButton(passwordJoinButton, label: passwordJoinLabel, accent: accent, border: border)

        if isOpen {
            renderNetworks()
        }
    }

    private func styleActionButton(
        _ button: ClickablePill,
        label: NSTextField,
        accent: NSColor,
        border: NSColor
    ) {
        button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        button.layer?.borderColor = border.withAlphaComponent(0.18).cgColor
        label.textColor = accent
    }

    public func refreshData() {
        NetworkMonitor.requestAuthorizationIfNeeded()
        currentSSID = NetworkMonitor.currentSSID()
        let poweredOn = NetworkMonitor.isWiFiPoweredOn()
        powerSwitch.state = poweredOn ? .on : .off
        refreshButton.isEnabled = poweredOn
        updateCurrentNetworkState()
        updatePermissionAction()

        if poweredOn {
            refreshNetworks()
        } else {
            scanTask?.cancel()
            isLoadingNetworks = false
            networkErrorMessage = nil
            networks = []
            renderNetworks()
        }
    }

    public func refreshNetworks() {
        guard isOpen else { return }
        guard NetworkMonitor.isWiFiPoweredOn() else {
            networks = []
            isLoadingNetworks = false
            updateCurrentNetworkState()
            renderNetworks()
            return
        }

        guard hasLocationPermission else {
            networks = []
            isLoadingNetworks = false
            networkErrorMessage = NetworkMonitorError.locationAuthorizationRequired.localizedDescription
            updatePermissionAction()
            renderNetworks()
            return
        }

        scanTask?.cancel()
        isLoadingNetworks = true
        networkErrorMessage = nil
        refreshButton.isEnabled = false
        renderNetworks()

        let generation = operationGeneration
        scanTask = Task { [weak self] in
            do {
                let scanned = try await NetworkMonitor.availableNetworks()
                guard let self,
                      Self.shouldApplyAsyncResult(
                        isOpen: self.isOpen,
                        isCancelled: Task.isCancelled,
                        generation: generation,
                        currentGeneration: self.operationGeneration
                      ) else {
                    return
                }
                self.networks = Self.sortedNetworks(scanned, connectedSSID: self.currentSSID)
                self.isLoadingNetworks = false
                self.networkErrorMessage = nil
                self.refreshButton.isEnabled = true
                self.renderNetworks()
                self.scanTask = nil
            } catch {
                guard let self,
                      Self.shouldApplyAsyncResult(
                        isOpen: self.isOpen,
                        isCancelled: Task.isCancelled,
                        generation: generation,
                        currentGeneration: self.operationGeneration
                      ) else {
                    return
                }
                self.networks = []
                self.isLoadingNetworks = false
                self.networkErrorMessage = error.localizedDescription
                self.refreshButton.isEnabled = true
                self.renderNetworks()
                self.scanTask = nil
            }
        }
    }

    public static func sortedNetworks(_ networks: [WiFiNetwork], connectedSSID: String) -> [WiFiNetwork] {
        networks.sorted { lhs, rhs in
            if lhs.ssid == connectedSSID && rhs.ssid != connectedSSID {
                return true
            }
            if rhs.ssid == connectedSSID && lhs.ssid != connectedSSID {
                return false
            }
            if lhs.rssi == rhs.rssi {
                return lhs.ssid.localizedCaseInsensitiveCompare(rhs.ssid) == .orderedAscending
            }
            return lhs.rssi > rhs.rssi
        }
    }

    public static func signalIcon(for rssi: Int) -> String {
        if rssi >= -55 { return "󰤨" }
        if rssi >= -67 { return "󰤥" }
        if rssi >= -75 { return "󰤢" }
        return "󰤟"
    }

    private func updateCurrentNetworkState() {
        let off = currentSSID == "Off" || !NetworkMonitor.isWiFiPoweredOn()
        if off {
            currentNetworkIconLabel.stringValue = "󰤭"
            currentNetworkLabel.stringValue = "Wi-Fi is off"
            currentNetworkDetailLabel.stringValue = "Turn it on to scan nearby networks"
            return
        }

        switch currentSSID {
        case "Disconnected", "Wi-Fi":
            currentNetworkIconLabel.stringValue = "󰤩"
            currentNetworkLabel.stringValue = "Not connected"
            currentNetworkDetailLabel.stringValue = "Choose a network below"
        case "Ethernet":
            currentNetworkIconLabel.stringValue = "󰈀"
            currentNetworkLabel.stringValue = "Ethernet"
            currentNetworkDetailLabel.stringValue = "Connected using a wired network"
        case "Connected":
            currentNetworkIconLabel.stringValue = "󰤨"
            currentNetworkLabel.stringValue = "Connected"
            currentNetworkDetailLabel.stringValue = "Network connection is active"
        default:
            currentNetworkIconLabel.stringValue = "󰤨"
            currentNetworkLabel.stringValue = currentSSID
            currentNetworkDetailLabel.stringValue = "Connected"
        }
    }

    private func renderNetworks() {
        for subview in networksStack.arrangedSubviews {
            networksStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        let poweredOn = NetworkMonitor.isWiFiPoweredOn()
        if !poweredOn {
            emptyStateLabel.stringValue = "Wi-Fi is off"
        } else if isLoadingNetworks && networks.isEmpty {
            emptyStateLabel.stringValue = "Scanning for networks..."
        } else if let networkErrorMessage {
            emptyStateLabel.stringValue = networkErrorMessage
        } else if networks.isEmpty {
            emptyStateLabel.stringValue = "No Wi-Fi networks found\nAllow Location Services if networks are nearby"
        }
        emptyStateLabel.isHidden = !networks.isEmpty

        let theme = HyprTheme.shared
        let accent = theme.resolveColor(currentBarColors.network, fallback: theme.primary)
        let primary = theme.resolveColor(currentBarColors.windowTitle, fallback: theme.onSurface)
        let secondary = theme.resolveColor(currentBarColors.clock, fallback: theme.secondary)

        for network in networks {
            let isConnected = network.ssid == currentSSID
            let row = ClickablePill()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.wantsLayer = true
            row.layer?.cornerRadius = 6.0
            row.layer?.borderWidth = 1.0
            row.layer?.backgroundColor = isConnected
                ? accent.withAlphaComponent(0.18).cgColor
                : NSColor.clear.cgColor
            row.layer?.borderColor = isConnected
                ? accent.withAlphaComponent(0.38).cgColor
                : NSColor.white.withAlphaComponent(0.04).cgColor
            row.toolTip = network.isEnterprise
                ? "Open Network Settings for \(network.ssid)"
                : "Connect to \(network.ssid)"
            row.setAccessibilityLabel(network.ssid)

            let signalLabel = NSTextField(labelWithString: Self.signalIcon(for: network.rssi))
            signalLabel.translatesAutoresizingMaskIntoConstraints = false
            signalLabel.font = .barFont(ofSize: 13, weight: .bold)
            signalLabel.textColor = isConnected ? accent : primary.withAlphaComponent(0.85)
            row.addSubview(signalLabel)

            let nameLabel = NSTextField(labelWithString: network.ssid)
            nameLabel.translatesAutoresizingMaskIntoConstraints = false
            nameLabel.font = .barFont(ofSize: 11, weight: isConnected ? .bold : .medium)
            nameLabel.textColor = primary.withAlphaComponent(isConnected ? 1.0 : 0.88)
            nameLabel.lineBreakMode = .byTruncatingTail
            nameLabel.maximumNumberOfLines = 1
            nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            row.addSubview(nameLabel)

            let trailingLabel = NSTextField(labelWithString: network.isEnterprise ? "Settings" : (network.isSecure ? "󰌾" : ""))
            trailingLabel.translatesAutoresizingMaskIntoConstraints = false
            trailingLabel.font = .barFont(ofSize: network.isEnterprise ? 9 : 11, weight: .bold)
            trailingLabel.textColor = secondary.withAlphaComponent(0.72)
            row.addSubview(trailingLabel)

            let checkLabel = NSTextField(labelWithString: isConnected ? "✓" : "")
            checkLabel.translatesAutoresizingMaskIntoConstraints = false
            checkLabel.font = .barFont(ofSize: 10, weight: .bold)
            checkLabel.textColor = accent
            row.addSubview(checkLabel)

            NSLayoutConstraint.activate([
                row.heightAnchor.constraint(equalToConstant: 32.0),
                signalLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 9.0),
                signalLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                signalLabel.widthAnchor.constraint(equalToConstant: 18.0),

                nameLabel.leadingAnchor.constraint(equalTo: signalLabel.trailingAnchor, constant: 6.0),
                nameLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingLabel.leadingAnchor, constant: -6.0),

                trailingLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                trailingLabel.trailingAnchor.constraint(equalTo: checkLabel.leadingAnchor, constant: -7.0),

                checkLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -9.0),
                checkLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                checkLabel.widthAnchor.constraint(equalToConstant: 12.0)
            ])

            row.onClick = { [weak self] in
                self?.handleNetworkSelection(network)
            }

            networksStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: networksStack.widthAnchor).isActive = true
        }

        updatePermissionAction()
    }

    private func handleNetworkSelection(_ network: WiFiNetwork) {
        guard !isConnecting else { return }
        guard network.ssid != currentSSID else { return }

        if network.isEnterprise {
            openNetworkSettings()
            return
        }

        if network.isSecure && !network.isKnown {
            showPasswordPrompt(for: network)
        } else {
            connect(to: network, password: nil)
        }
    }

    private func connect(to network: WiFiNetwork, password: String?) {
        guard isOpen, !isConnecting else { return }
        scanTask?.cancel()
        scanTask = nil
        connectTask?.cancel()
        connectTask = nil
        powerTask?.cancel()
        powerTask = nil
        operationGeneration &+= 1
        let generation = operationGeneration
        isConnecting = true
        currentNetworkDetailLabel.stringValue = "Connecting to \(network.ssid)..."
        emptyStateLabel.isHidden = true

        connectTask = Task { [weak self] in
            do {
                try await NetworkMonitor.connect(to: network.ssid, password: password)
                guard let self,
                      Self.shouldApplyAsyncResult(
                        isOpen: self.isOpen,
                        isCancelled: Task.isCancelled,
                        generation: generation,
                        currentGeneration: self.operationGeneration
                      ) else {
                    return
                }
                self.currentSSID = network.ssid
                self.isConnecting = false
                self.connectTask = nil
                self.hidePasswordPrompt()
                self.updateCurrentNetworkState()
                self.currentNetworkDetailLabel.stringValue = "Connected"
                self.refreshNetworks()
            } catch {
                guard let self,
                      Self.shouldApplyAsyncResult(
                        isOpen: self.isOpen,
                        isCancelled: Task.isCancelled,
                        generation: generation,
                        currentGeneration: self.operationGeneration
                      ) else {
                    return
                }
                self.isConnecting = false
                self.connectTask = nil
                if network.isSecure && password == nil {
                    self.showPasswordPrompt(for: network)
                    self.passwordHintLabel.stringValue = error.localizedDescription
                } else {
                    self.currentNetworkDetailLabel.stringValue = error.localizedDescription
                }
            }
        }
    }

    private func showPasswordPrompt(for network: WiFiNetwork) {
        selectedNetwork = network
        passwordField.stringValue = ""
        passwordTitleLabel.stringValue = network.ssid
        passwordHintLabel.stringValue = "Enter the network password"
        passwordPromptView.isHidden = false
        resizePanel(showPasswordPrompt: true)
        makeFirstResponder(passwordField)
    }

    private func hidePasswordPrompt() {
        selectedNetwork = nil
        passwordField.stringValue = ""
        passwordPromptView.isHidden = true
        resizePanel(showPasswordPrompt: false)
    }

    private func resizePanel(showPasswordPrompt: Bool) {
        let targetHeight = showPasswordPrompt ? Self.passwordPanelHeight : Self.panelHeight
        var targetFrame = frame
        let delta = targetHeight - targetFrame.height
        targetFrame.size.height = targetHeight
        targetFrame.origin.y -= delta
        setFrame(targetFrame, display: true, animate: true)
    }

    @objc private func joinPassword(_ sender: Any?) {
        joinSelectedNetwork()
    }

    private func joinSelectedNetwork() {
        guard let network = selectedNetwork else { return }
        let password = passwordField.stringValue
        guard !password.isEmpty else {
            passwordHintLabel.stringValue = "Password cannot be empty"
            NSSound.beep()
            return
        }
        passwordField.stringValue = ""
        connect(to: network, password: password)
    }

    @objc private func powerSwitchChanged(_ sender: NSSwitch) {
        let enabled = sender.state == .on
        sender.isEnabled = false
        scanTask?.cancel()
        scanTask = nil
        connectTask?.cancel()
        connectTask = nil
        isConnecting = false
        powerTask?.cancel()
        powerTask = nil
        operationGeneration &+= 1
        let generation = operationGeneration

        powerTask = Task { [weak self] in
            do {
                try await NetworkMonitor.setPower(enabled)
                guard let self,
                      Self.shouldApplyAsyncResult(
                        isOpen: self.isOpen,
                        isCancelled: Task.isCancelled,
                        generation: generation,
                        currentGeneration: self.operationGeneration
                      ) else {
                    return
                }
                self.currentSSID = NetworkMonitor.currentSSID()
                self.powerSwitch.isEnabled = true
                self.powerTask = nil
                self.updateCurrentNetworkState()
                if enabled {
                    self.refreshNetworks()
                } else {
                    self.scanTask?.cancel()
                    self.networks = []
                    self.isLoadingNetworks = false
                    self.networkErrorMessage = nil
                    self.refreshButton.isEnabled = false
                    self.renderNetworks()
                }
            } catch {
                guard let self,
                      Self.shouldApplyAsyncResult(
                        isOpen: self.isOpen,
                        isCancelled: Task.isCancelled,
                        generation: generation,
                        currentGeneration: self.operationGeneration
                      ) else {
                    return
                }
                self.powerSwitch.isEnabled = true
                self.powerTask = nil
                self.powerSwitch.state = enabled ? .off : .on
                self.currentNetworkDetailLabel.stringValue = error.localizedDescription
            }
        }
    }

    private var hasLocationPermission: Bool {
        let status = NetworkMonitor.locationAuthorizationStatus()
        return status == .authorizedAlways
    }

    private func updatePermissionAction() {
        switch NetworkMonitor.locationAuthorizationStatus() {
        case .notDetermined:
            settingsLabel.stringValue = "Allow Location Access"
        case .denied, .restricted:
            settingsLabel.stringValue = "Open Location Settings"
        default:
            settingsLabel.stringValue = "Open Network Settings"
        }
    }

    private func handleSettingsAction() {
        switch NetworkMonitor.locationAuthorizationStatus() {
        case .notDetermined:
            NetworkMonitor.requestAuthorizationIfNeeded()
            openPrivacySettings()
        case .denied, .restricted:
            openPrivacySettings()
        default:
            openNetworkSettings()
        }
    }

    private func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
        dismissPopover(animate: false)
    }

    private func openNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") {
            NSWorkspace.shared.open(url)
        }
        dismissPopover(animate: false)
    }

    public func showPopover(animate: Bool = true) {
        guard !isOpen else { return }
        operationGeneration &+= 1
        scanTask?.cancel()
        connectTask?.cancel()
        powerTask?.cancel()
        isConnecting = false
        isOpen = true
        refreshData()

        networkStateObserver = NotificationCenter.default.addObserver(
            forName: NetworkMonitor.stateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isOpen else { return }
                self.currentSSID = NetworkMonitor.currentSSID()
                self.updateCurrentNetworkState()
            }
        }

        locationAuthorizationObserver = NotificationCenter.default.addObserver(
            forName: NetworkMonitor.locationAuthorizationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isOpen else { return }
                self.updatePermissionAction()
                if self.hasLocationPermission && NetworkMonitor.isWiFiPoweredOn() {
                    self.refreshNetworks()
                } else {
                    self.renderNetworks()
                }
            }
        }

        if animate {
            alphaValue = 0.0
            orderFront(nil)
            makeKey()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                animator().alphaValue = 1.0
            }
        } else {
            alphaValue = 1.0
            orderFront(nil)
            makeKey()
        }

        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isOpen else { return event }
            if let clickWindow = event.window, clickWindow === self {
                return event
            }
            if let clickWindow = event.window, clickWindow is HyprBarWindow {
                let pointInBar = clickWindow.contentView?.convert(event.locationInWindow, from: nil) ?? .zero
                if let bar = clickWindow.contentView as? BarView ?? (clickWindow as? HyprBarWindow)?.barView {
                    let pointInNetwork = bar.networkContainer.convert(pointInBar, from: bar)
                    if bar.networkContainer.bounds.contains(pointInNetwork) {
                        return event
                    }
                }
                self.dismissPopover()
                return event
            }
            self.dismissPopover()
            return event
        }

        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.dismissPopover()
            }
        }
    }

    public func dismissPopover(animate: Bool = true) {
        guard isOpen else { return }
        isOpen = false
        operationGeneration &+= 1
        scanTask?.cancel()
        scanTask = nil
        connectTask?.cancel()
        connectTask = nil
        powerTask?.cancel()
        powerTask = nil
        isConnecting = false

        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let observer = networkStateObserver {
            NotificationCenter.default.removeObserver(observer)
            networkStateObserver = nil
        }
        if let observer = locationAuthorizationObserver {
            NotificationCenter.default.removeObserver(observer)
            locationAuthorizationObserver = nil
        }

        onClose?()

        if animate {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.12
                animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.orderOut(nil)
                }
            })
        } else {
            alphaValue = 0.0
            orderOut(nil)
        }
    }

    deinit {
        MainActor.assumeIsolated {
            scanTask?.cancel()
            connectTask?.cancel()
            powerTask?.cancel()
            if let observer = networkStateObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            if let observer = locationAuthorizationObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            if let monitor = outsideClickMonitor {
                NSEvent.removeMonitor(monitor)
            }
            if let monitor = globalClickMonitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }

    public nonisolated static func shouldApplyAsyncResult(
        isOpen: Bool,
        isCancelled: Bool,
        generation: Int,
        currentGeneration: Int
    ) -> Bool {
        isOpen && !isCancelled && generation == currentGeneration
    }
}

private final class WiFiFlippedView: NSView {
    override var isFlipped: Bool { true }
}
