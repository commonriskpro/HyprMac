import Cocoa
import Foundation

/// Slide-in notification center drawer matching SwayNC / mxmrn design:
/// 350.0 pt width, Matugen glassmorphism, 10px rounded corners, 48x48 icons, DND, volume slider, clear-all.
@MainActor
public final class NotificationCenterDrawer: NSPanel {
    private static var sharedInstance: NotificationCenterDrawer?

    public static var shared: NotificationCenterDrawer {
        if let existing = sharedInstance {
            return existing
        }
        let created = NotificationCenterDrawer()
        sharedInstance = created
        return created
    }

    /// Returns the drawer only when it has already been created, so background
    /// notification updates do not allocate the full panel on first launch.
    public static var sharedIfLoaded: NotificationCenterDrawer? {
        sharedInstance
    }

    public static func applyThemeIfLoaded() {
        sharedInstance?.applyTheme()
    }

    public static let drawerWidth: CGFloat = 350.0
    public static let drawerMarginRight: CGFloat = 10.0

    private let capsuleView = FloatingCapsuleView(cornerRadius: 10.0, surfaceAlpha: 0.65)

    // Header
    private let titleLabel = NSTextField(labelWithString: "󰂚  :: Notifications")
    private let clearAllButton = ClickablePill()
    private let clearAllLabel = NSTextField(labelWithString: "󰎟  Clear")

    // Widgets
    private let dndPill = NSView()
    private let dndLabel = NSTextField(labelWithString: "Do Not Disturb")
    private let dndSwitch = NSSwitch()
    private let volPill = NSView()
    private let volIconLabel = NSTextField(labelWithString: "󰕾 ")
    private let volumeSlider = NSSlider()
    private let volumeValueLabel = NSTextField(labelWithString: "80%")
    private let devicesPill = NSView()
    private let devicesHeaderLabel = NSTextField(labelWithString: "󰓃  Output Devices")
    private let devicesStackView = NSStackView()
    private var volumeObserver: Any?

    // Notification History List
    private let scrollView = NSScrollView()
    private let cardsStackView = NSStackView()
    private let emptyLabel = NSTextField(labelWithString: "No Notifications")

    private var outsideClickMonitor: Any?
    private weak var anchorScreen: NSScreen?
    private var anchorDisplayID: CGDirectDisplayID?
    private var anchorScreenFrame: NSRect = .zero
    private var anchorBarFrame: NSRect?
    public private(set) var isOpen: Bool = false

