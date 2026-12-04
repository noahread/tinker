import Foundation
import TingleCore

// Regression for 2026-12-03: toggle shortcuts carry no state, so one chord
// an app dropped left every later squeeze reversed (holding stopped the
// recording, letting go started it) until the user clicked the app's own
// button. The guard presses a toggle only when the app is not already
// where the handle wants it.
func runToggleGuardTests() {
    let claude = "com.anthropic.claudefordesktop"

    // Process attribution: the app itself or one of its helpers, never a
    // different app that merely shares a prefix.
    expect(AppRecordingProbe.matches(processBundle: claude, appBundle: claude), "probe: the app itself")
    expect(AppRecordingProbe.matches(processBundle: claude + ".helper", appBundle: claude), "probe: an Electron helper")
    expect(!AppRecordingProbe.matches(processBundle: claude + "x", appBundle: claude), "probe: a longer unrelated id")
    expect(!AppRecordingProbe.matches(processBundle: "com.anthropic", appBundle: claude), "probe: a shorter id")

    // Before the app has been seen both idle and recording, the guard is
    // blind and keeps the old balanced behaviour.
    var blind = ToggleGuard()
    expectEqual(blind.press(bundle: claude, recording: nil), .post, "guard: unknown state presses")
    expectEqual(blind.release(bundle: claude, recording: nil, downPosted: true, sinceDownPosted: 5), .post,
                "guard: unknown state closes what it opened")
    var warm = ToggleGuard()
    expectEqual(warm.press(bundle: claude, recording: true), .post,
                "guard: an app never seen idle (warm mic) is not trusted")
    expectEqual(warm.release(bundle: claude, recording: true, downPosted: true, sinceDownPosted: 5), .post,
                "guard: warm-mic app still gets its closing press")
    var unseen = ToggleGuard()
    _ = unseen.press(bundle: claude, recording: false)
    expectEqual(unseen.release(bundle: claude, recording: false, downPosted: true, sinceDownPosted: 5), .post,
                "guard: an app never seen recording (unattributable capture) is not trusted")

    // One normal squeeze teaches it both states.
    var g = ToggleGuard()
    expectEqual(g.press(bundle: claude, recording: false), .post, "guard: idle app is opened")
    expect(!g.trusts(claude), "guard: not trusted after one observation")
    expectEqual(g.release(bundle: claude, recording: true, downPosted: true, sinceDownPosted: 8), .post,
                "guard: recording app is closed")
    expect(g.trusts(claude), "guard: trusted once seen idle and recording")

    // The incident: the app is recording with the handle up. Pressing
    // would stop it; skip, and the release closes it.
    expectEqual(g.press(bundle: claude, recording: true), .skipAlreadyRecording,
                "guard: reversed app is left recording on press")
    expectEqual(g.release(bundle: claude, recording: true, downPosted: false, sinceDownPosted: nil), .post,
                "guard: ...and stopped on release, back in step")

    // The mirror image: the opening press never took.
    expectEqual(g.press(bundle: claude, recording: false), .post, "guard: opens normally")
    expectEqual(g.release(bundle: claude, recording: false, downPosted: true, sinceDownPosted: 6), .skipNotRecording,
                "guard: a dropped opening press is not followed by a closing one")

    // A quick squeeze: the app has not started capturing yet. Wait, do
    // not conclude the press was dropped.
    expectEqual(g.release(bundle: claude, recording: false, downPosted: true, sinceDownPosted: 0.4), .wait,
                "guard: inside the start grace, wait")
    expectEqual(g.release(bundle: claude, recording: true, downPosted: true, sinceDownPosted: 0.9), .post,
                "guard: ...then close once it is recording")
    expectEqual(g.release(bundle: claude, recording: false, downPosted: true,
                          sinceDownPosted: ToggleGuard.startGrace), .skipNotRecording,
                "guard: ...or give up when the grace runs out")

    // The user stopped it by hand mid-hold after a skipped press.
    expectEqual(g.release(bundle: claude, recording: false, downPosted: false, sinceDownPosted: nil), .skipNotRecording,
                "guard: nothing to close when nothing is recording")

    // Trust is per app.
    expect(!g.trusts("com.goodsnooze.MacWhisper"), "guard: trust does not leak between apps")

    // Which routes the guard applies to.
    let chord = TingAction.keystroke(key: "d", modifiers: ["cmd"])
    let toggle = Route(kind: .app, name: "Claude", bundleId: claude, down: chord, up: chord, summary: "")
    expectEqual(toggle.toggleBundleID, claude, "route: same chord both ways is a toggle")
    let hold = Route(kind: .app, name: "Codex", bundleId: "com.openai.codex",
                     down: .keyHold(key: "f18", modifiers: []), up: nil, summary: "")
    expect(hold.toggleBundleID == nil, "route: a held key is not a toggle")
    let shell = TingAction.shell(command: "handy --toggle-transcription")
    let handy = Route(kind: .fallback, name: "Handy", bundleId: "com.pais.handy", down: shell, up: shell, summary: "")
    expectEqual(handy.toggleBundleID, "com.pais.handy", "route: a shell toggle counts")
    let builtin = Route(kind: .builtin, name: "built-in", bundleId: nil, down: .dictate, up: nil, summary: "")
    expect(builtin.toggleBundleID == nil, "route: built-in dictation is not a toggle")
    let asymmetric = Route(kind: .app, name: "X", bundleId: "x", down: chord,
                           up: .keystroke(key: "e", modifiers: []), summary: "")
    expect(asymmetric.toggleBundleID == nil, "route: different open and close actions are not a toggle")

    // Review finding on noahread/tinker#2: the withheld closing press fired
    // 3 s later even after a newer squeeze or a reset had finished, landing
    // on a recording it did not own and reversing the app again.
    var epoch = SqueezeEpoch()
    epoch.advance()
    let scheduled = epoch.current
    expect(epoch.owesLateClose(scheduledIn: scheduled, sessionActive: false, recording: true),
           "late close: owed when the app started late and nothing happened since")
    expect(!epoch.owesLateClose(scheduledIn: scheduled, sessionActive: false, recording: false),
           "late close: not owed to an idle app")
    expect(!epoch.owesLateClose(scheduledIn: scheduled, sessionActive: false, recording: nil),
           "late close: never on an unknown state")
    expect(!epoch.owesLateClose(scheduledIn: scheduled, sessionActive: true, recording: true),
           "late close: not while the handle is down")
    epoch.advance()
    expect(!epoch.owesLateClose(scheduledIn: scheduled, sessionActive: false, recording: true),
           "late close: void after a newer squeeze or reset, even if input still reads as running")

    // The live probe answers for something that is certainly not recording.
    if let answer = AppRecordingProbe.isRecording(bundleID: "invalid.no-such-app.tinker-tests") {
        expect(!answer, "probe: an app with no audio process is not recording")
    }
}
