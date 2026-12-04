import Foundation

/// Dotted numeric version ("0.2.0", "v1.4"). A pre-release suffix
/// ("-beta.1") sorts below the same numbers without one.
public struct SemanticVersion: Comparable, Equatable, CustomStringConvertible {
    public let components: [Int]
    public let isPrerelease: Bool

    public init?(_ string: String) {
        var text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") { text.removeFirst() }
        if let plus = text.firstIndex(of: "+") { text = String(text[..<plus]) }
        var prerelease = false
        if let dash = text.firstIndex(of: "-") {
            prerelease = true
            text = String(text[..<dash])
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.count <= 4 else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let n = Int(part) else { return nil }
            numbers.append(n)
        }
        components = numbers
        isPrerelease = prerelease
    }

    public var description: String { components.map(String.init).joined(separator: ".") }

    public static func < (a: SemanticVersion, b: SemanticVersion) -> Bool {
        for i in 0..<max(a.components.count, b.components.count) {
            let x = i < a.components.count ? a.components[i] : 0
            let y = i < b.components.count ? b.components[i] : 0
            if x != y { return x < y }
        }
        return a.isPrerelease && !b.isPrerelease
    }

    public static func == (a: SemanticVersion, b: SemanticVersion) -> Bool {
        !(a < b) && !(b < a)
    }
}

/// One published GitHub release that this app can install.
public struct ReleaseInfo: Equatable {
    public let version: SemanticVersion
    public let tag: String
    public let pageURL: URL
    public let zipURL: URL
    public let checksumURL: URL
    public let notes: String
}

/// Pure half of the updater: what GitHub said, whether it is newer, and
/// what the swap script looks like. `Updater` does the I/O.
public enum UpdateCheck {
    public static let repository = "noahread/tinker"
    public static var latestReleaseURL: URL {
        URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    }

    public enum ParseError: Error, Equatable, LocalizedError {
        case notJSON
        case notPublished
        case badVersion(String)
        case missingAsset(String)
        case untrustedURL(String)

        public var errorDescription: String? {
            switch self {
            case .notJSON: return "GitHub's answer was not a release."
            case .notPublished: return "The latest release is a draft or pre-release."
            case .badVersion(let tag): return "The release tag \"\(tag)\" is not a version number."
            case .missingAsset(let name): return "The release has no \(name) to download."
            case .untrustedURL(let url): return "The release points at an unexpected address (\(url))."
            }
        }
    }

    /// Parse `GET /repos/{repo}/releases/latest`. Requires the two assets
    /// the release workflow publishes: tinker-<version>.zip and its
    /// .sha256, both served from this repository over https.
    public static func parseLatestRelease(_ data: Data) throws -> ReleaseInfo {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { throw ParseError.notJSON }
        if json["draft"] as? Bool == true || json["prerelease"] as? Bool == true { throw ParseError.notPublished }
        guard let version = SemanticVersion(tag), !version.isPrerelease else { throw ParseError.badVersion(tag) }
        let assets = (json["assets"] as? [[String: Any]]) ?? []
        func asset(_ name: String) throws -> URL {
            guard let entry = assets.first(where: { $0["name"] as? String == name }),
                  let text = entry["browser_download_url"] as? String,
                  let url = URL(string: text) else { throw ParseError.missingAsset(name) }
            guard isTrustedDownload(url) else { throw ParseError.untrustedURL(text) }
            return url
        }
        let zipName = "tinker-\(version).zip"
        let page = (json["html_url"] as? String).flatMap(URL.init(string:))
            ?? URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")!
        return ReleaseInfo(
            version: version, tag: tag, pageURL: page,
            zipURL: try asset(zipName), checksumURL: try asset(zipName + ".sha256"),
            notes: (json["body"] as? String) ?? "")
    }

    /// Only this repository's own release downloads, over https.
    public static func isTrustedDownload(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "github.com"
            && url.path.hasPrefix("/\(repository)/releases/download/")
    }

    /// nil current version (the bare dev binary) is never "older".
    public static func isNewer(_ release: ReleaseInfo, than current: String?) -> Bool {
        guard let current, let mine = SemanticVersion(current) else { return false }
        return mine < release.version
    }

    /// First 64-hex-digit token of a `shasum -a 256` line.
    public static func parseChecksum(_ text: String) -> String? {
        for token in text.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }) {
            if token.count == 64, token.allSatisfy(\.isHexDigit) { return token.lowercased() }
        }
        return nil
    }

    /// Why this copy cannot replace itself, or nil when it can.
    public static func selfInstallBlocker(bundlePath: String, parentWritable: Bool) -> String? {
        guard bundlePath.hasSuffix(".app") else {
            return "This is a development build, not an installed app."
        }
        if bundlePath.contains("/AppTranslocation/") {
            return "tinker is running from a quarantined location. Move it to Applications first."
        }
        guard parentWritable else {
            return "tinker cannot write to \((bundlePath as NSString).deletingLastPathComponent)."
        }
        return nil
    }

    /// Time between automatic checks.
    public static let automaticInterval: TimeInterval = 24 * 60 * 60

    public static func automaticCheckDue(now: Date, lastCheck: Date?, enabled: Bool) -> Bool {
        guard enabled else { return false }
        guard let lastCheck else { return true }
        return now.timeIntervalSince(lastCheck) >= automaticInterval || lastCheck > now
    }

    /// Shell script that waits for the running app to exit, swaps the
    /// bundle, and relaunches. The old bundle is kept until the new one is
    /// in place and put back if the move fails, so a failed update never
    /// leaves the Mac without tinker. Arguments: pid, installed path, new
    /// bundle path, backup path.
    public static let installScript = """
    #!/bin/sh
    PID="$1"; OLD="$2"; NEW="$3"; BAK="$4"
    i=0
    while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do sleep 0.1; i=$((i+1)); done
    if kill -0 "$PID" 2>/dev/null; then exit 1; fi
    rm -rf "$BAK"
    if [ ! -e "$OLD" ] || mv "$OLD" "$BAK"; then
        if mv "$NEW" "$OLD"; then
            rm -rf "$BAK"
        else
            rm -rf "$OLD"
            [ -e "$BAK" ] && mv "$BAK" "$OLD"
        fi
    fi
    /usr/bin/xattr -dr com.apple.quarantine "$OLD" 2>/dev/null
    /usr/bin/open "$OLD"
    exit 0
    """
}
