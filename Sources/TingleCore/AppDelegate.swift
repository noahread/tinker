import AppKit
import os

/// Public entry point: the executable target is a one-liner calling this.
public enum TingleApp {
    /// Held for the process lifetime; the advisory lock it carries enforces
    /// the single-instance rule.
    private static var lockFD: Int32 = -1

    /// Only one tingle may run at a time (dev binary OR installed .app):
    /// two instances would double-type dictation and fight over the serial
    /// port. LaunchServices only dedupes Finder/`open` launches, so a
    /// directly-exec'd dev binary needs its own guard: an advisory flock on
    /// a well-known path, held for the process lifetime.
    private static func exitIfAlreadyRunning() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tingle", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("tingle.lock").path
        lockFD = open(path, O_CREAT | O_RDWR, 0o644)
        guard lockFD >= 0 else { return }  // can't lock -> don't block launch
        if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
            Logger(subsystem: Log.subsystem, category: "app")
                .error("another tingle instance holds \(path, privacy: .public); exiting")
            exit(0)
        }
    }

    public static func main() {
        // Bundle self-test (used by CI on the assembled .app): verify the
        // device payload is loadable from this build's real resource layout,
        // print its size, and exit — regression guard for the Flash EP
        // crash where a CI-built app couldn't find its resource bundle.
        if ProcessInfo.processInfo.environment["TINGLE_PAYLOAD_CHECK"] != nil {
            do {
                let payload = try Flasher.devicePayload()
                print("payload ok: \(payload.count) bytes")
                exit(0)
            } catch {
                print("payload missing: \(error)")
                exit(1)
            }
        }
        // Updater self-test: what GitHub offers this build, and (=download)
        // whether the latest release downloads and verifies. Installs nothing.
        if let mode = ProcessInfo.processInfo.environment["TINGLE_UPDATE_CHECK"] {
            exit(Updater().selfTest(download: mode == "download"))
        }
        exitIfAlreadyRunning()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}


enum Log {
    /// Kept as upstream's subsystem on purpose: it is only a log filter and
    /// changing it would touch every `log stream` predicate in the docs.
    static let subsystem = "com.tutorintelligence.tingle"
}

/// tinker's own identity (distinct from upstream tingle so macOS keeps
/// separate TCC rows and preferences for the two apps).
public enum AppIdentity {
    public static let bundleID = "com.noahread.tinker"
    public static let displayName = "tinker"
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var configStore: ConfigStore!
    private var actionRunner: ActionRunner!
    private var coordinator: DetectionCoordinator!
    private var dictation: DictationController!
    private var statusItemController: StatusItemController!
    private let userInputMonitor = UserInputMonitor()
    private var permissions: PermissionsMonitor!
    /// tinker: the route the current squeeze drives (see RouteResolver).
    private var routeSession = RouteSession()
    private let inputSwitcher = DefaultInputSwitcher()
    /// SendGate inputs: when a fallback transcriber was last released and
    /// when another process last typed.
    private var lastFallbackClosedAt: Date?
    private var lastExternalKeyAt: Date?
    private var pendingSend: Timer?
    /// Toggle routes: whether the app is really recording (ToggleGuard).
    private var toggleGuard = ToggleGuard()
    /// The opening action, while it waits out the input-switch delay.
    private var pendingDown: DispatchWorkItem?
    private var pendingDownWouldPost = false
    /// Whether / when this squeeze's opening action was actually sent.
    private var downPosted = false
    private var downPostedAt: Date?
    /// A release waiting for the app to finish starting (ToggleGuard.wait).
    private var pendingRelease: Timer?
    private var squeezeEpoch = SqueezeEpoch()

    private let log = Logger(subsystem: Log.subsystem, category: "app")