    public init() {
        let screen = NSScreen.screens.first
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let barBottom = HyprBarWindow.shared?.frame.minY ?? (screenFrame.maxY - 40.0)
        let topY = barBottom - 10.0
        let drawerHeight = min(680.0, max(300.0, topY - (screenFrame.minY + 20.0)))

        let initialFrame = NSRect(
            x: screenFrame.maxX,
            y: topY - drawerHeight,
            width: Self.drawerWidth,
            height: drawerHeight
        )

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
        let theme = HyprTheme.shared

        // 1. Header Row: Title + Clear All Button
        let headerView = NSView()
        headerView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(headerView)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.isEditable = false
        titleLabel.isSelectable = false
        titleLabel.font = .barFont(ofSize: 12.5, weight: .bold, italic: true)
        titleLabel.textColor = theme.primary
        headerView.addSubview(titleLabel)

        clearAllButton.translatesAutoresizingMaskIntoConstraints = false
        clearAllButton.wantsLayer = true
        clearAllButton.layer?.cornerRadius = 10.0
        clearAllButton.layer?.backgroundColor = theme.surface.withAlphaComponent(0.65 * 0.75).cgColor
        clearAllButton.layer?.borderWidth = 1.0
        clearAllButton.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        clearAllButton.onClick = {
            NotificationCenterManager.shared.clearAll()
        }
        headerView.addSubview(clearAllButton)

        clearAllLabel.translatesAutoresizingMaskIntoConstraints = false
        clearAllLabel.isEditable = false
        clearAllLabel.isSelectable = false
        clearAllLabel.font = .barFont(ofSize: 11.0, weight: .bold)
        clearAllLabel.textColor = theme.tertiary
        clearAllButton.addSubview(clearAllLabel)

        NSLayoutConstraint.activate([
            clearAllLabel.centerXAnchor.constraint(equalTo: clearAllButton.centerXAnchor),
            clearAllLabel.centerYAnchor.constraint(equalTo: clearAllButton.centerYAnchor),
            clearAllLabel.leadingAnchor.constraint(equalTo: clearAllButton.leadingAnchor, constant: 8.0),
            clearAllLabel.trailingAnchor.constraint(equalTo: clearAllButton.trailingAnchor, constant: -8.0),
            clearAllButton.heightAnchor.constraint(equalToConstant: 24.0),

            titleLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            clearAllButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            clearAllButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
            headerView.heightAnchor.constraint(equalToConstant: 28.0)
        ])

        // 2. DND Toggle Widget
        dndPill.translatesAutoresizingMaskIntoConstraints = false
        dndPill.wantsLayer = true
        dndPill.layer?.cornerRadius = 8.0
        dndPill.layer?.backgroundColor = theme.surface.withAlphaComponent(0.65 * 0.75).cgColor
        dndPill.layer?.borderWidth = 1.0
        dndPill.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        container.addSubview(dndPill)

        dndLabel.translatesAutoresizingMaskIntoConstraints = false
        dndLabel.isEditable = false
        dndLabel.isSelectable = false
        dndLabel.font = .barFont(ofSize: 11.5, weight: .bold)
        dndLabel.textColor = theme.onSurface
        dndPill.addSubview(dndLabel)

        dndSwitch.translatesAutoresizingMaskIntoConstraints = false
        dndSwitch.target = self
        dndSwitch.action = #selector(dndToggled(_:))
        dndPill.addSubview(dndSwitch)

        NSLayoutConstraint.activate([
            dndPill.heightAnchor.constraint(equalToConstant: 38.0),
            dndLabel.leadingAnchor.constraint(equalTo: dndPill.leadingAnchor, constant: 12.0),
            dndLabel.centerYAnchor.constraint(equalTo: dndPill.centerYAnchor),
            dndSwitch.trailingAnchor.constraint(equalTo: dndPill.trailingAnchor, constant: -12.0),
            dndSwitch.centerYAnchor.constraint(equalTo: dndPill.centerYAnchor)
        ])

        // 3. Volume Slider Widget
        volPill.translatesAutoresizingMaskIntoConstraints = false
        volPill.wantsLayer = true
        volPill.layer?.cornerRadius = 8.0
        volPill.layer?.backgroundColor = theme.surface.withAlphaComponent(0.65 * 0.75).cgColor
        volPill.layer?.borderWidth = 1.0
        volPill.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        container.addSubview(volPill)

        volIconLabel.translatesAutoresizingMaskIntoConstraints = false
        volIconLabel.isEditable = false
        volIconLabel.isSelectable = false
        volIconLabel.font = .barFont(ofSize: 13.0, weight: .bold)
        volIconLabel.textColor = theme.tertiary
        volPill.addSubview(volIconLabel)

        let currentVol = VolumeMonitor.currentVolume()
        volumeSlider.translatesAutoresizingMaskIntoConstraints = false
        volumeSlider.minValue = 0.0
        volumeSlider.maxValue = 100.0
        volumeSlider.doubleValue = Double(currentVol)
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeChanged(_:))
        volPill.addSubview(volumeSlider)

        volumeValueLabel.translatesAutoresizingMaskIntoConstraints = false
        volumeValueLabel.isEditable = false
        volumeValueLabel.isSelectable = false
        volumeValueLabel.font = .barFont(ofSize: 11.0, weight: .bold)
        volumeValueLabel.textColor = theme.onSurface
        volumeValueLabel.stringValue = "\(currentVol)%"
        volPill.addSubview(volumeValueLabel)

