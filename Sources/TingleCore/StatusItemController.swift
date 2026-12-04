import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement
import SwiftUI
import os

/// Owns the NSStatusItem and its menu; reflects coordinator state, gates the
/// TINGDISK items on volume mounts, surfaces permission problems, offers
/// input-device selection, and hosts the settings window.
final class StatusItemController: NSObject, NSMenuDelegate {
    private let configStore: ConfigStore
    private let coordinator: DetectionCoordinator
    private let permissions: PermissionsMonitor

    private let setupWindow = SetupWindow()
    private let statusItem: NSStatusItem
    private let statusLineItem = NSMenuItem(title: BackendState.idle.menuDescription, action: nil, keyEquivalent: "")
    private let batteryItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    // tinker routing readout: what a squeeze would do right now.
    private let frontmostRouteItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let fallbackRouteItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let lastRouteItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    /// Injects a synthetic ting event (menu "Simulate squeeze") so routing
    /// can be exercised with no ting attached.
    var onSimulatedEvent: ((TingEvent) -> Void)?
    /// "Reset Dictation" (same as the orange button's resyncDictation).
    var onResyncDictation: (() -> Void)?
    private let micPermissionItem = NSMenuItem(
        title: "⚠️ Grant microphone access…",
        action: #selector(fixMicrophonePermission),
        keyEquivalent: ""
    )
    private let axPermissionItem = NSMenuItem(
        title: "⚠️ Grant accessibility access…",
        action: #selector(fixAccessibilityPermission),
        keyEquivalent: ""
    )
    private let axRepairItem = NSMenuItem(
        title: "    Shown as granted but broken? Repair…",
        action: #selector(repairAccessibilityPermission),
        keyEquivalent: ""
    )
    private let inputDeviceItem = NSMenuItem(title: "Input device", action: nil, keyEquivalent: "")
    private let flashItem = NSMenuItem(title: "Flash EP…", action: #selector(flashEP), keyEquivalent: "")
    private let restoreItem = NSMenuItem(title: "Restore stock", action: #selector(restoreStock), keyEquivalent: "")
    private let firmwareItem = NSMenuItem(title: "Upgrade ting firmware…", action: #selector(upgradeFirmware), keyEquivalent: "")
    private let launchAtLoginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
    private let updateItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
    private let autoUpdateItem = NSMenuItem(title: "Check for Updates Automatically", action: #selector(toggleAutomaticUpdateChecks), keyEquivalent: "")
    private let updater = Updater()

    private let log = Logger(subsystem: Log.subsystem, category: "menu")
    private let settingsWindow: SettingsWindowController
    private let deviceModel = DeviceModel()
    /// Shown only while ⌥ is held when the menu opens (developer / setup
    /// items that otherwise live in Settings › Device).
    private var advancedItems: [NSMenuItem] = []

    init(configStore: ConfigStore, coordinator: DetectionCoordinator, permissions: PermissionsMonitor) {
        self.configStore = configStore
        self.coordinator = coordinator
        self.permissions = permissions
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.settingsWindow = SettingsWindowController(configStore: configStore, device: deviceModel)
        super.init()
        wireDeviceModel()

        permissions.onChange = { [weak self] in
            self?.updatePermissionItems()
            self?.refreshIcon()
        }

        if let button = statusItem.button {
            button.image = MenuBarIcon.image(dictating: false, dot: .none)
            button.toolTip = "tinker"
        }

        statusItem.menu = buildMenu()
        subscribeToCoordinator()
        observeVolumeMounts()
        updateTingleiskItems()
        updatePermissionItems()
        rebuildInputDeviceSubmenu()
        registerLaunchAtLoginOnFirstRun()
        updateLaunchAtLoginState()
        updater.onChange = { [weak self] in self?.refreshUpdateItem() }
        refreshUpdateItem()
        updater.startAutomaticChecks()
    }

    /// Refresh the dynamic bits every time the menu opens (device list,
    /// permission state, volume mounts can all change behind our back).
    func menuWillOpen(_ menu: NSMenu) {
        updateTingleiskItems()
        updatePermissionItems()
        rebuildInputDeviceSubmenu()
        updateLaunchAtLoginState()
        refreshRouteItems()
        refreshUpdateItem()
        let advanced = NSEvent.modifierFlags.contains(.option)
        for item in advancedItems { item.isHidden = !advanced }
    }

    // MARK: - Menu construction

    private func buildMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        advancedItems.removeAll()
        func advanced(_ item: NSMenuItem) -> NSMenuItem {
            item.isHidden = true
            advancedItems.append(item)
            return item
        }

        // Day to day: what the ting is doing, and where a squeeze goes.
        statusLineItem.isEnabled = false
        menu.addItem(statusLineItem)

        batteryItem.isEnabled = false
        batteryItem.isHidden = true
        menu.addItem(batteryItem)

        menu.addItem(.separator())
        frontmostRouteItem.isEnabled = false
        menu.addItem(frontmostRouteItem)
        fallbackRouteItem.isEnabled = false
        menu.addItem(advanced(fallbackRouteItem))
        lastRouteItem.isEnabled = false
        menu.addItem(advanced(lastRouteItem))
        let resyncItem = NSMenuItem(title: "Reset Dictation", action: #selector(resyncDictation), keyEquivalent: "")
        resyncItem.target = self
        resyncItem.toolTip = "Use when holding the handle stops recording and letting go starts it. Same as the orange button."
        menu.addItem(resyncItem)
        let simulateItem = NSMenuItem(title: "Simulate squeeze (2 s)", action: #selector(simulateSqueeze), keyEquivalent: "")
        simulateItem.target = self
        menu.addItem(advanced(simulateItem))
        menu.addItem(.separator())

        // Permission problems (hidden while everything is granted).
        micPermissionItem.target = self
        micPermissionItem.isHidden = true
        menu.addItem(micPermissionItem)
        axPermissionItem.target = self
        axPermissionItem.isHidden = true
        menu.addItem(axPermissionItem)
        axRepairItem.target = self
        axRepairItem.isHidden = true
        menu.addItem(axRepairItem)

        // Setup lives in Settings › Device; ⌥ shows it here too.
        inputDeviceItem.submenu = NSMenu()
        menu.addItem(advanced(inputDeviceItem))
        flashItem.target = self
        menu.addItem(advanced(flashItem))
        restoreItem.target = self
        menu.addItem(advanced(restoreItem))
        firmwareItem.target = self
        menu.addItem(advanced(firmwareItem))
        menu.addItem(advanced(.separator()))

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        let editConfigItem = NSMenuItem(title: "Edit config.toml…", action: #selector(openConfigFile), keyEquivalent: "")
        editConfigItem.target = self
        menu.addItem(advanced(editConfigItem))
        let viewDefaultsItem = NSMenuItem(title: "View default config…", action: #selector(openDefaultConfigFile), keyEquivalent: "")
        viewDefaultsItem.target = self
        menu.addItem(advanced(viewDefaultsItem))
        let diagnosticsItem = NSMenuItem(title: "Copy diagnostics", action: #selector(copyDiagnostics), keyEquivalent: "")
        diagnosticsItem.target = self
        menu.addItem(advanced(diagnosticsItem))

        let versionItem = NSMenuItem(title: Self.identityString(), action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(advanced(versionItem))

        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)
        updateItem.target = self
        menu.addItem(updateItem)
        autoUpdateItem.target = self
        menu.addItem(advanced(autoUpdateItem))

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp
        menu.addItem(quitItem)

        return menu
    }

    /// Release builds show the version; dev binaries show branch @ sha so
    /// it is always obvious WHICH build is running.
    private static func identityString() -> String {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            return "tinker \(version)"
        }
        let repo = URL(fileURLWithPath: CommandLine.arguments[0])
            .resolvingSymlinksInPath()
            .deletingLastPathComponent()   // debug/
            .deletingLastPathComponent()   // .build/
            .deletingLastPathComponent()   // repo root
        func git(_ args: [String]) -> String? {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = ["-C", repo.path] + args
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (out?.isEmpty ?? true) ? nil : out
        }
        let branch = git(["branch", "--show-current"]) ?? "?"
        let sha = git(["rev-parse", "--short", "HEAD"]) ?? "?"
        return "tinker dev — \(branch) @ \(sha)"
    }

    // MARK: - Device tab feed (tinker)

    private func wireDeviceModel() {
        deviceModel.version = Self.identityString()
        deviceModel.onFlash = { [weak self] in self?.flashEP() }
        deviceModel.onRestore = { [weak self] in self?.restoreStock() }
        deviceModel.onUpgradeFirmware = { [weak self] in self?.upgradeFirmware() }
        deviceModel.onSelectInput = { [weak self] uid in
            guard let self else { return }
            PinnedInput.uid = uid
            self.log.info("input device \(uid == nil ? "set to automatic" : "pinned: " + uid!, privacy: .public) (Settings)")
            self.coordinator.inputSelectionChanged()
            self.rebuildInputDeviceSubmenu()
        }
        deviceModel.onCopyDiagnostics = { [weak self] in self?.copyDiagnostics() }
        deviceModel.onSimulate = { [weak self] in self?.simulateSqueeze() }
        deviceModel.onOpenConfig = { [weak self] in self?.openConfigFile() }
        deviceModel.onOpenDefaults = { [weak self] in self?.openDefaultConfigFile() }
        deviceModel.onFixMic = { [weak self] in self?.fixMicrophonePermission() }
        deviceModel.onFixAccessibility = { [weak self] in self?.fixAccessibilityPermission() }
    }

    private func refreshDeviceModel() {
        deviceModel.statusText = dictationStatus ?? lastBackendState.menuDescription
        deviceModel.diskMounted = Flasher.isTingleiskMounted
        deviceModel.isFlashing = isFlashing
        deviceModel.flashStatus = flashStatus
        deviceModel.flashTitle = flashItem.title
        deviceModel.firmwareText = firmwareItem.title
        deviceModel.firmwareUpgradeAvailable = firmwareItem.isEnabled
        deviceModel.pinnedUID = PinnedInput.uid
        deviceModel.micGranted = permissions.mic == .granted
        deviceModel.accessibilityGranted = permissions.axTrusted
    }

    /// While non-nil, overrides the backend state on the status line
    /// ("Preparing speech model…", "Dictating…", "Inserted N words").
    private var dictationStatus: String?
    private var lastBackendState: BackendState = .idle

    /// True while the handle is physically squeezed (triggerDown..triggerUp).
    private var triggerHeld = false
    /// True while the post-dictation AI rewrite is in flight (blue dot).
    private var rewriteActive = false
    /// Non-nil while a Flash EP / Restore stock operation runs; overrides
    /// everything on the status line and shows the dimmed-grille/yellow icon.
    private var flashStatus: String?

    func setDictationStatus(_ text: String?) {
        dictationStatus = text
        refreshStatusLine()
        refreshIcon()
    }

    // MARK: - Routing readout (tinker)

    /// The route the current squeeze is driving; nil between squeezes.
    private var activeRoute: Route?
    private var waveformTimer: Timer?
    private var lastRoute: (route: Route, at: Date)?

    /// Called on squeeze (route) and release (nil). While a route is active
    /// the status item shows the live waveform plus "→ App".
    func setActiveRoute(_ route: Route?) {
        activeRoute = route
        waveformTimer?.invalidate()
        waveformTimer = nil
        if let route {
            lastRoute = (route, Date())
            let title = NSAttributedString(
                string: " → \(route.name)",
                attributes: [.font: NSFont.menuBarFont(ofSize: 0), .foregroundColor: NSColor.labelColor])
            statusItem.button?.attributedTitle = title
            statusItem.button?.imagePosition = .imageLeading
            if configStore.config.routing.showWaveform {
                let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
                    self?.refreshIcon()
                }
                timer.tolerance = 0.01
                RunLoop.main.add(timer, forMode: .common)
                waveformTimer = timer
            }
        } else {
            statusItem.button?.attributedTitle = NSAttributedString(string: "")
            statusItem.button?.imagePosition = .imageOnly
        }
        refreshIcon()
    }

    /// The menu closes before this runs, so the previously frontmost app
    /// is back in front: the squeeze routes exactly as a real one would.
    // MARK: - Updates (tinker)

    private func refreshUpdateItem() {
        autoUpdateItem.state = Updater.automaticChecksEnabled ? .on : .off
        updateItem.isEnabled = true
        switch updater.state {
        case .available(let release):
            updateItem.title = "Update to tinker \(release.version)…"
        case .checking:
            updateItem.title = "Checking for Updates…"
            updateItem.isEnabled = false
        case .downloading(let release):
            updateItem.title = "Downloading tinker \(release.version)…"
            updateItem.isEnabled = false
        case .idle, .upToDate, .failed:
            updateItem.title = "Check for Updates…"
        }
    }

    @objc private func checkForUpdates() {
        if case .available(let release) = updater.state {
            updater.offer(release)
        } else {
            updater.check(userInitiated: true)
        }
    }

    @objc private func toggleAutomaticUpdateChecks() {
        Updater.automaticChecksEnabled.toggle()
        refreshUpdateItem()
    }

    @objc private func resyncDictation() {
        onResyncDictation?()
    }

    @objc private func simulateSqueeze() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.onSimulatedEvent?(.triggerDown)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                self?.onSimulatedEvent?(.triggerUp)
            }
        }
    }

    private func refreshRouteItems() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let config = configStore.config
        let route = RouteResolver.resolve(
            frontmost: frontmost?.bundleIdentifier, frontmostName: frontmost?.localizedName,
            running: running, config: config)
        let appName = frontmost?.localizedName ?? "(no app)"
        let send = RouteResolver.sendChord(frontmost: frontmost?.bundleIdentifier, config: config)
        frontmostRouteItem.title = "Squeeze in \(appName): \(RouteResolver.describe(route)) · white button sends \(send.symbol)"
        let fallback = RouteResolver.fallback(running: running, config: config)
        if route.kind == .app {
            fallbackRouteItem.title = "Elsewhere: \(RouteResolver.describe(fallback))"
        } else if fallback.kind == .fallback {
            let next = RouteResolver.fallback(running: running.subtracting([fallback.bundleId ?? ""]), config: config)
            fallbackRouteItem.title = "If \(fallback.name) quits: \(RouteResolver.describe(next))"
        } else {
            let names = config.fallback.compactMap(\.name)
            fallbackRouteItem.title = names.isEmpty
                ? "Fallback: built-in dictation"
                : "Fallback: \(names.joined(separator: ", ")) not running → built-in dictation"
        }
        if let last = lastRoute {
            let ago = Int(Date().timeIntervalSince(last.at))
            let when = ago < 60 ? "\(ago)s ago" : ago < 3600 ? "\(ago / 60)m ago" : "\(ago / 3600)h ago"
            lastRouteItem.title = "Last squeeze: \(RouteResolver.describe(last.route)), \(when)"
            lastRouteItem.isHidden = false
        }
    }

    func setTriggerHeld(_ held: Bool) {
        triggerHeld = held
        refreshIcon()
    }

    func setRewriteActive(_ active: Bool) {
        rewriteActive = active
        refreshIcon()
    }

    /// Progress goes to the floating card; here we only track busy state
    /// (drives the yellow icon and greys the disk items).
    func setFlashStatus(_ text: String?) {
        flashStatus = text
        refreshIcon()
        updateTingleiskItems()
        refreshDeviceModel()
    }

    private func setFirmwareStatus(_ text: String?) {
        setFlashStatus(text)
    }

    var isFlashing: Bool { flashStatus != nil }

    private func refreshStatusLine() {
        var title = dictationStatus ?? lastBackendState.menuDescription
        if dictationStatus == nil, coordinator.weakSignal {
            title += " — weak signal, raise ting volume knob"
        }
        statusLineItem.title = title
        refreshDeviceModel()
    }

    private func refreshIcon() {
        let attention = !permissions.allGranted
        if flashStatus != nil {
            statusItem.button?.image = MenuBarIcon.image(
                dictating: false, dot: .busy, dimmed: true, needsAttention: attention)
            return
        }
        // Red/filled tracks the PHYSICAL squeeze only — status text like
        // "Inserted N words" lingers for a few seconds and must not read
        // as active dictation.
        let dictating = triggerHeld
        let dot: MenuBarIcon.Dot
        if dictating {
            dot = .active
        } else if rewriteActive {
            // The AI cleanup pass between release and the applied edit —
            // squeezing again takes priority (red wins above).
            dot = .polishing
        } else {
            switch lastBackendState {
            case .connectedSerial, .tingDetected:
                dot = .present
            // Pinned but no live heartbeat: LISTENING is not PRESENT —
            // green here once meant "asleep ting shown as ready".
            case .searching, .tingStale, .listeningAudio:
                dot = .searching
            case .idle, .noInputDevice:
                dot = .none
            }
        }
        if dictating, activeRoute != nil, configStore.config.routing.showWaveform {
            statusItem.button?.image = MenuBarIcon.waveform(
                levels: LevelMeter.shared.snapshot(), dot: dot, needsAttention: attention)
            return
        }
        statusItem.button?.image = MenuBarIcon.image(
            dictating: dictating, dot: dot, needsAttention: attention)
    }

    private func subscribeToCoordinator() {
        coordinator.onStateChange = { [weak self] state in
            guard let self else { return }
            self.lastBackendState = state
            self.refreshStatusLine()
            self.refreshIcon()
            if state != .connectedSerial {
                self.batteryItem.isHidden = true
                self.deviceModel.batteryText = nil
            }
        }
        coordinator.onBattery = { [weak self] volts in
            guard let self else { return }
            if let volts {
                self.batteryItem.title = String(
                    format: "ting battery: %.2f V (~%d%%)",
                    volts, BatteryEstimate.percent(packVolts: volts)
                )
                self.batteryItem.isHidden = false
                self.deviceModel.batteryText = String(format: "%.2f V (~%d%%)", volts, BatteryEstimate.percent(packVolts: volts))
            } else {
                self.batteryItem.isHidden = true
                self.deviceModel.batteryText = nil
            }
        }
    }

    // MARK: - Input device selection

    /// Rebuild the "Input device" submenu: "Automatic (beacon detection)" is
    /// the default; specific devices are a manual override that pins the UID
    /// in config. Only eligible line-in candidates are listed (see
    /// InputDeviceSelector).
    private func rebuildInputDeviceSubmenu() {
        let submenu = inputDeviceItem.submenu ?? NSMenu()
        submenu.removeAllItems()
        submenu.autoenablesItems = false

        let configuredUID = PinnedInput.uid

        let autoItem = NSMenuItem(
            title: "Automatic (beacon detection)",
            action: #selector(selectAutomaticInput),
            keyEquivalent: ""
        )
        autoItem.target = self
        autoItem.state = configuredUID == nil ? .on : .off
        submenu.addItem(autoItem)
        submenu.addItem(.separator())

        let candidates = InputDeviceSelector.candidates(from: AudioDeviceCatalog.systemInputDevices())
        if candidates.isEmpty {
            let empty = NSMenuItem(title: "No line-in devices found", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for device in candidates {
                let item = NSMenuItem(title: device.name, action: #selector(selectInputDevice(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = device.uid
                item.state = device.uid == configuredUID ? .on : .off
                submenu.addItem(item)
            }
        }
        inputDeviceItem.submenu = submenu
        deviceModel.inputDevices = candidates.map { ($0.name, $0.uid) }
        deviceModel.pinnedUID = configuredUID
    }

    @objc private func selectAutomaticInput() {
        log.info("input device set to automatic (beacon detection)")
        // null UID = automatic; the config observer resets the scan.
        PinnedInput.uid = nil
        coordinator.inputSelectionChanged()
        rebuildInputDeviceSubmenu()
    }

    @objc private func selectInputDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        log.info("input device pinned: \(sender.title, privacy: .public) (\(uid, privacy: .public))")
        // Persist; the config observer restarts the audio backend live.
        PinnedInput.uid = uid
        coordinator.inputSelectionChanged()
        rebuildInputDeviceSubmenu()
    }

    // MARK: - Permission visibility

    private func updatePermissionItems() {
        permissions.refresh()
        switch permissions.mic {
        case .granted:
            micPermissionItem.isHidden = true
        case .undetermined:
            micPermissionItem.isHidden = false
            micPermissionItem.title = "⚠️ Grant microphone access…"
        case .denied:
            micPermissionItem.isHidden = false
            micPermissionItem.title = "⚠️ Microphone denied — open Settings…"
        }
        axPermissionItem.isHidden = permissions.axTrusted
        // The repair path (tccutil reset) only makes sense for the bundled
        // app: the dev binary's accessibility grant belongs to the terminal.
        axRepairItem.isHidden = permissions.axTrusted
            || Bundle.main.bundleIdentifier != AppIdentity.bundleID
        refreshDeviceModel()
    }

    @objc private func fixMicrophonePermission() {
        permissions.fixMicrophone()
    }

    @objc private func fixAccessibilityPermission() {
        permissions.fixAccessibility()
    }

    @objc private func repairAccessibilityPermission() {
        axRepairItem.isEnabled = false
        permissions.repairAccessibility { [weak self] in
            self?.axRepairItem.isEnabled = true
            self?.updatePermissionItems()
        }
    }

    // MARK: - TINGDISK

    private func observeVolumeMounts() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(
            self,
            selector: #selector(volumesDidChange),
            name: NSWorkspace.didMountNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(volumesDidChange),
            name: NSWorkspace.didUnmountNotification,
            object: nil
        )
    }

    @objc private func volumesDidChange(_ notification: Notification) {
        updateTingleiskItems()
    }

    private func updateTingleiskItems() {
        let available = Flasher.isTingleiskMounted && !isFlashing
        flashItem.isEnabled = available
        restoreItem.isEnabled = available
        adoptFlashedTingIfNeeded()
        // Firmware: only meaningful with the ting docked (the flow needs
        // USB for the TING BOOT disk), and the source of truth for the
        // version is what tingle last flashed (the device doesn't report
        // its running version over USB).
        let docked = lastBackendState == .connectedSerial || Flasher.isTingleiskMounted
        if !isFlashing, docked {
            let flashed = Prefs.lastFlashedFirmware(serial: FirmwareUpgrader.dockedSerial())
            if flashed == FirmwareUpgrader.version {
                firmwareItem.title = "ting firmware \(FirmwareUpgrader.version) (latest)"
                firmwareItem.isEnabled = false
            } else {
                firmwareItem.title = "Upgrade ting firmware to \(FirmwareUpgrader.version)…"
                firmwareItem.isEnabled = true
            }
        } else {
            firmwareItem.isEnabled = false
        }
        refreshDeviceModel()
    }

    /// tinker: a ting set up on another Mac carries a marker on its disk.
    /// Trust it — record the firmware for this serial so the menu reads
    /// "(latest)" and Flash EP skips the firmware ritual — instead of
    /// treating the mic as brand new on every computer it visits.
    private func adoptFlashedTingIfNeeded() {
        guard Flasher.isTingleiskMounted, !isFlashing else {
            flashItem.title = "Flash EP…"
            return
        }
        let serial = FirmwareUpgrader.dockedSerial()
        let known = Prefs.lastFlashedFirmware(serial: serial)
        switch Flasher.adoptionOnDisk(currentFirmware: FirmwareUpgrader.version) {
        case .current(let firmware):
            flashItem.title = "Flash EP… (already set up)"
            if known != firmware {
                Prefs.setLastFlashedFirmware(firmware, serial: serial)
                log.info("adopted a ting flashed elsewhere: firmware \(firmware, privacy: .public), payload current")
            }
        case .payloadOutdated(let firmware):
            flashItem.title = "Flash EP… (update event engine)"
            if known != firmware {
                Prefs.setLastFlashedFirmware(firmware, serial: serial)
                log.info("adopted a ting flashed elsewhere: firmware \(firmware, privacy: .public), payload differs")
            }
        case .firmwareOutdated, .unknown:
            flashItem.title = "Flash EP…"
        }
    }

    @objc private func flashEP() {
        // A ting on unknown/old firmware corrupts its own chirp words over
        // the audio path (the stock engine plays slot samples on squeeze/
        // buttons; fw 1.0.8 fixes it — root-caused 2026-08-05). Flashing a
        // payload onto unknown firmware produces a device that half-works,
        // so route first-time devices through the full setup: firmware
        // ritual, then the payload flash rides on the end of that flow.
        if Prefs.lastFlashedFirmware(serial: FirmwareUpgrader.dockedSerial()) != FirmwareUpgrader.version {
            startFirmwareUpgrade(newDevice: true)
            return
        }
        runFlasherOperation(.flash(frequencies: configStore.config.toneFrequencies), title: "Flash EP")
    }

    @objc private func restoreStock() {
        runFlasherOperation(.restore, title: "Restore stock")
    }

    /// The bootloader ritual card; closed automatically once the TING
    /// BOOT disk shows up (or the flow ends).
    private var firmwareInstructions: FloatingAlert?

    private var firmwareFlowRunning = false

    @objc private func upgradeFirmware() {
        startFirmwareUpgrade(newDevice: false)
    }

    /// `newDevice` = routed here by Flash EP because tingle has never
    /// flashed \(FirmwareUpgrader.version) onto this ting. The ritual card
    /// says so in its title rather than stacking a second popup on top of
    /// it — one card, one instruction set.
    private func startFirmwareUpgrade(newDevice: Bool) {
        // One flow at a time: a re-click while a previous attempt is still
        // waiting for the boot disk raced two flows — the stale one's
        // "failed" popup landed next to the new one's "succeeded"
        // (2026-08-05).
        guard !firmwareFlowRunning else { return }
        firmwareFlowRunning = true
        // Same live-status plumbing as Flash EP, but the operation also
        // spans the guided bootloader dance and firmware write. A one-line
        // menu ticker can't teach a four-step ritual, so a floating card
        // carries the steps until the boot disk appears.
        firmwareInstructions?.close()
        firmwareInstructions = FloatingAlert.show(
            title: newDevice ? "Set up your ting" : "Prepare your ting",
            text: """
            Connect USB and remove the lower lid.

            Squeeze and hold the handle. Keep holding until setup tells you to release it.

            While holding, rapidly double-click the small button above the USB port, like a mouse double-click.

            Setup continues automatically when the TING BOOT disk appears. Two slow presses will only power-cycle the device.
            """, showsOK: false)
        setFirmwareStatus("Firmware upgrade: starting…")
        FirmwareUpgrader.upgrade(
            frequencies: configStore.config.toneFrequencies
        ) { [weak self] step in
            self?.setFirmwareStatus(step)
            self?.log.info("Firmware upgrade: \(step, privacy: .public)")
            if step.hasPrefix("Writing firmware") {
                // Bootloader found: the ritual is over, swap the card for
                // live progress.
                self?.firmwareInstructions?.close()
                self?.firmwareInstructions = nil
                self?.flashProgress?.close()
                self?.flashProgress = FloatingAlert.show(
                    title: "Upgrading firmware",
                    text: FirmwareUpgrader.progressText(step: step), showsOK: false)
            } else {
                self?.flashProgress?.update(text: FirmwareUpgrader.progressText(step: step))
            }
        } completion: { [weak self] result in
            guard let self else { return }
            self.firmwareFlowRunning = false
            self.firmwareInstructions?.close()
            self.firmwareInstructions = nil
            self.flashProgress?.close()
            self.flashProgress = nil
            self.statusItem.menu?.cancelTracking()
            self.setFirmwareStatus(nil)
            self.updateTingleiskItems()
            switch result {
            case .success(let message):
                FloatingAlert.show(
                    title: "Firmware upgrade complete",
                    text: message
                        + "\n\nNow power-cycle the ting: press the small button above "
                        + "the USB-C port, then push the handle to start it.")
            case .failure(let error):
                self.log.error("Firmware upgrade failed: \(String(describing: error))")
                self.presentError("Firmware upgrade failed", error)
            }
        }
    }

    /// Disk work runs on a background queue. The menu auto-closes the
    /// moment the item is clicked, so progress streams into a floating
    /// card (plus the log); the menu item just greys out.
    private var flashProgress: FloatingAlert?

    private func runFlasherOperation(_ operation: Flasher.Operation, title: String) {
        setFlashStatus("\(title): starting…")
        flashProgress?.close()
        flashProgress = FloatingAlert.show(title: title, text: "Starting…", showsOK: false)
        Flasher.run(operation) { [weak self] step in
            self?.setFlashStatus(step)
            self?.flashProgress?.update(text: step)
            self?.log.info("\(title, privacy: .public): \(step, privacy: .public)")
        } completion: { [weak self] result in
            guard let self else { return }
            self.flashProgress?.close()
            self.flashProgress = nil
            self.statusItem.menu?.cancelTracking()
            self.setFlashStatus(nil)
            self.updateTingleiskItems()
            switch result {
            case .success(let message):
                FloatingAlert.show(
                    title: "\(title) complete",
                    text: message
                        + "\n\nNow power-cycle the ting: press the small button above "
                        + "the USB-C port, then push the handle to start it.")
            case .failure(let error):
                self.log.error("\(title, privacy: .public) failed: \(String(describing: error))")
                self.presentError("\(title) failed", error)
            }
        }
    }

    private func presentError(_ title: String, _ error: Error) {
        FloatingAlert.show(title: title, text: error.localizedDescription)
    }

    @objc func openSetup() {
        setupWindow.show(permissions: permissions) { [weak self] in
            guard let self else { return }
            self.updateTingleiskItems()
            guard self.flashItem.isEnabled else {
                FloatingAlert.show(title: "Connect your ting", text: "Connect your ting with USB and wait for it to appear before starting setup. If an update is already running, wait for it to finish.")
                return
            }
            self.flashEP()
        }
    }

    // MARK: - Config file

    @objc private func openSettings() {
        settingsWindow.show()
    }

    @objc private func openConfigFile() {
        NSWorkspace.shared.open(ConfigStore.configURL)
    }

    @objc private func openDefaultConfigFile() {
        NSWorkspace.shared.open(ConfigStore.defaultConfigURL)
    }

    @objc private func copyDiagnostics() {
        setDictationStatus("Gathering diagnostics…")
        let snapshot = Diagnostics.Snapshot(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            buildMode: Bundle.main.bundleIdentifier == nil ? "dev binary" : "installed app",
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            backendState: lastBackendState.menuDescription,
            weakSignal: coordinator.weakSignal,
            micGranted: permissions.mic == .granted,
            accessibilityGranted: permissions.axTrusted,
            rewriteModelAvailable: FoundationRewriteModel().isAvailable,
            pinnedInputUID: PinnedInput.uid,
            lastBeaconLevelDB: coordinator.lastKnownBeaconLevelDB,
            micMode: Diagnostics.currentMicMode(),
            inputDevices: AudioDeviceCatalog.systemInputDevices().map(\.name),
            transitions: coordinator.recentTransitions,
            configText: (try? String(contentsOf: ConfigStore.configURL, encoding: .utf8)) ?? "(unreadable)")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let log = Diagnostics.recentPersistedLog()
            let report = Diagnostics.report(snapshot, recentLog: log)
            DispatchQueue.main.async {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(report, forType: .string)
                self?.setDictationStatus("Diagnostics copied to clipboard")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    self?.setDictationStatus(nil)
                }
            }
        }
    }