    func applicationDidFinishLaunching(_ notification: Notification) {
        configStore = ConfigStore()
        actionRunner = ActionRunner()
        coordinator = DetectionCoordinator(configStore: configStore)
        dictation = DictationController(
            configStore: configStore,
            coordinator: coordinator,
            actionRunner: actionRunner
        )

        wireTriggerHints(to: coordinator)
        coordinator.onEvent = { [weak self] event in
            guard let self else { return }
            self.handle(event: event)
        }

        // Wire the menu before starting so the initial state change is observed.
        permissions = PermissionsMonitor()
        statusItemController = StatusItemController(
            configStore: configStore, coordinator: coordinator, permissions: permissions)
        statusItemController.onSimulatedEvent = { [weak self] event in self?.handle(event: event) }
        statusItemController.onResyncDictation = { [weak self] in self?.resyncDictation() }
        userInputMonitor.onUserInput = { [weak self] in
            self?.dictation.contentMoved()
        }
        userInputMonitor.onExternalKeyDown = { [weak self] in
            self?.lastExternalKeyAt = Date()
        }
        userInputMonitor.start()
        dictation.onRewriteActive = { [weak self] active in
            self?.statusItemController?.setRewriteActive(active)
        }
        dictation.onStatusChange = { [weak self] text in
            self?.statusItemController?.setDictationStatus(text)
        }
        coordinator.start()
        permissions.startMonitoring()
        // Surface any missing permission NOW, with the system dialogs that
        // deep-link to the right pane — never let the user discover it as a
        // squeeze that types nothing.
        if !Prefs.suite.bool(forKey: "hasSeenSetup") {
            statusItemController.openSetup()
            Prefs.suite.set(true, forKey: "hasSeenSetup")
        } else {
            permissions.promptForMissing()
        }

        log.info("tingle started (config at \(ConfigStore.configURL.path, privacy: .public))")
    }

    /// Owns the belief about the handle: edges update it, state-bearing
    /// beacons reconcile it (synthesizing edges lost to decode errors or
    /// backend handovers such as USB plug/unplug). Semantics: piggyback
    /// the device's TRUE state; edges give responsiveness, beacons give
    /// eventual correctness within one heartbeat.
    private var reconciler = TriggerReconciler()
    /// Chatter filter: the trigger switch bounces (rapid down/up within a
    /// tick or two). A reversing edge within this window is mechanical
    /// noise, not a real press/release, and is dropped. Real squeezes last
    /// far longer than switch bounce.
    private var lastTriggerEdgeAt = Date.distantPast
    private let triggerChatterWindow: TimeInterval = 0.09

    func wireTriggerHints(to coordinator: DetectionCoordinator) {
        coordinator.onTriggerHint = { [weak self] held in
            guard let self else { return }
            switch self.reconciler.reconcile(beaconSaysHeld: held) {
            case .none:
                break
            case .synthesizeUp:
                self.log.warning("beacon says released but belief is held — synthesizing missed triggerUp")
                self.handle(event: .triggerUp)
            case .synthesizeDown:
                self.log.warning("beacon says held but belief is released — synthesizing missed triggerDown")
                self.handle(event: .triggerDown)
            }
        }
    }

    private func handle(event: TingEvent) {
        // Any real user gesture invalidates a pending dictation rewrite —
        // especially white (send): text that may already be submitted
        // must never be edited afterward.
        switch event {
        case .beacon, .beaconHeld, .beaconSensed: break
        default: dictation.cancelPendingRewrite()
        }
        log.info("event: \(event.logDescription, privacy: .public)")

        if event == .triggerDown || event == .triggerUp {
            let now = Date()
            let down = event == .triggerDown
            let decision = TriggerRouting.decide(
                down: down, held: reconciler.held,
                msSinceLastEdge: now.timeIntervalSince(lastTriggerEdgeAt) * 1000,
                chatterMs: triggerChatterWindow * 1000
            )
            if decision.dropAsChatter {
                log.info("trigger chatter dropped (\(event.logDescription, privacy: .public))")
                return
            }
            _ = reconciler.apply(edgeDown: down)   // keep belief in sync for beacon healing
            lastTriggerEdgeAt = now

            // Lifecycle first, UNCONDITIONALLY: a release must always stop
            // dictation (both idempotent) so a session can never wedge past
            // the trigger being let go.
            if decision.releaseHeldKeys { actionRunner.releaseHeldKeys() }
            if decision.stopDictation { dictation.stopDictation() }
            if let held = decision.setHeld { statusItemController.setTriggerHeld(held) }

            if !down {
                // Close whatever route the squeeze opened — gated by the
                // session, not by fireMappedAction, so a desynced release
                // still sends the closing toggle exactly once.
                closeRoute()
                return
            }

            // Only a genuine press opens a route (dedup: a repeated edge
            // must never re-open a toggle).
            guard decision.fireMappedAction else { return }
            openRoute()
            return
        }

        guard let action = configStore.config.action(for: event) else {
            log.info("no action mapped for \(event.mappingKey ?? "unmappable event", privacy: .public)")
            return
        }

        // dictate only starts on triggerDown (handled above); ignore elsewhere.
        if action == .dictate {
            if event != .triggerDown {
                log.warning("\"dictate\" is only valid on the triggerDown mapping; ignoring on \(event.mappingKey ?? "?", privacy: .public)")
            }
            return
        }

        if action == .eraseDictation {
            dictation.eraseLastSession()
            return
        }

        if action == .send {
            performSend()
            return
        }

        if action == .resyncDictation {
            resyncDictation()
            return
        }

        // A typing action while dictation is live changes the text field
        // under the typer; freeze what's on screen first so corrections
        // can't backspace over it (the overwrite bug).
        switch action {
        case .keystroke, .keyHold:
            dictation.contentMoved()
        default:
            break
        }

        actionRunner.run(action)
    }