        NSLayoutConstraint.activate([
            volPill.heightAnchor.constraint(equalToConstant: 38.0),
            volIconLabel.leadingAnchor.constraint(equalTo: volPill.leadingAnchor, constant: 12.0),
            volIconLabel.centerYAnchor.constraint(equalTo: volPill.centerYAnchor),
            volIconLabel.widthAnchor.constraint(equalToConstant: 22.0),

            volumeValueLabel.trailingAnchor.constraint(equalTo: volPill.trailingAnchor, constant: -12.0),
            volumeValueLabel.centerYAnchor.constraint(equalTo: volPill.centerYAnchor),
            volumeValueLabel.widthAnchor.constraint(equalToConstant: 36.0),

            volumeSlider.leadingAnchor.constraint(equalTo: volIconLabel.trailingAnchor, constant: 4.0),
            volumeSlider.trailingAnchor.constraint(equalTo: volumeValueLabel.leadingAnchor, constant: -6.0),
            volumeSlider.centerYAnchor.constraint(equalTo: volPill.centerYAnchor)
        ])

        // 3.1 Audio Output Devices Widget
        devicesPill.translatesAutoresizingMaskIntoConstraints = false
        devicesPill.wantsLayer = true
        devicesPill.layer?.cornerRadius = 8.0
        devicesPill.layer?.backgroundColor = theme.surface.withAlphaComponent(0.65 * 0.75).cgColor
        devicesPill.layer?.borderWidth = 1.0
        devicesPill.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        container.addSubview(devicesPill)

        devicesHeaderLabel.translatesAutoresizingMaskIntoConstraints = false
        devicesHeaderLabel.isEditable = false
        devicesHeaderLabel.isSelectable = false
        devicesHeaderLabel.font = .barFont(ofSize: 10.5, weight: .bold)
        devicesHeaderLabel.textColor = theme.onSurface.withAlphaComponent(0.60)
        devicesPill.addSubview(devicesHeaderLabel)

        devicesStackView.translatesAutoresizingMaskIntoConstraints = false
        devicesStackView.orientation = .vertical
        devicesStackView.alignment = .leading
        devicesStackView.spacing = 4.0
        devicesPill.addSubview(devicesStackView)

        NSLayoutConstraint.activate([
            devicesHeaderLabel.topAnchor.constraint(equalTo: devicesPill.topAnchor, constant: 8.0),
            devicesHeaderLabel.leadingAnchor.constraint(equalTo: devicesPill.leadingAnchor, constant: 12.0),
            devicesHeaderLabel.trailingAnchor.constraint(equalTo: devicesPill.trailingAnchor, constant: -12.0),

            devicesStackView.topAnchor.constraint(equalTo: devicesHeaderLabel.bottomAnchor, constant: 6.0),
            devicesStackView.leadingAnchor.constraint(equalTo: devicesPill.leadingAnchor, constant: 8.0),
            devicesStackView.trailingAnchor.constraint(equalTo: devicesPill.trailingAnchor, constant: -8.0),
            devicesStackView.bottomAnchor.constraint(equalTo: devicesPill.bottomAnchor, constant: -8.0)
        ])

        // 4. Scrollable History List
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        container.addSubview(scrollView)

        let flippedDoc = FlippedClipView()
        flippedDoc.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = flippedDoc

