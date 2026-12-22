import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class HotspotDiagramTests: XCTestCase {
    func testOnlyPushWaitingForAnAnswerReportsAPNsAcceptance() {
        let sending = ConnectionProgress(method: .push, usesSTUN: true, stage: .sendingOffer)
        let waiting = ConnectionProgress(method: .push, usesSTUN: true, stage: .waitingForAnswer)
        let accepted = L("connection.progress.push.accepted.hint")
        XCTAssertTrue(accepted.contains("APNs"))
        XCTAssertTrue(accepted.contains(L("connection.method.push.sentence")))
        XCTAssertNotEqual(sending.caption, accepted)
        XCTAssertEqual(waiting.caption, accepted)
        for method in [SessionModel.OutgoingSignalingMethod.signaling, .cloud] {
            XCTAssertNotEqual(ConnectionProgress(method: method, usesSTUN: true, stage: .waitingForAnswer).caption, accepted)
        }
    }

    func testRelayProgressUsesTheRightServiceAcrossExchangeMethods() throws {
        for method in [SessionModel.OutgoingSignalingMethod.signaling, .cloud, .push] {
            let request = ConnectionProgress(method: method, usesSTUN: false, turn: .request)
            let relay = ConnectionProgress(method: method, usesSTUN: true, turn: .connect(nil))
            XCTAssertFalse(request.showsRelay)
            XCTAssertEqual(request.caption, L("turn.connecting"))
            XCTAssertTrue(relay.showsRelay)
            XCTAssertFalse(relay.showsSTUN)
            XCTAssertNotEqual(request.title, relay.title)
            XCTAssertGreaterThanOrEqual(relay.displayStep, request.displayStep)
            var ready = relay
            ready.stage = .connected
            XCTAssertEqual(ready.caption, L("turn.connected"))
            XCTAssertTrue(ready.showsRelay)
        }
    }

    func testAutomaticRelayNeverRestartsConnectionProgress() {
        let direct = ConnectionProgress(method: .signaling, usesSTUN: true, stage: .connecting)
        var previous = direct.displayStep
        for turn in [TURNFallback.request, .connect(nil)] {
            let step = ConnectionProgress(method: .signaling, usesSTUN: true, turn: turn)
            for stage in [ConnectionProgress.Stage.preparing, .gathering, .sendingOffer, .waitingForAnswer,
                          .acknowledged, .receivedAnswer, .connecting] {
                var current = step
                current.stage = stage
                XCTAssertEqual(current.title, step.title)
                XCTAssertEqual(current.caption, step.caption)
                XCTAssertFalse(current.showsSTUN)
                XCTAssertGreaterThanOrEqual(current.displayStep, previous)
                previous = current.displayStep
            }
        }
    }

    func testRelayStepsKeepTheSameHeightAtDifferentWidths() throws {
        for width: CGFloat in [322, 414, 620] {
            var heights = Set<Int>()
            for turn in [TURNFallback.request, .connect(nil)] {
                let state = ConnectionProgress(method: .signaling, usesSTUN: true, stage: .connecting, turn: turn)
                XCTAssertFalse(state.showsSTUN)
                let view = ConnectionProgressDiagram(progress: state, peerName: "Studio Mac").frame(width: width)
                heights.insert(try XCTUnwrap(ImageRenderer(content: view).cgImage).height)
            }
            XCTAssertEqual(heights.count, 1, "\(width): \(heights)")
        }
    }

    func testLocalProgressIgnoresExternalSTUNSettingAtEveryStage() throws {
        let stages: [ConnectionProgress.Stage] = [.discovering, .preparing, .gathering, .sendingOffer,
                                                   .waitingForAnswer, .receivedAnswer, .connecting, .connected]
        for stage in stages {
            let automatic = ConnectionProgress(method: .local(.hotspot), usesSTUN: true, stage: stage)
            let disabled = ConnectionProgress(method: .local(.hotspot), usesSTUN: false, stage: stage)
            XCTAssertFalse(automatic.usesSTUN)
            for service in ["STUN", "iCloud", "APNs"] {
                XCTAssertFalse(automatic.caption.localizedCaseInsensitiveContains(service), "\(stage)")
            }
            // These stages hold a still frame. Sending, receiving, and connecting move the packet.
            if [.discovering, .preparing, .gathering, .waitingForAnswer, .connected].contains(stage) {
                XCTAssertEqual(automatic, disabled)
                let first = try pixels(automatic), second = try pixels(disabled)
                XCTAssertEqual(first.count, second.count)
                // ImageRenderer can round antialiased edges differently on successive draws.
                let changed = zip(first, second).filter { abs(Int($0) - Int($1)) > 8 }.count
                XCTAssertLessThan(changed, first.count / 1000, "\(stage)")
            }
        }
    }

    func testLANDiscoveryAndWaitingDescribeTheActualNetwork() throws {
        for stage: ConnectionProgress.Stage in [.discovering, .gathering, .waitingForAnswer] {
            let local = ConnectionProgress(method: .local(.sameNetwork), usesSTUN: true, stage: stage)
            let hotspot = ConnectionProgress(method: .local(.hotspot), usesSTUN: true, stage: stage)
            XCTAssertFalse(local.usesSTUN)
            XCTAssertEqual(local.serviceName, L("connection.lan.title"))
            XCTAssertNotEqual(local.caption, hotspot.caption)
        }
    }

    func testSelectingFallbackRedrawsTheServiceAndRestoresItsSTUNSetting() throws {
        let local = ConnectionProgress(method: .local(.hotspot), usesSTUN: true, stage: .waitingForAnswer)
        let localPixels = try pixels(local)
        for (method, name) in [(SessionModel.OutgoingSignalingMethod.cloud, "iCloud"), (.push, L("connection.method.push.sentence"))] {
            let fallback = ConnectionProgress(method: method, usesSTUN: true, stage: .waitingForAnswer, fallbackFrom: .hotspot)
            let withoutSTUN = ConnectionProgress(method: method, usesSTUN: false, stage: .waitingForAnswer)
            XCTAssertTrue(fallback.caption.contains(name))
            XCTAssertTrue(fallback.fallbackCaption?.contains(name) == true)
            XCTAssertNil(local.fallbackCaption)
            XCTAssertNil(withoutSTUN.fallbackCaption)
            XCTAssertTrue(fallback.usesSTUN)
            let fallbackPixels = try pixels(fallback)
            XCTAssertNotEqual(localPixels, fallbackPixels)
            XCTAssertNotEqual(try pixels(withoutSTUN), fallbackPixels)
        }
    }

    private func pixels(_ progress: ConnectionProgress) throws -> Data {
        let diagram = ConnectionProgressDiagram(progress: progress, peerName: "Studio Mac")
            .frame(width: 380)
            .environment(\.colorScheme, .light)
        let image = try XCTUnwrap(ImageRenderer(content: diagram).cgImage)
        // Use the upper part of the diagram so captions alone can't make two routes differ.
        let top = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: min(75, image.height))))
        let stride = top.width * 4
        var bytes = Data(count: stride * top.height)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: top.width, height: top.height,
                                                  bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(top, in: CGRect(x: 0, y: 0, width: top.width, height: top.height))
        }
        return bytes
    }
}
