import Foundation
import TingleCore

func runUpdateCheckTests() {
    // Versions.
    func v(_ s: String) -> SemanticVersion { SemanticVersion(s)! }
    expect(v("0.1.1") < v("0.2.0"), "version: minor bump is newer")
    expect(v("0.9.9") < v("0.10.0"), "version: numeric, not lexical")
    expect(v("v1.2.3") == v("1.2.3"), "version: leading v ignored")
    expect(v("1.2") == v("1.2.0"), "version: missing parts are zero")
    expect(v("1.2.0-beta.1") < v("1.2.0"), "version: pre-release sorts below release")
    expect(!(v("1.2.0") < v("1.2.0")), "version: equal is not less")
    expect(SemanticVersion("") == nil, "version: empty rejected")
    expect(SemanticVersion("latest") == nil, "version: words rejected")
    expect(SemanticVersion("1..2") == nil, "version: empty component rejected")
    expectEqual(v("v0.2.0").description, "0.2.0", "version: prints without the v")

    // GitHub's releases/latest payload, as the release workflow shapes it.
    func payload(tag: String = "v0.2.0", draft: Bool = false, prerelease: Bool = false,
                 assets: [(String, String)]? = nil) -> Data {
        let base = "https://github.com/noahread/tinker/releases/download/\(tag)/"
        let list = assets ?? [("tinker-0.2.0.zip", base + "tinker-0.2.0.zip"),
                              ("tinker-0.2.0.zip.sha256", base + "tinker-0.2.0.zip.sha256")]
        let json: [String: Any] = [
            "tag_name": tag, "draft": draft, "prerelease": prerelease,
            "html_url": "https://github.com/noahread/tinker/releases/tag/\(tag)",
            "body": "notes",
            "assets": list.map { ["name": $0.0, "browser_download_url": $0.1] },
        ]
        return try! JSONSerialization.data(withJSONObject: json)
    }
    let release = try? UpdateCheck.parseLatestRelease(payload())
    expect(release != nil, "release: workflow-shaped payload parses")
    expectEqual(release?.version.description, "0.2.0", "release: version from the tag")
    expectEqual(release?.zipURL.lastPathComponent, "tinker-0.2.0.zip", "release: zip asset")
    expectEqual(release?.checksumURL.lastPathComponent, "tinker-0.2.0.zip.sha256", "release: checksum asset")
    expectEqual(release?.notes, "notes", "release: notes")

    func failure(_ data: Data) -> UpdateCheck.ParseError? {
        do { _ = try UpdateCheck.parseLatestRelease(data); return nil }
        catch { return error as? UpdateCheck.ParseError }
    }
    expectEqual(failure(Data("<html>".utf8)), .notJSON, "release: non-JSON rejected")
    expectEqual(failure(payload(draft: true)), .notPublished, "release: drafts ignored")
    expectEqual(failure(payload(prerelease: true)), .notPublished, "release: pre-releases ignored")
    expectEqual(failure(payload(tag: "nightly")), .badVersion("nightly"), "release: non-version tag rejected")
    expectEqual(failure(payload(assets: [("tinker-0.2.0.zip", "https://github.com/noahread/tinker/releases/download/v0.2.0/tinker-0.2.0.zip")])),
                .missingAsset("tinker-0.2.0.zip.sha256"), "release: a zip without a checksum is not installable")
    let evil = "https://evil.example/noahread/tinker/releases/download/v0.2.0/tinker-0.2.0.zip"
    expectEqual(failure(payload(assets: [("tinker-0.2.0.zip", evil), ("tinker-0.2.0.zip.sha256", evil + ".sha256")])),
                .untrustedURL(evil), "release: assets hosted elsewhere rejected")

    expect(UpdateCheck.isTrustedDownload(URL(string: "https://github.com/noahread/tinker/releases/download/v1/x.zip")!),
           "download: this repo's release asset is trusted")
    expect(!UpdateCheck.isTrustedDownload(URL(string: "http://github.com/noahread/tinker/releases/download/v1/x.zip")!),
           "download: plain http rejected")
    expect(!UpdateCheck.isTrustedDownload(URL(string: "https://github.com/someone/tinker/releases/download/v1/x.zip")!),
           "download: another repository rejected")
    expect(!UpdateCheck.isTrustedDownload(URL(string: "https://github.com.evil.example/noahread/tinker/releases/download/v1/x.zip")!),
           "download: look-alike host rejected")

    // Is it newer than what is running?
    if let release {
        expect(UpdateCheck.isNewer(release, than: "0.1.1"), "newer: the work Mac on 0.1.1 is offered 0.2.0")
        expect(!UpdateCheck.isNewer(release, than: "0.2.0"), "newer: same version is not offered")
        expect(!UpdateCheck.isNewer(release, than: "0.3.0"), "newer: never offers a downgrade")
        expect(!UpdateCheck.isNewer(release, than: nil), "newer: the dev binary is never offered an update")
        expect(!UpdateCheck.isNewer(release, than: "garbage"), "newer: unreadable current version is left alone")
    }

    // shasum -a 256 output.
    let sum = String(repeating: "ab12", count: 16)
    expectEqual(UpdateCheck.parseChecksum("\(sum)  dist/tinker-0.2.0.zip\n"), sum, "checksum: shasum line")
    expectEqual(UpdateCheck.parseChecksum(sum.uppercased()), sum, "checksum: case-insensitive")
    expect(UpdateCheck.parseChecksum("not a checksum") == nil, "checksum: garbage rejected")
    expect(UpdateCheck.parseChecksum(String(sum.dropLast())) == nil, "checksum: short digest rejected")

    // Where self-install is allowed.
    expect(UpdateCheck.selfInstallBlocker(bundlePath: "/Applications/tinker.app", parentWritable: true) == nil,
           "install: an app in a writable folder can replace itself")
    expect(UpdateCheck.selfInstallBlocker(bundlePath: "/Applications/tinker.app", parentWritable: false) != nil,
           "install: a read-only folder blocks")
    expect(UpdateCheck.selfInstallBlocker(bundlePath: "/repo/.build/debug", parentWritable: true) != nil,
           "install: the dev binary never replaces itself")
    expect(UpdateCheck.selfInstallBlocker(
        bundlePath: "/private/var/folders/x/AppTranslocation/ABC/d/tinker.app", parentWritable: true) != nil,
           "install: a translocated app blocks")

    // Daily automatic check.
    let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
    expect(UpdateCheck.automaticCheckDue(now: now, lastCheck: nil, enabled: true), "auto: first run checks")
    expect(!UpdateCheck.automaticCheckDue(now: now, lastCheck: now.addingTimeInterval(-3600), enabled: true),
           "auto: not again within a day")
    expect(UpdateCheck.automaticCheckDue(now: now, lastCheck: now.addingTimeInterval(-90_000), enabled: true),
           "auto: again after a day")
    expect(!UpdateCheck.automaticCheckDue(now: now, lastCheck: nil, enabled: false), "auto: off means off")
    expect(UpdateCheck.automaticCheckDue(now: now, lastCheck: now.addingTimeInterval(500), enabled: true),
           "auto: a last-check in the future (clock change) does not block forever")

    // The swap script, end to end, on a throwaway bundle.
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tinker-update-test-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let old = dir.appendingPathComponent("installed/tinker.app")
    let new = dir.appendingPathComponent("stage/tinker.app")
    let backup = dir.appendingPathComponent("stage/previous.app")
    for (url, marker) in [(old, "old"), (new, "new")] {
        try? fm.createDirectory(at: url, withIntermediateDirectories: true)
        try? marker.write(to: url.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
    }
    // Stub `open` is not possible (absolute path), so run every line but
    // the relaunch.
    let script = UpdateCheck.installScript
        .components(separatedBy: "\n").filter { !$0.contains("/usr/bin/open") }.joined(separator: "\n")
    expect(script != UpdateCheck.installScript, "script: relaunches the installed app")
    let scriptURL = dir.appendingPathComponent("install.sh")
    try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
    func runScript(pid: String) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [scriptURL.path, pid, old.path, new.path, backup.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }
    // 999999 is not a live pid: the "app has quit" case.
    expectEqual(runScript(pid: "999999"), 0, "script: swap succeeds once the app has quit")
    expectEqual(try? String(contentsOf: old.appendingPathComponent("marker"), encoding: .utf8), "new",
                "script: the new bundle is installed")
    expect(!fm.fileExists(atPath: new.path), "script: the staged copy was moved, not copied")
    expect(!fm.fileExists(atPath: backup.path), "script: the previous bundle is cleaned up")
    // A live pid: the script must wait for it to exit before swapping.
    try? fm.createDirectory(at: new, withIntermediateDirectories: true)
    try? "newer".write(to: new.appendingPathComponent("marker"), atomically: true, encoding: .utf8)
    let running = Process()
    running.executableURL = URL(fileURLWithPath: "/bin/sleep")
    running.arguments = ["1"]
    try? running.run()
    let started = Date()
    expectEqual(runScript(pid: String(running.processIdentifier)), 0, "script: waits for the running app")
    expect(Date().timeIntervalSince(started) > 0.8, "script: did not swap while the app was still running")
    expectEqual(try? String(contentsOf: old.appendingPathComponent("marker"), encoding: .utf8), "newer",
                "script: swapped once the app exited")
    // New bundle missing: the previous one must be put back.
    expectEqual(runScript(pid: "999999"), 0, "script: a failed move still exits cleanly")
    expectEqual(try? String(contentsOf: old.appendingPathComponent("marker"), encoding: .utf8), "newer",
                "script: a failed move restores the previous bundle")
}