        cardsStackView.translatesAutoresizingMaskIntoConstraints = false
        cardsStackView.orientation = .vertical
        cardsStackView.alignment = .width
        cardsStackView.distribution = .fill
        cardsStackView.spacing = 8.0
        flippedDoc.addSubview(cardsStackView)

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.isEditable = false
        emptyLabel.isSelectable = false
        emptyLabel.font = .barFont(ofSize: 13.0, weight: .medium, italic: true)
        emptyLabel.textColor = theme.onSurface.withAlphaComponent(0.50)
        emptyLabel.alignment = .center
        emptyLabel.stringValue = "No Notifications"
        flippedDoc.addSubview(emptyLabel)

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: container.topAnchor, constant: 14.0),
            headerView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14.0),
            headerView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14.0),

            dndPill.topAnchor.constraint(equalTo: headerView.bottomAnchor, constant: 10.0),
            dndPill.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14.0),
            dndPill.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14.0),

            volPill.topAnchor.constraint(equalTo: dndPill.bottomAnchor, constant: 8.0),
            volPill.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14.0),
            volPill.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14.0),

            devicesPill.topAnchor.constraint(equalTo: volPill.bottomAnchor, constant: 8.0),
            devicesPill.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14.0),
            devicesPill.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14.0),

            scrollView.topAnchor.constraint(equalTo: devicesPill.bottomAnchor, constant: 10.0),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12.0),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12.0),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12.0),

            flippedDoc.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            flippedDoc.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            flippedDoc.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            cardsStackView.topAnchor.constraint(equalTo: flippedDoc.topAnchor),
            cardsStackView.leadingAnchor.constraint(equalTo: flippedDoc.leadingAnchor),
            cardsStackView.trailingAnchor.constraint(equalTo: flippedDoc.trailingAnchor),
            cardsStackView.bottomAnchor.constraint(equalTo: flippedDoc.bottomAnchor),
            cardsStackView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: flippedDoc.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: flippedDoc.centerYAnchor, constant: 40.0)
        ])

        reloadHistory()
        reloadAudioDevices()
    }

    @objc private func dndToggled(_ sender: NSSwitch) {
        NotificationCenterManager.shared.isDoNotDisturb = (sender.state == .on)
    }

    public func applyTheme() {
        let theme = HyprTheme.shared
        let capsuleAlpha = HyprBarWindow.shared?.barView.capsuleAlpha ?? 0.65
        capsuleView.theme = theme
        capsuleView.surfaceAlpha = capsuleAlpha
        capsuleView.updateTheme()

        titleLabel.textColor = theme.primary
        clearAllButton.layer?.backgroundColor = theme.surface.withAlphaComponent(capsuleAlpha * 0.75).cgColor
        clearAllButton.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        clearAllLabel.textColor = theme.tertiary

        dndPill.layer?.backgroundColor = theme.surface.withAlphaComponent(capsuleAlpha * 0.75).cgColor
        dndPill.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        dndLabel.textColor = theme.onSurface

        volPill.layer?.backgroundColor = theme.surface.withAlphaComponent(capsuleAlpha * 0.75).cgColor
        volPill.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        volIconLabel.textColor = theme.tertiary
        volumeValueLabel.textColor = theme.onSurface

        devicesPill.layer?.backgroundColor = theme.surface.withAlphaComponent(capsuleAlpha * 0.75).cgColor
        devicesPill.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        devicesHeaderLabel.textColor = theme.onSurface.withAlphaComponent(0.60)

        emptyLabel.textColor = theme.onSurface.withAlphaComponent(0.50)

        reloadAudioDevices()
        for subview in cardsStackView.arrangedSubviews {
            if let card = subview as? NotificationCardView {
                card.applyTheme()
            }
        }
    }

    @objc private func volumeChanged(_ sender: NSSlider) {
        let vol = Int(sender.doubleValue)
        VolumeMonitor.setVolume(vol)
        volumeValueLabel.stringValue = "\(vol)%"
    }

    public func updateVolumeUI() {
        let vol = VolumeMonitor.currentVolume()
        if abs(volumeSlider.doubleValue - Double(vol)) >= 1.0 {
            volumeSlider.doubleValue = Double(vol)
        }
        volumeValueLabel.stringValue = "\(vol)%"
    }

    public func reloadAudioDevices() {
        for sub in devicesStackView.arrangedSubviews {
            devicesStackView.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        let devices = VolumeMonitor.outputDevices()
        let theme = HyprTheme.shared

        for dev in devices {
            let row = ClickablePill()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.wantsLayer = true
            row.layer?.cornerRadius = 6.0
            row.heightAnchor.constraint(equalToConstant: 26.0).isActive = true

            if dev.isDefault {
                row.layer?.backgroundColor = theme.primary.withAlphaComponent(0.20).cgColor
                row.layer?.borderWidth = 1.0
                row.layer?.borderColor = theme.primary.withAlphaComponent(0.40).cgColor
            } else {
                row.layer?.backgroundColor = NSColor.clear.cgColor
                row.layer?.borderWidth = 1.0
                row.layer?.borderColor = NSColor(white: 1.0, alpha: 0.05).cgColor
            }

            let iconLabel = NSTextField(labelWithString: dev.icon)
            iconLabel.translatesAutoresizingMaskIntoConstraints = false
            iconLabel.isEditable = false
            iconLabel.isSelectable = false
            iconLabel.font = .barFont(ofSize: 11.5, weight: .bold)
            iconLabel.textColor = dev.isDefault ? theme.primary : theme.onSurface.withAlphaComponent(0.80)
            row.addSubview(iconLabel)

            let nameLabel = NSTextField(labelWithString: dev.name)
            nameLabel.translatesAutoresizingMaskIntoConstraints = false
            nameLabel.isEditable = false
            nameLabel.isSelectable = false
            nameLabel.font = .barFont(ofSize: 11.0, weight: dev.isDefault ? .bold : .medium)
            nameLabel.textColor = dev.isDefault ? theme.onSurface : theme.onSurface.withAlphaComponent(0.85)
            nameLabel.lineBreakMode = .byTruncatingTail
            nameLabel.maximumNumberOfLines = 1
            nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            nameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
            row.addSubview(nameLabel)

            let checkLabel = NSTextField(labelWithString: dev.isDefault ? "✓" : "")
            checkLabel.translatesAutoresizingMaskIntoConstraints = false
            checkLabel.isEditable = false
            checkLabel.isSelectable = false
            checkLabel.font = .barFont(ofSize: 11.0, weight: .bold)
            checkLabel.textColor = theme.primary
            row.addSubview(checkLabel)

            NSLayoutConstraint.activate([
                iconLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 8.0),
                iconLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                iconLabel.widthAnchor.constraint(equalToConstant: 18.0),

                checkLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -8.0),
                checkLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor),

                nameLabel.leadingAnchor.constraint(equalTo: iconLabel.trailingAnchor, constant: 6.0),
                nameLabel.trailingAnchor.constraint(equalTo: checkLabel.leadingAnchor, constant: -6.0),
                nameLabel.centerYAnchor.constraint(equalTo: row.centerYAnchor)
            ])

            row.onClick = { [weak self] in
                VolumeMonitor.setOutputDevice(dev.id)
                self?.reloadAudioDevices()
            }

            devicesStackView.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: devicesStackView.widthAnchor).isActive = true
        }
    }

    /// Re-renders the list of notification cards from NotificationCenterManager history.
    public func reloadHistory() {
        guard isOpen else { return }
        let items = NotificationCenterManager.shared.history
        emptyLabel.isHidden = !items.isEmpty

        dndSwitch.state = NotificationCenterManager.shared.isDoNotDisturb ? .on : .off
        let vol = VolumeMonitor.currentVolume()
        volumeSlider.doubleValue = Double(vol)
        volumeValueLabel.stringValue = "\(vol)%"

        let currentCards = cardsStackView.arrangedSubviews.compactMap { $0 as? NotificationCardView }
        let currentIDs = currentCards.map(\.notification.id)
        let newIDs = items.map(\.id)

        if currentIDs == newIDs {
            return
        }

        var existingCardsByID: [UUID: NotificationCardView] = [:]
        for card in currentCards {
            existingCardsByID[card.notification.id] = card
        }

        let newIDSet = Set(newIDs)

        // Remove dropped cards or non-card arranged subviews
        for view in cardsStackView.arrangedSubviews {
            if let card = view as? NotificationCardView {
                if !newIDSet.contains(card.notification.id) {
                    cardsStackView.removeArrangedSubview(card)
                    card.removeFromSuperview()
                }
            } else {
                cardsStackView.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
        }

        for (index, item) in items.enumerated() {
            if let card = existingCardsByID[item.id] {
                if index < cardsStackView.arrangedSubviews.count {
                    if cardsStackView.arrangedSubviews[index] !== card {
                        cardsStackView.insertArrangedSubview(card, at: index)
                    }
                } else {
                    cardsStackView.addArrangedSubview(card)
                }
            } else {
                let card = NotificationCardView(notification: item)
                card.translatesAutoresizingMaskIntoConstraints = false
                if index < cardsStackView.arrangedSubviews.count {
                    cardsStackView.insertArrangedSubview(card, at: index)
                } else {
                    cardsStackView.addArrangedSubview(card)
                }
                card.widthAnchor.constraint(equalTo: cardsStackView.widthAnchor).isActive = true
            }
        }
    }

    /// Pure drawer geometry for the clicked bar's physical screen.
    public static func frameGeometry(
        screenFrame: NSRect,
        anchorBarFrame: NSRect?
    ) -> (openFrame: NSRect, closedFrame: NSRect) {
        let barBottom = anchorBarFrame?.minY ?? (screenFrame.maxY - 40.0)
        let topY = barBottom - 10.0
        let drawerHeight = min(680.0, max(300.0, topY - (screenFrame.minY + 20.0)))

        let targetX = screenFrame.maxX - Self.drawerWidth - Self.drawerMarginRight
        let offscreenX = screenFrame.maxX

        let openFrame = NSRect(x: targetX, y: topY - drawerHeight, width: Self.drawerWidth, height: drawerHeight)
        let closedFrame = NSRect(x: offscreenX, y: topY - drawerHeight, width: Self.drawerWidth, height: drawerHeight)
        return (openFrame, closedFrame)
    }

    /// Computes drawer open and closed geometry anchored below HyprBar and 10 pt from right screen edge.
    public func calculateFrames(
        screen: NSScreen? = nil,
        anchorBarFrame: NSRect? = nil
    ) -> (openFrame: NSRect, closedFrame: NSRect) {
        let targetScreen = screen ?? anchorScreen ?? NSScreen.screens.first
        let screenFrame: NSRect
        if let targetScreen {
            screenFrame = targetScreen.frame
        } else if anchorScreenFrame != .zero {
            screenFrame = anchorScreenFrame
        } else {
            screenFrame = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        }
        let barFrame = anchorBarFrame ?? self.anchorBarFrame
        return Self.frameGeometry(screenFrame: screenFrame, anchorBarFrame: barFrame)
    }

    public func openDrawer(
        screen: NSScreen?,
        anchorBarFrame: NSRect,
        animate: Bool = true
    ) {
        guard !isOpen else { return }
        let targetScreen = screen ?? NSScreen.screens.first
        guard let targetScreen else { return }
        anchorScreen = targetScreen
        anchorDisplayID = targetScreen.hyprDisplayID
        anchorScreenFrame = targetScreen.frame
        self.anchorBarFrame = anchorBarFrame
        openDrawer(animate: animate)
    }

    /// Opens drawer with slide-in animation from the right.
    public func openDrawer(animate: Bool = true) {
        guard !isOpen else { return }
        if anchorScreenFrame == .zero, let screen = NSScreen.screens.first {
            anchorScreen = screen
            anchorDisplayID = screen.hyprDisplayID
            anchorScreenFrame = screen.frame
            anchorBarFrame = HyprBarWindow.shared.map { $0.frame }
        }
        isOpen = true

        applyTheme()
        reloadHistory()
        updateVolumeUI()
        reloadAudioDevices()

        if volumeObserver == nil {
            volumeObserver = NotificationCenter.default.addObserver(
                forName: VolumeMonitor.didChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.updateVolumeUI()
                    self?.reloadAudioDevices()
                }
            }
        }

        let (targetFrame, startFrame) = calculateFrames()

        if animate {
            setFrame(startFrame, display: true)
            alphaValue = 0.0
            orderFront(nil)

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                animator().setFrame(targetFrame, display: true)
                animator().alphaValue = 1.0
            }
        } else {
            setFrame(targetFrame, display: true)
            alphaValue = 1.0
            orderFront(nil)
        }

        // Outside click monitor to auto-dismiss
        outsideClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self, self.isOpen else { return event }
            if let clickWindow = event.window, clickWindow === self || clickWindow is HyprBarWindow {
                return event
            }
            self.closeDrawer()
            return event
        }
    }

    /// Closes drawer with slide-out animation to the right.
    public func closeDrawer(animate: Bool = true) {
        guard isOpen else { return }
        isOpen = false

        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
        if let obs = volumeObserver {
            NotificationCenter.default.removeObserver(obs)
            volumeObserver = nil
        }

        let (_, closedFrame) = calculateFrames(
            screen: anchorScreen,
            anchorBarFrame: anchorBarFrame
        )

        if animate {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                animator().setFrame(closedFrame, display: true)
                animator().alphaValue = 0.0
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.orderOut(nil)
                }
            })
        } else {
            setFrame(closedFrame, display: true)
            alphaValue = 0.0
            orderOut(nil)
        }
    }

    public func toggleDrawer(
        screen: NSScreen?,
        anchorBarFrame: NSRect
    ) {
        let requestedDisplayID = screen?.hyprDisplayID
        if isOpen && requestedDisplayID == anchorDisplayID {
            closeDrawer()
            return
        }
        if isOpen {
            closeDrawer(animate: false)
        }
        openDrawer(screen: screen, anchorBarFrame: anchorBarFrame)
    }

    public func toggleDrawer() {
        if isOpen {
            closeDrawer()
            return
        }
        let screen = NSScreen.screens.first
        let barFrame = HyprBarWindow.shared?.frame
            ?? NSRect(
                x: screen?.frame.minX ?? 0,
                y: (screen?.frame.maxY ?? 1080) - 37,
                width: screen?.frame.width ?? 1920,
                height: 32
            )
        openDrawer(screen: screen, anchorBarFrame: barFrame)
    }

    public override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            closeDrawer()
            return
        }
        super.keyDown(with: event)
    }

    deinit {
        MainActor.assumeIsolated {
            if let obs = self.volumeObserver {
                NotificationCenter.default.removeObserver(obs)
            }
            if let monitor = self.outsideClickMonitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}

/// Flipped coordinate container for top-down scroll layout
private final class FlippedClipView: NSView {
    override var isFlipped: Bool { true }
}

/// Individual notification card in the NotificationCenterDrawer history list.
@MainActor
public final class NotificationCardView: NSView {
    public let notification: HyprNotification
    private let dismissButton = ClickablePill()
    private let dismissLabel = NSTextField(labelWithString: "✕")
    private let summaryLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(labelWithString: "")
    private let textContainer = NSView()

    public init(notification: HyprNotification) {
        self.notification = notification
        super.init(frame: .zero)
        setupView()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupView() {
        wantsLayer = true
        layer?.cornerRadius = 10.0
        let theme = HyprTheme.shared
        layer?.backgroundColor = theme.surface.withAlphaComponent(0.45).cgColor
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor

        // App Icon (48x48)
        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.wantsLayer = true
        iconView.layer?.cornerRadius = 8.0
        iconView.layer?.masksToBounds = true
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = notification.icon ?? NSWorkspace.shared.icon(for: .application)
        addSubview(iconView)

        // Dismiss Button
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.wantsLayer = true
        dismissButton.layer?.cornerRadius = 11.0
        dismissButton.layer?.backgroundColor = theme.surface.withAlphaComponent(0.80).cgColor
        dismissButton.layer?.borderWidth = 1.0
        dismissButton.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        let notifID = notification.id
        dismissButton.onClick = {
            NotificationCenterManager.shared.removeNotification(id: notifID)
        }
        addSubview(dismissButton)

        dismissLabel.translatesAutoresizingMaskIntoConstraints = false
        dismissLabel.font = .barFont(ofSize: 10.0, weight: .bold)
        dismissLabel.textColor = theme.primary
        dismissButton.addSubview(dismissLabel)

        NSLayoutConstraint.activate([
            dismissLabel.centerXAnchor.constraint(equalTo: dismissButton.centerXAnchor),
            dismissLabel.centerYAnchor.constraint(equalTo: dismissButton.centerYAnchor)
        ])

        // Text column: app name + timestamp header, title, body
        textContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textContainer)

        let headerStack = NSStackView()
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerStack.orientation = .horizontal
        headerStack.distribution = .fill
        headerStack.alignment = .centerY
        headerStack.spacing = 6.0

        summaryLabel.stringValue = notification.appName.isEmpty ? notification.title : notification.appName
        summaryLabel.font = .barFont(ofSize: 11.5, weight: .bold, italic: true)
        summaryLabel.textColor = theme.primary
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.maximumNumberOfLines = 1
        summaryLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerStack.addArrangedSubview(summaryLabel)

        timeLabel.stringValue = notification.formattedTimestamp
        timeLabel.font = .barFont(ofSize: 10.5, weight: .bold, italic: true)
        timeLabel.textColor = theme.tertiary
        timeLabel.alignment = .right
        timeLabel.maximumNumberOfLines = 1
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        headerStack.addArrangedSubview(timeLabel)

        titleLabel.stringValue = notification.title
        titleLabel.font = .barFont(ofSize: 11.5, weight: .semibold)
        titleLabel.textColor = theme.onSurface
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.isHidden = notification.title.isEmpty || notification.title == summaryLabel.stringValue

        bodyLabel.stringValue = notification.body
        bodyLabel.font = .barFont(ofSize: 11.0, weight: .regular)
        bodyLabel.textColor = theme.onSurface.withAlphaComponent(0.85)
        bodyLabel.maximumNumberOfLines = 3
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.cell?.wraps = true
        bodyLabel.isHidden = notification.body.isEmpty

        let textStack = NSStackView(views: [headerStack, titleLabel, bodyLabel])
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.orientation = .vertical
        textStack.alignment = .width
        textStack.distribution = .fill
        textStack.spacing = 2.0
        textContainer.addSubview(textStack)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10.0),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 10.0),
            iconView.widthAnchor.constraint(equalToConstant: 48.0),
            iconView.heightAnchor.constraint(equalToConstant: 48.0),

            dismissButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10.0),
            dismissButton.topAnchor.constraint(equalTo: topAnchor, constant: 10.0),
            dismissButton.widthAnchor.constraint(equalToConstant: 22.0),
            dismissButton.heightAnchor.constraint(equalToConstant: 22.0),

            textContainer.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10.0),
            textContainer.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -8.0),
            textContainer.topAnchor.constraint(equalTo: topAnchor, constant: 10.0),
            textContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10.0),
            textContainer.heightAnchor.constraint(greaterThanOrEqualTo: iconView.heightAnchor),

            headerStack.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            titleLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            bodyLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            textStack.topAnchor.constraint(equalTo: textContainer.topAnchor),
            textStack.leadingAnchor.constraint(equalTo: textContainer.leadingAnchor),
            textStack.trailingAnchor.constraint(equalTo: textContainer.trailingAnchor),
            textStack.bottomAnchor.constraint(equalTo: textContainer.bottomAnchor)
        ])
    }

    public override func layout() {
        super.layout()
        let availableWidth = textContainer.frame.width
        guard availableWidth > 0, bodyLabel.preferredMaxLayoutWidth != availableWidth else { return }
        bodyLabel.preferredMaxLayoutWidth = availableWidth
        bodyLabel.invalidateIntrinsicContentSize()
    }

    public func applyTheme() {
        let theme = HyprTheme.shared
        layer?.backgroundColor = theme.surface.withAlphaComponent(0.45).cgColor
        layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        dismissButton.layer?.backgroundColor = theme.surface.withAlphaComponent(0.60).cgColor
        dismissLabel.textColor = theme.primary
        summaryLabel.textColor = theme.primary
        titleLabel.textColor = theme.onSurface
        timeLabel.textColor = theme.tertiary
        bodyLabel.textColor = theme.onSurface.withAlphaComponent(0.85)
    }

    public override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if dismissButton.frame.contains(loc) {
            return
        }
        if !notification.appIdentifier.isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: notification.appIdentifier) {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }
}
