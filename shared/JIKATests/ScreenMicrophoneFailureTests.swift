#if os(iOS)
import AVFAudio
import XCTest
@testable import JIKA

@MainActor
final class ScreenMicrophoneFailureTests: XCTestCase {
    func testHostErrorsAreSpecificAndLegacyCloseAfterAcceptanceDoesNotSuggestUpdating() {
        let reasons: [String: String] = [
            "disabled": L("screen.microphone.host.disabled"),
            "screen": L("screen.microphone.host.screen"),
            "unsupported": L("screen.microphone.os.required"),
            "busy": L("screen.microphone.host.busy"),
            "device": L("screen.microphone.host.failed"),
            "permission": L("screen.microphone.host.permission"),
            "timeout": L("screen.microphone.host.timeout"),
            "stopped": L("screen.microphone.host.stopped")
        ]
        XCTAssertEqual(Set(reasons.values).count, reasons.count)
        for (reason, message) in reasons {
            XCTAssertEqual(ScreenMicrophoneSession.hostMessage(for: reason, accepted: true), message)
        }
        for reason in [nil, "unknown", "defaultInput"] {
            XCTAssertEqual(ScreenMicrophoneSession.hostMessage(for: reason, accepted: false), L("screen.microphone.unavailable"))
            XCTAssertEqual(ScreenMicrophoneSession.hostMessage(for: reason, accepted: true), L("screen.microphone.connection.lost"))
        }
    }

    func testSystemPriorityDiffersFromDictationInterruptionAndAudioReconfiguration() {
        let priority = AVAudioSession.ErrorCode.insufficientPriority.rawValue
        for code in [priority, AVAudioSession.ErrorCode.cannotInterruptOthers.rawValue,
                     AVAudioSession.ErrorCode.siriIsRecording.rawValue] {
            let issue = ScreenMicrophoneSession.captureIssue(for: NSError(domain: NSOSStatusErrorDomain, code: code))
            XCTAssertEqual(issue.reason, "priority")
            XCTAssertEqual(issue.message, L("screen.microphone.priority"))
        }
        let unrelated = ScreenMicrophoneSession.captureIssue(for: NSError(domain: "test", code: priority))
        XCTAssertEqual(unrelated.reason, "other")
        let busy = ScreenMicrophoneSession.captureIssue(for: ScreenMicrophoneCapture.Failure.busy)
        let interrupted = ScreenMicrophoneSession.captureIssue(for: ScreenMicrophoneCapture.Failure.interrupted)
        let configuration = ScreenMicrophoneSession.captureIssue(for: ScreenMicrophoneCapture.Failure.configurationFailed)
        XCTAssertEqual(busy.message, L("screen.microphone.busy"))
        XCTAssertEqual(interrupted.message, L("screen.microphone.interrupted"))
        XCTAssertEqual(configuration.message, L("screen.microphone.configuration.failed"))
        XCTAssertEqual(Set([busy.message, interrupted.message, configuration.message]).count, 3)
    }
}
#endif
