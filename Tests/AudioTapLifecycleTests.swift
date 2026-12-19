// Run from the repo root on macOS:
// swiftc Sources/{ZoomURLConverter,MicBridgeEngine,ChromeManager,ZoomMeetingMonitor,TranscriptionEngine,RecordingLibrary,AudioTapEngine}.swift Tests/AudioTapLifecycleTests.swift -o /tmp/isozoom-tap-lifecycle-tests && /tmp/isozoom-tap-lifecycle-tests
import Foundation

@main
struct AudioTapLifecycleTests {
    static func main() {
        testIdleBrowserNeverStartsSystemAudioTap()
        testBriefStreamHandoffAndIdleGraceTeardown()
        testRecordingPreservesTapAcrossSilentBreak()
        testMeetingEndImmediateTeardownAndStuckAudioContextSuppression()
        testProcessExitImmediateTeardown()
        print("AudioTap lifecycle tests passed")
    }

    static func testIdleBrowserNeverStartsSystemAudioTap() {
        var policy = TapLifecyclePolicy(idleTeardownDelay: 3.0)
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Isolated Chrome's AudioService helper or idle Zoom app is registered in CoreAudio,
        // but producing zero audio output and not recording: must NOT start system audio tap.
        let idleAction = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: false,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: false,
            now: t0
        )
        precondition(idleAction == .keepIdle)

        // Instant target starts an output stream, tap activates on-demand.
        let startAction = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: true,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: false,
            now: t0.addingTimeInterval(5.0)
        )
        precondition(startAction == .createOrUpdateTap)
    }

    static func testBriefStreamHandoffAndIdleGraceTeardown() {
        var policy = TapLifecyclePolicy(idleTeardownDelay: 3.0)
        let t0 = Date(timeIntervalSince1970: 2_000)

        // Output stops briefly (e.g. 1.2s between waiting-room chime and WebRTC stream): hold tap.
        let hold1 = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: false,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: true,
            now: t0
        )
        precondition(hold1 == .holdDuringGracePeriod)

        let resume = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: true,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: true,
            now: t0.addingTimeInterval(1.2)
        )
        precondition(resume == .createOrUpdateTap)
        precondition(policy.idleOutputStoppedAt == nil)

        // Output stops genuinely after tab closes while Chrome stays open in background:
        // holds during 3s grace window, then tears down cleanly and stays idle forever.
        let tStop = t0.addingTimeInterval(10.0)
        precondition(
            policy.evaluate(
                hasProcessObjects: true,
                anyRunningOutput: false,
                isRecordingOrStarting: false,
                isSpeaking: false,
                tapCurrentlyActive: true,
                now: tStop
            ) == .holdDuringGracePeriod
        )
        precondition(
            policy.evaluate(
                hasProcessObjects: true,
                anyRunningOutput: false,
                isRecordingOrStarting: false,
                isSpeaking: false,
                tapCurrentlyActive: true,
                now: tStop.addingTimeInterval(2.0)
            ) == .holdDuringGracePeriod
        )
        precondition(
            policy.evaluate(
                hasProcessObjects: true,
                anyRunningOutput: false,
                isRecordingOrStarting: false,
                isSpeaking: false,
                tapCurrentlyActive: true,
                now: tStop.addingTimeInterval(3.1)
            ) == .teardownTap(reason: "target audio output idle")
        )
        policy.didTeardownTap()

        // Hours later with Chrome still alive in background: remains idle.
        precondition(
            policy.evaluate(
                hasProcessObjects: true,
                anyRunningOutput: false,
                isRecordingOrStarting: false,
                isSpeaking: false,
                tapCurrentlyActive: false,
                now: tStop.addingTimeInterval(36_000)
            ) == .keepIdle
        )
    }

    static func testRecordingPreservesTapAcrossSilentBreak() {
        var policy = TapLifecyclePolicy(idleTeardownDelay: 3.0)
        let t0 = Date(timeIntervalSince1970: 3_000)

        // Even if output stream reports inactive during a 20-min break, active recording keeps tap alive.
        let action = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: false,
            isRecordingOrStarting: true,
            isSpeaking: false,
            tapCurrentlyActive: true,
            now: t0.addingTimeInterval(1_200)
        )
        precondition(action == .createOrUpdateTap)
    }

    static func testMeetingEndImmediateTeardownAndStuckAudioContextSuppression() {
        var policy = TapLifecyclePolicy(idleTeardownDelay: 3.0)
        let t0 = Date(timeIntervalSince1970: 4_000)

        // Case A: Smart meeting-end fires while Chrome's AudioContext hasn't closed yet (anyRunningOutput == true).
        // Must tear down immediately (0s delay) and NOT bounce back while that stuck stream lingers.
        policy.markMeetingEnded()
        let endAction = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: true,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: true,
            now: t0
        )
        precondition(endAction == .teardownTap(reason: "meeting ended"))
        policy.didTeardownTap()

        // 100ms later, old AudioContext still lingering -> must stay idle, no bounce-back tap!
        let lingeringAction = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: true,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: false,
            now: t0.addingTimeInterval(0.1)
        )
        precondition(lingeringAction == .keepIdle)

        // 300ms later, Chrome closes the old stream (anyRunningOutput -> false): clears suppression.
        let closedAction = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: false,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: false,
            now: t0.addingTimeInterval(0.3)
        )
        precondition(closedAction == .keepIdle)
        precondition(!policy.suppressStuckOutputAfterMeetingEnd)

        // Next meeting starts audio output directly in Chrome -> immediately tapped!
        let nextMeetingAction = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: true,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: false,
            now: t0.addingTimeInterval(600)
        )
        precondition(nextMeetingAction == .createOrUpdateTap)

        // Case B: Smart meeting-end fires when output already stopped -> still immediate teardown (no 3s wait).
        policy.markMeetingEnded()
        let endAlreadySilent = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: false,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: true,
            now: t0.addingTimeInterval(700)
        )
        precondition(endAlreadySilent == .teardownTap(reason: "meeting ended"))
        policy.didTeardownTap()

        // Case C: Leaked AudioContext never closes, then user navigates into a new Zoom meeting via IsoZoom/CDP.
        policy.markMeetingEnded()
        _ = policy.evaluate(
            hasProcessObjects: true,
            anyRunningOutput: true,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: false,
            now: t0.addingTimeInterval(800)
        )
        precondition(policy.suppressStuckOutputAfterMeetingEnd)
        policy.clearMeetingEndSuppression()
        precondition(
            policy.evaluate(
                hasProcessObjects: true,
                anyRunningOutput: true,
                isRecordingOrStarting: false,
                isSpeaking: false,
                tapCurrentlyActive: false,
                now: t0.addingTimeInterval(801)
            ) == .createOrUpdateTap
        )
    }

    static func testProcessExitImmediateTeardown() {
        var policy = TapLifecyclePolicy(idleTeardownDelay: 3.0)
        let t0 = Date(timeIntervalSince1970: 5_000)

        let exitAction = policy.evaluate(
            hasProcessObjects: false,
            anyRunningOutput: false,
            isRecordingOrStarting: false,
            isSpeaking: false,
            tapCurrentlyActive: true,
            now: t0
        )
        precondition(exitAction == .teardownTap(reason: "target audio processes empty"))
    }
}