    // MARK: - Routing (tinker)

    private func runningBundleIDs() -> Set<String> {
        Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    /// Squeeze: pick the route for the frontmost app and fire its down action.
    private func openRoute() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        let route = RouteResolver.resolve(
            frontmost: frontmost?.bundleIdentifier, frontmostName: frontmost?.localizedName,
            running: runningBundleIDs(), config: configStore.config)
        guard let down = routeSession.press(route) else {
            log.warning("route already active; ignoring duplicate press")
            return
        }
        log.info("route: \(route.name, privacy: .public) (\(String(describing: route.kind), privacy: .public)) → \(route.summary, privacy: .public)")
        // A new squeeze supersedes a release still waiting on the app,
        // and voids a withheld closing press from the one before.
        squeezeEpoch.advance()
        pendingRelease?.invalidate()
        pendingRelease = nil
        pendingDown?.cancel()
        pendingDown = nil
        downPosted = false
        downPostedAt = nil
        statusItemController.setActiveRoute(route)
        LevelMeter.shared.arm()

        if route.usesBuiltinDictation {
            dictation.startDictation()
            return
        }

        guard actionRunner.ensureAccessibility() else {
            statusItemController.setDictationStatus("⚠️ Accessibility needed — open the tinker menu")
            return
        }
        // External app: no engine runs in serial mode, so hold one for the
        // meter (never on main — WarmCapture syncs onto the engine queue).
        let startMeter = { [self] in
            guard coordinator.runningAudioBackend == nil,
                  let uid = InputDeviceSelector.resolvedCaptureUID() else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                _ = WarmCapture.shared.holdForMetering(uid: uid)
            }
        }
        // Toggle apps: never press the chord when the app is already
        // recording — that is the reversed state, and pressing would stop
        // it for the whole hold.
        var postDown = true
        if let id = route.toggleBundleID {
            let recording = AppRecordingProbe.isRecording(bundleID: id)
            if toggleGuard.press(bundle: id, recording: recording) == .skipAlreadyRecording {
                log.warning("\(route.name, privacy: .public) is already recording; not toggling it (back in step on release)")
                postDown = false
            }
        }
        let fire = { [self] in
            pendingDown = nil
            guard postDown else { return }
            switch down {
            case .keystroke, .keyHold: dictation.contentMoved()
            default: break
            }
            actionRunner.run(down)
            downPosted = true
            downPostedAt = Date()
        }
        if configStore.config.routing.switchDefaultInput, let uid = InputDeviceSelector.resolvedCaptureUID() {
            inputSwitcher.engage(uid: uid)
            // Let CoreAudio finish publishing the new default before the
            // app opens its recorder: Codex's dictation silently aborts
            // when the input device changes under a recorder it opened
            // 50 ms after the switch, while 300 ms is reliable. The meter
            // engine waits longer still, since the switch posts a
            // configuration change that would discard it.
            let item = DispatchWorkItem(block: fire)
            pendingDown = item
            pendingDownWouldPost = postDown
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: startMeter)
        } else {
            fire()
            startMeter()
        }
    }

    /// White button: submit with the frontmost app's send chord, after any
    /// late-arriving transcript has landed (see SendGate).
    private func performSend() {
        pendingSend?.invalidate()
        let frontmost = NSWorkspace.shared.frontmostApplication
        let chord = RouteResolver.sendChord(frontmost: frontmost?.bundleIdentifier, config: configStore.config)
        let pressedAt = Date()
        let settle = configStore.config.routing.sendSettleSeconds
        let appName = frontmost?.localizedName ?? "?"
        let attempt: (Timer?) -> Void = { [weak self] timer in
            guard let self else { timer?.invalidate(); return }
            let decision = SendGate.decide(
                now: Date(), fallbackClosedAt: self.lastFallbackClosedAt,
                lastExternalKeyAt: self.lastExternalKeyAt, sendPressedAt: pressedAt,
                settleSeconds: settle)
            guard decision == .fire else { return }
            timer?.invalidate()
            self.pendingSend = nil
            let waited = Date().timeIntervalSince(pressedAt)
            self.log.info("send: \(chord.symbol, privacy: .public) → \(appName, privacy: .public)\(waited > 0.2 ? String(format: " (after %.1fs settle)", waited) : "", privacy: .public)")
            self.dictation.contentMoved()
            self.actionRunner.run(chord.keystroke)
        }
        attempt(nil)
        guard pendingSend == nil, SendGate.decide(
            now: Date(), fallbackClosedAt: lastFallbackClosedAt, lastExternalKeyAt: lastExternalKeyAt,
            sendPressedAt: pressedAt, settleSeconds: settle) == .wait else { return }
        statusItemController.setDictationStatus("Waiting for the transcript before sending…")
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] t in
            attempt(t)
            if self?.pendingSend == nil { self?.statusItemController.setDictationStatus(nil) }
        }
        pendingSend = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Release: fire the remembered route's up action (once) and tidy up.
    private func closeRoute() {
        let route = routeSession.active
        let up = routeSession.release(running: runningBundleIDs())
        if route?.kind == .fallback { lastFallbackClosedAt = Date() }
        statusItemController.setActiveRoute(nil)
        // Built-in dictation owns its status line ("Inserted N words");
        // only clear the accessibility warning an external route may have set.
        if route?.usesBuiltinDictation != true { statusItemController.setDictationStatus(nil) }
        LevelMeter.shared.disarm()
        WarmCapture.shared.releaseMetering()
        inputSwitcher.restore()
        guard let route else { return }
        // Released inside the input-switch delay, before the opening
        // action went out: cancel it and send nothing. Letting both run
        // posted them in REVERSE order (close, then open 0.3 s later) —
        // a held key stuck down, or a toggle pair an app could half-drop.
        if let pending = pendingDown {
            pending.cancel()
            pendingDown = nil
            if pendingDownWouldPost {
                log.info("route \(route.name, privacy: .public): released before the press was sent; skipping both")
                return
            }
        }
        guard let up else {
            if route.up != nil {
                log.info("route \(route.name, privacy: .public): app gone; skipping up action")
            }
            return
        }
        guard let id = route.toggleBundleID else {
            fireUp(up, route: route)
            return
        }
        settleToggleRelease(route: route, bundle: id, up: up)
    }

    /// Post a route's closing action, in the app it was opened in.
    private func fireUp(_ up: TingAction, route: Route) {
        let fire = { [self] in
            if case .keystroke = up { dictation.contentMoved() }
            actionRunner.run(up)
        }
        // A toggle must close in the app it opened in: if focus moved
        // mid-hold, bring that app back first.
        if route.kind == .app, let id = route.bundleId,
           NSWorkspace.shared.frontmostApplication?.bundleIdentifier != id,
           let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
            log.info("route \(route.name, privacy: .public): re-activating before closing toggle")
            app.activate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: fire)
        } else {
            fire()
        }
    }

    /// Close a toggle route by what the app is actually doing: press the
    /// chord only if the app is recording, so the pair can never end up
    /// reversed. Waits out a slow start instead of guessing.
    private func settleToggleRelease(route: Route, bundle: String, up: TingAction) {
        let posted = downPosted
        let postedAt = downPostedAt
        let decide: () -> ToggleGuard.Release = { [self] in
            toggleGuard.release(
                bundle: bundle, recording: AppRecordingProbe.isRecording(bundleID: bundle),
                downPosted: posted, sinceDownPosted: postedAt.map { Date().timeIntervalSince($0) })
        }
        let act: (ToggleGuard.Release) -> Bool = { [self] decision in
            switch decision {
            case .wait:
                return false
            case .post:
                fireUp(up, route: route)
                verifyStopped(route: route, bundle: bundle)
                return true
            case .skipNotRecording:
                log.warning("\(route.name, privacy: .public) is not recording; not toggling it (the opening press did not take)")
                if posted { closeLateStart(route: route, bundle: bundle, up: up) }
                return true
            }
        }
        if act(decide()) { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if act(decide()) {
                t.invalidate()
                if self.pendingRelease === t { self.pendingRelease = nil }
            }
        }
        pendingRelease = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The closing press was withheld because the app had not started
    /// recording. If it turns out to have started late, tinker still owes
    /// it that press: the handle is up and the app is recording because of
    /// this squeeze, so closing it is not a guess.
    private func closeLateStart(route: Route, bundle: String, up: TingAction) {
        let epoch = squeezeEpoch.current
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self else { return }
            let recording = AppRecordingProbe.isRecording(bundleID: bundle)
            // A newer squeeze or a reset owns the app's state now.
            guard self.squeezeEpoch.owesLateClose(
                scheduledIn: epoch, sessionActive: self.routeSession.active != nil,
                recording: recording) else { return }
            self.toggleGuard.observe(bundle: bundle, recording: recording)
            self.log.warning("\(route.name, privacy: .public) started recording late; sending the withheld closing press")
            self.fireUp(up, route: route)
        }
    }

    /// A few seconds after the closing chord the app should be idle. This
    /// only reports (and teaches the guard what idle looks like): pressing
    /// again on a guess could start a recording nobody asked for. The next
    /// squeeze, or Reset Dictation, puts it right.
    private func verifyStopped(route: Route, bundle: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self, self.routeSession.active == nil else { return }
            let recording = AppRecordingProbe.isRecording(bundleID: bundle)
            self.toggleGuard.observe(bundle: bundle, recording: recording)
            guard recording == true, self.toggleGuard.trusts(bundle) else { return }
            self.log.error("\(route.name, privacy: .public) is still recording 3 s after release; next squeeze or Reset Dictation resyncs")
            self.statusItemController.setDictationStatus("\(route.name) is still recording — press orange or squeeze once to reset")
        }
    }

    /// Orange button / "Reset Dictation": put things back in step by hand.
    /// Drops any held key and half-finished squeeze, then stops a toggle
    /// app that is recording with the handle up. When tinker cannot see
    /// the app's state it presses the toggle once, which is what a user
    /// clicking the app's own microphone button would do.
    private func resyncDictation() {
        squeezeEpoch.advance()
        pendingRelease?.invalidate()
        pendingRelease = nil
        pendingDown?.cancel()
        pendingDown = nil
        actionRunner.releaseHeldKeys()
        dictation.stopDictation()
        if routeSession.active != nil { _ = routeSession.release(running: runningBundleIDs()) }
        _ = reconciler.apply(edgeDown: false)
        statusItemController.setTriggerHeld(false)
        statusItemController.setActiveRoute(nil)
        LevelMeter.shared.disarm()
        WarmCapture.shared.releaseMetering()
        inputSwitcher.restore()

        let frontmost = NSWorkspace.shared.frontmostApplication
        let route = RouteResolver.resolve(
            frontmost: frontmost?.bundleIdentifier, frontmostName: frontmost?.localizedName,
            running: runningBundleIDs(), config: configStore.config)
        guard let bundle = route.toggleBundleID, let toggle = route.up else {
            log.info("reset: cleared tinker's state (\(route.name, privacy: .public) has no toggle to reset)")
            statusItemController.setDictationStatus(nil)
            return
        }
        guard actionRunner.ensureAccessibility() else { return }
        let recording = AppRecordingProbe.isRecording(bundleID: bundle)
        toggleGuard.observe(bundle: bundle, recording: recording)
        if recording == false, toggleGuard.trusts(bundle) {
            log.info("reset: \(route.name, privacy: .public) is idle; nothing to toggle")
        } else {
            log.info("reset: toggling \(route.name, privacy: .public) once (recording: \(recording.map { String($0) } ?? "unknown", privacy: .public))")
            fireUp(toggle, route: route)
        }
        statusItemController.setDictationStatus(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Never leave a keyHold key stuck down or the input device switched
        // when quitting.
        actionRunner?.releaseHeldKeys()
        inputSwitcher.restore()
        coordinator?.stop()
    }
}
