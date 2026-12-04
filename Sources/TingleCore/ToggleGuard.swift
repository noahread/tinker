import CoreAudio
import Foundation

/// Asks CoreAudio whether an app is capturing audio input right now.
///
/// Toggle shortcuts (Claude's Cmd-D, MacWhisper's Ctrl-Z) carry no state:
/// tinker presses the same chord to start and to stop, and trusts the app
/// to be where it expects. One chord the app drops (it was still
/// transcribing the previous take, or two arrived too close together)
/// reverses every later squeeze: holding stops, letting go starts
/// (reported 2026-12-03). The HAL's per-process objects are ground truth
/// for "is this app recording", which lets ToggleGuard press a toggle
/// only when it would move the app toward what the handle is doing.
public enum AppRecordingProbe {
    /// true/false when CoreAudio can say; nil when it cannot (pre-14.2).
    /// An app with no audio process object at all is not recording.
    public static func isRecording(bundleID: String) -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return nil }
        for id in ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size) {
            guard let bundle = processBundleID(id), matches(processBundle: bundle, appBundle: bundleID) else { continue }
            if isRunningInput(id) { return true }
        }
        return false
    }

    /// An app's audio may run in a helper ("com.x.app.helper" for
    /// Electron apps such as Claude and Codex), never in an unrelated
    /// process that merely shares a prefix ("com.x.application").
    public static func matches(processBundle: String, appBundle: String) -> Bool {
        processBundle == appBundle || processBundle.hasPrefix(appBundle + ".")
    }

    @available(macOS 14.2, *)
    private static func processBundleID(_ id: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    @available(macOS 14.2, *)
    private static func isRunningInput(_ id: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr && value != 0
    }
}

/// Pure policy that makes a toggle route idempotent: press the chord only
/// when the app is not already where the handle wants it.
///
/// The probe is only believed for an app once it has been seen BOTH idle
/// and recording in this run. That rules out apps whose capture happens
/// in a process the probe cannot attribute (never seen recording) and
/// apps that keep the microphone warm (never seen idle); for those the
/// guard stays out of the way and tinker behaves as before.
/// Counts squeezes and resets so a delayed closing press can tell whether
/// it still belongs to the latest one. A late press that outlives its
/// squeeze would land on a recording it does not own (or on the input lag
/// CoreAudio reports after a stop) and reverse the app again.
public struct SqueezeEpoch: Equatable {
    public private(set) var current = 0

    public init() {}

    /// A new squeeze or a reset: everything scheduled before is void.
    public mutating func advance() { current += 1 }

    /// Whether the withheld closing press scheduled in `epoch` is still
    /// owed: nothing happened since, the handle is up, and the app is
    /// known to be recording.
    public func owesLateClose(scheduledIn epoch: Int, sessionActive: Bool, recording: Bool?) -> Bool {
        epoch == current && !sessionActive && recording == true
    }
}

public struct ToggleGuard: Equatable {
    /// How long after the opening chord an app may take to start
    /// capturing. A release inside this window with the app still idle
    /// waits rather than concluding the chord was dropped.
    public static let startGrace: TimeInterval = 1.5

    public private(set) var seenIdle: Set<String> = []
    public private(set) var seenRecording: Set<String> = []

    public init() {}

    public mutating func observe(bundle: String, recording: Bool?) {
        guard let recording else { return }
        if recording { seenRecording.insert(bundle) } else { seenIdle.insert(bundle) }
    }

    public func trusts(_ bundle: String) -> Bool {
        seenIdle.contains(bundle) && seenRecording.contains(bundle)
    }

    public enum Press: Equatable {
        case post
        /// The app is already recording (the reversed state, or the user
        /// started it by hand): pressing would stop it. Leave it running;
        /// the release closes it and the pair is back in step.
        case skipAlreadyRecording
    }

    public mutating func press(bundle: String, recording: Bool?) -> Press {
        observe(bundle: bundle, recording: recording)
        return recording == true && trusts(bundle) ? .skipAlreadyRecording : .post
    }

    public enum Release: Equatable {
        case post
        /// The app is not recording, so the closing chord would START it.
        case skipNotRecording
        /// Too soon after the opening chord to tell; ask again shortly.
        case wait
    }

    /// - downPosted: whether this squeeze's opening chord was sent.
    /// - sinceDownPosted: seconds since it was sent (nil if it was not).
    public mutating func release(bundle: String, recording: Bool?, downPosted: Bool,
                                 sinceDownPosted: TimeInterval?) -> Release {
        observe(bundle: bundle, recording: recording)
        guard let recording, trusts(bundle) else {
            // Blind: keep the pair balanced exactly as before the guard.
            return downPosted ? .post : .skipNotRecording
        }
        if recording { return .post }
        if downPosted, let since = sinceDownPosted, since < Self.startGrace { return .wait }
        return .skipNotRecording
    }
}

extension Route {
    /// The app whose recording state a toggle route flips: set when the
    /// route presses the SAME action to open and to close.
    public var toggleBundleID: String? {
        guard kind != .builtin, let bundleId, let down, down == up else { return nil }
        switch down {
        case .keystroke, .shell: return bundleId
        default: return nil
        }
    }
}
