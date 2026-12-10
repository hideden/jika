import SwiftUI
import XCTest
@testable import JIKA

@MainActor
final class HotspotDiagramTests: XCTestCase {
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
