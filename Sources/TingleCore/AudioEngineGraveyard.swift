import Foundation
import os

/// Holds stopped AVAudioEngines until it is safe to deallocate them.
///
/// Crash, 2026-11-28 (macOS 27.2.1): the post-release rebind dropped the
/// last reference to the old engine ~0.5s after a default-input change.
/// AVFAudio's AVAudioIOUnit::IOUnitPropertyListener had already queued a
/// block for that engine on its own queue; the block ran against the
/// half-destroyed object and tinker died with EXC_BAD_ACCESS in
/// objc_msgSend. The listener holds no reference of its own, so the only
/// defence is to never deallocate an engine while device-property
/// notifications are in flight: a buried engine is released only after
/// both the burial and the last observed device change are `quietPeriod`
/// old.
public enum AudioEngineGraveyard {
    public static let quietPeriod: TimeInterval = 5
    /// Upper bound so a pathological stream of device changes cannot pin
    /// engines (each holds an AUHAL) forever.
    public static let maxHold: TimeInterval = 120
    private static let sweepInterval: TimeInterval = 2

    private static let lock = NSLock()
    private static var lastActivity: TimeInterval = 0
    private static var buried: [(engine: AnyObject, at: TimeInterval)] = []
    private static var sweepScheduled = false
    private static let log = Logger(subsystem: Log.subsystem, category: "audio")

    /// Pure release decision (unit-tested).
    public static func canRelease(now: TimeInterval, buriedAt: TimeInterval, lastActivity: TimeInterval) -> Bool {
        if now - buriedAt >= maxHold { return true }
        return now - buriedAt >= quietPeriod && now - lastActivity >= quietPeriod
    }

    /// Any device-list or default-device change. Callable from any thread.
    public static func noteDeviceActivity() {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        lastActivity = now
        lock.unlock()
    }

    /// Take ownership of a stopped engine. Callable from any thread; the
    /// eventual deallocation happens on AudioEngineOps.queue.
    public static func bury(_ engine: AnyObject) {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        buried.append((engine, now))
        let schedule = !sweepScheduled
        sweepScheduled = true
        lock.unlock()
        if schedule { scheduleSweep() }
    }

    public static var buriedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return buried.count
    }

    private static func scheduleSweep() {
        AudioEngineOps.queue.asyncAfter(deadline: .now() + sweepInterval) { sweep() }
    }

    private static func sweep() {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        var released: [AnyObject] = []
        buried.removeAll { entry in
            guard canRelease(now: now, buriedAt: entry.at, lastActivity: lastActivity) else { return false }
            released.append(entry.engine)
            return true
        }
        let more = !buried.isEmpty
        sweepScheduled = more
        lock.unlock()
        if !released.isEmpty {
            log.debug("releasing \(released.count) retired audio engine(s)")
        }
        released.removeAll()   // deallocation happens here, outside the lock
        if more { scheduleSweep() }
    }
}