    // MARK: - Launch at Login

    private func updateLaunchAtLoginState() {
        launchAtLoginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    /// A menu bar utility that isn't running is doing nothing: the
    /// installed app defaults launch-at-login ON at first launch (macOS
    /// posts its own "added as login item" notice). One-shot — after this,
    /// only the user's menu toggle changes it. Never for the dev binary
    /// (SMAppService needs a bundled .app).
    private func registerLaunchAtLoginOnFirstRun() {
        guard Bundle.main.bundleIdentifier == AppIdentity.bundleID,
              !Prefs.suite.bool(forKey: "launchAtLoginConfigured") else { return }
        Prefs.suite.set(true, forKey: "launchAtLoginConfigured")
        do {
            try SMAppService.mainApp.register()
            log.info("launch at login enabled by default on first run")
        } catch {
            log.error("first-run SMAppService register failed: \(String(describing: error))")
        }
        updateLaunchAtLoginState()
    }

    @objc private func toggleLaunchAtLogin() {
        // SMAppService needs a bundled .app; running as a bare SwiftPM binary
        // during development this will throw — surface it gracefully.
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
                log.info("launch at login disabled")
            } else {
                try service.register()
                log.info("launch at login enabled")
            }
        } catch {
            log.error("SMAppService register/unregister failed: \(String(describing: error))")
            FloatingAlert.show(
                title: "Launch at Login unavailable",
                text: "Launch at Login requires tingle to run as a bundled .app "
                    + "(it is currently running as a bare development binary).\n\n\(error.localizedDescription)")
        }
        updateLaunchAtLoginState()
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}
