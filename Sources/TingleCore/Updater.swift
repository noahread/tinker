import AppKit
import CryptoKit
import os

/// Checks GitHub Releases for a newer tinker and installs it in place.
///
/// Trust model: the download comes from this repository's release page
/// over https and must match the SHA-256 the release workflow published
/// beside it; the unpacked bundle must be tinker (bundle id), the
/// advertised version, and carry a valid code signature. Releases are
/// ad-hoc signed unless the repository has Developer ID secrets, so the
/// signature proves the bundle is intact, not who built it — the same
/// trust as downloading the zip by hand.
final class Updater {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(String)
        case available(ReleaseInfo)
        case downloading(ReleaseInfo)
        case failed(String)
    }

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onChange?() } }
    }
    /// Main queue.
    var onChange: (() -> Void)?

    private let log = Logger(subsystem: Log.subsystem, category: "update")
    private let session: URLSession
    private var timer: Timer?
    private var progress: FloatingAlert?

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.httpAdditionalHeaders = [
            "User-Agent": "tinker-updater",
            "Accept": "application/vnd.github+json",
        ]
        session = URLSession(configuration: config)
    }

    /// Version of the running .app; nil for the bare dev binary.
    static var currentVersion: String? {
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return nil }
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    static var automaticChecksEnabled: Bool {
        get { Prefs.suite.object(forKey: "automaticUpdateChecks") as? Bool ?? true }
        set { Prefs.suite.set(newValue, forKey: "automaticUpdateChecks") }
    }

    private static var lastCheck: Date? {
        get { Prefs.suite.object(forKey: "lastUpdateCheck") as? Date }
        set { Prefs.suite.set(newValue, forKey: "lastUpdateCheck") }
    }

    /// Quiet daily check: once shortly after launch, then hourly ticks
    /// that only hit the network when a day has passed.
    func startAutomaticChecks() {
        guard Self.currentVersion != nil else { return }
        let tick = { [weak self] in
            guard let self, UpdateCheck.automaticCheckDue(
                now: Date(), lastCheck: Self.lastCheck, enabled: Self.automaticChecksEnabled) else { return }
            self.check(userInitiated: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: tick)
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { _ in tick() }
    }

    func check(userInitiated: Bool) {
        if case .checking = state { return }
        if case .downloading = state { return }
        state = .checking
        Self.lastCheck = Date()
        let task = session.dataTask(with: UpdateCheck.latestReleaseURL) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                let current = Self.currentVersion
                do {
                    if let error { throw error }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200, let data else {
                        throw UpdateError.message(status == 404
                            ? "No release has been published yet."
                            : "GitHub answered with status \(status).")
                    }
                    let release = try UpdateCheck.parseLatestRelease(data)
                    if UpdateCheck.isNewer(release, than: current) {
                        self.log.info("update available: \(release.version.description, privacy: .public) (running \(current ?? "dev", privacy: .public))")
                        self.state = .available(release)
                        if userInitiated { self.offer(release) }
                    } else {
                        self.log.info("up to date (running \(current ?? "dev", privacy: .public), latest \(release.version.description, privacy: .public))")
                        self.state = .upToDate(release.version.description)
                        if userInitiated {
                            FloatingAlert.show(
                                title: "tinker is up to date",
                                text: current.map { "You have tinker \($0). The latest release is \(release.version)." }
                                    ?? "This is a development build. The latest release is \(release.version).")
                        }
                    }
                } catch {
                    self.log.error("update check failed: \(error.localizedDescription, privacy: .public)")
                    self.state = .failed(error.localizedDescription)
                    if userInitiated {
                        FloatingAlert.show(title: "Could not check for updates", text: error.localizedDescription)
                    }
                }
            }
        }
        task.resume()
    }

    /// Ask before touching anything.
    func offer(_ release: ReleaseInfo) {
        let current = Self.currentVersion ?? "a development build"
        var text = "You have \(current). tinker \(release.version) is available."
        let blocker = Self.installBlocker()
        if let blocker {
            text += "\n\n\(blocker) Download it from the release page instead."
        } else {
            text += "\n\ntinker will download it, check it against the published checksum, replace itself and relaunch."
            text += "\n\nmacOS will probably ask for Microphone and Accessibility again afterwards. Releases are not yet signed with a Developer ID, so macOS treats each one as a new app."
        }
        var actions = [FloatingAlert.Action(title: "Release Notes") { NSWorkspace.shared.open(release.pageURL) }]
        if blocker == nil {
            actions.append(FloatingAlert.Action(title: "Install and Relaunch", closes: true) { [weak self] in
                self?.install(release)
            })
        }
        FloatingAlert.show(title: "Update tinker to \(release.version)?", text: text, actions: actions)
    }

    /// Headless self-test (TINGLE_UPDATE_CHECK=1, or =download to also
    /// fetch and verify the latest release without installing it). Prints
    /// what the updater sees and returns a process exit code.
    func selfTest(download: Bool) -> Int32 {
        let done = DispatchSemaphore(value: 0)
        var fetched: Result<Data, Error> = .failure(UpdateError.message("No answer."))
        session.dataTask(with: UpdateCheck.latestReleaseURL) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error { fetched = .failure(error) }
            else if status == 200, let data { fetched = .success(data) }
            else { fetched = .failure(UpdateError.message("GitHub answered with status \(status).")) }
            done.signal()
        }.resume()
        done.wait()
        do {
            let release = try UpdateCheck.parseLatestRelease(try fetched.get())
            let current = Self.currentVersion
            print("running: \(current ?? "dev build")")
            print("latest:  \(release.version) (\(release.zipURL.lastPathComponent))")
            print("newer:   \(UpdateCheck.isNewer(release, than: current))")
            print("install: \(Self.installBlocker() ?? "can replace itself")")
            guard download else { return 0 }
            let staged = try downloadAndVerify(release, replacing: Bundle.main.bundleURL)
            print("verified: checksum, bundle id, version and signature ok")
            try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
            return 0
        } catch {
            print("update check failed: \(error.localizedDescription)")
            return 1
        }
    }

    // MARK: - Install

    private enum UpdateError: LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let text) = self { return text }
            return nil
        }
    }

    private static func installBlocker() -> String? {
        let path = Bundle.main.bundlePath
        let parent = (path as NSString).deletingLastPathComponent
        return UpdateCheck.selfInstallBlocker(
            bundlePath: path, parentWritable: FileManager.default.isWritableFile(atPath: parent))
    }

    func install(_ release: ReleaseInfo) {
        guard Self.installBlocker() == nil else { return }
        if case .downloading = state { return }
        state = .downloading(release)
        progress = FloatingAlert.show(
            title: "Updating to tinker \(release.version)", text: "Downloading…", showsOK: false,
            footnote: "tinker will relaunch when it is ready.")
        let bundleURL = Bundle.main.bundleURL
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let staged = try downloadAndVerify(release, replacing: bundleURL)
                DispatchQueue.main.async { self.swapAndRelaunch(staged: staged, installed: bundleURL) }
            } catch {
                log.error("update failed: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async {
                    self.progress?.close()
                    self.progress = nil
                    self.state = .available(release)
                    FloatingAlert.show(
                        title: "The update could not be installed",
                        text: "\(error.localizedDescription)\n\nNothing was changed. You can download tinker \(release.version) from the release page instead.",
                        actions: [FloatingAlert.Action(title: "Open Release Page") { NSWorkspace.shared.open(release.pageURL) }])
                }
            }
        }
    }

    private func fetch(_ url: URL) throws -> Data {
        guard UpdateCheck.isTrustedDownload(url) else { throw UpdateError.message("Refusing to download from \(url.host ?? "?").") }
        let done = DispatchSemaphore(value: 0)
        var result: Result<Data, Error> = .failure(UpdateError.message("No answer."))
        session.dataTask(with: url) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if let error { result = .failure(error) }
            else if status == 200, let data { result = .success(data) }
            else { result = .failure(UpdateError.message("Download failed with status \(status).")) }
            done.signal()
        }.resume()
        if done.wait(timeout: .now() + 300) == .timedOut { throw UpdateError.message("The download timed out.") }
        return try result.get()
    }

    /// Returns the verified, unpacked bundle, staged on the same volume as
    /// the installed app so the final move is atomic.
    private func downloadAndVerify(_ release: ReleaseInfo, replacing installed: URL) throws -> URL {
        let checksumText = String(decoding: try fetch(release.checksumURL), as: UTF8.self)
        guard let expected = UpdateCheck.parseChecksum(checksumText) else {
            throw UpdateError.message("The published checksum could not be read.")
        }
        let zip = try fetch(release.zipURL)
        let actual = SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined()
        guard actual == expected else {
            throw UpdateError.message("The download does not match its published checksum.")
        }
        setProgress("Checking the download…")

        let fm = FileManager.default
        let stage = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                               appropriateFor: installed, create: true)
        let zipFile = stage.appendingPathComponent("tinker.zip")
        try zip.write(to: zipFile)
        try run("/usr/bin/ditto", ["-x", "-k", zipFile.path, stage.path], failure: "The download could not be unpacked.")
        try? fm.removeItem(at: zipFile)
        let app = stage.appendingPathComponent("tinker.app")
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == AppIdentity.bundleID else {
            throw UpdateError.message("The download does not contain tinker.")
        }
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard version.flatMap(SemanticVersion.init) == release.version else {
            throw UpdateError.message("The download says it is version \(version ?? "?"), not \(release.version).")
        }
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path],
                failure: "The downloaded app's code signature is not valid.")
        // A build from this Mac's own certificate must not be silently
        // replaced by one signed by a DIFFERENT team.
        let mine = Self.signedWithTeam(installed)
        let theirs = Self.signedWithTeam(app)
        if !theirs.isEmpty, !mine.isEmpty, mine != theirs {
            throw UpdateError.message("The download is signed by a different developer (\(theirs)) than this copy (\(mine)).")
        }
        return app
    }

    private func setProgress(_ text: String) {
        DispatchQueue.main.async { self.progress?.update(text: text) }
    }

    private func run(_ tool: String, _ arguments: [String], failure: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UpdateError.message(failure) }
    }

    /// Team identifier of a bundle's signature; "" for ad-hoc/unsigned.
    static func signedWithTeam(_ url: URL) -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return "" }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return "" }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String ?? ""
    }

    private func swapAndRelaunch(staged: URL, installed: URL) {
        progress?.update(text: "Installing…")
        let stage = staged.deletingLastPathComponent()
        let script = stage.appendingPathComponent("install.sh")
        let backup = stage.appendingPathComponent("tinker-previous.app")
        do {
            try UpdateCheck.installScript.write(to: script, atomically: true, encoding: .utf8)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [script.path, String(ProcessInfo.processInfo.processIdentifier),
                                 installed.path, staged.path, backup.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        } catch {
            log.error("could not start the installer: \(error.localizedDescription, privacy: .public)")
            progress?.close()
            progress = nil
            state = .failed(error.localizedDescription)
            FloatingAlert.show(title: "The update could not be installed", text: error.localizedDescription)
            return
        }
        log.info("installer started; quitting for the swap")
        NSApp.terminate(nil)
    }
}
