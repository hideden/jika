import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import os
#if os(iOS)
import Combine
import UIKit
#endif

/// Bounds the work between capture, the WebRTC channel, and presentation.
/// Each guest connection owns its codecs so reference frames cannot cross sessions.
@MainActor
final class GuestVideoSession {
    struct ReceiveCounters {
        var packetBytes: UInt64 = 0
        var presentedFrames: UInt64 = 0
    }

    private(set) var receiveCounters = ReceiveCounters()
    private let transport: Transport
    private let screenID: UUID?
    private let onImage: (CGImage?, GuestCursorMode) -> Void
    private let onFailure: (String) -> Void
    private let viewerCanReceiveScreen: () -> Bool
    private var active = true
    private var generation = 0
    private var encoder: GuestVideoEncoder?
    private var encoderPressure: OSAllocatedUnfairLock<GuestVideoQueuePressure>?
    private var encodingCodec: GuestVideoCodec = .h264
    private var hevcEncodingFailed = false
    private var requestedH264Fallback = false
    private var encodingCursorMode: GuestCursorMode = .embedded
    private var viewerPaused = false
    private var viewerViewport: ScreenVideoViewport?
    private var latestSource: (pixels: CVPixelBuffer, time: CMTime, cursorMode: GuestCursorMode)?
    private var decoder: GuestVideoDecoder?
    private var delivery: Task<Void, Never>?
    private var reset: Task<Void, Never>?
    private var adaptation = GuestVideoAdaptation()
    var encodingProfile: GuestVideoProfile { adaptation.profile }
    private var lastKeyframeRequest: TimeInterval?
    private var pendingKeyframeRequest: Task<Void, Never>?
    private var decoderSuspended = false
    var onDecodedCodec: ((GuestVideoCodec?) -> Void)?
    #if os(iOS)
    var onRemoteVideoReset: (() -> Void)?
    private var viewerLifecycle = Set<AnyCancellable>()
    private var foregroundRefresh: Task<Void, Never>?
    private var viewerActivityUpdate: Task<Void, Never>?
    #endif

    init(transport: Transport, isHost: Bool, screenID: UUID? = nil,
         viewerCanReceiveScreen: @escaping () -> Bool = { true },
         onImage: @escaping (CGImage?, GuestCursorMode) -> Void, onFailure: @escaping (String) -> Void) {
        self.transport = transport
        self.screenID = screenID
        self.onImage = onImage
        self.onFailure = onFailure
        self.viewerCanReceiveScreen = viewerCanReceiveScreen
        if isHost {
            viewerPaused = transport.guestVideoViewerPaused
            encodingCodec = transport.requestedVideoCodec
            transport.onGuestVideoCodecRequested = { [weak self] codec in self?.selectEncodingCodec(codec) }
            transport.onGuestVideoViewerPaused = { [weak self] paused in self?.setViewerPaused(paused) }
            transport.onGuestVideoKeyframeRequested = { [weak self] in self?.requestKeyframe() }
        } else {
            #if os(iOS)
            observeViewerActivity()
            #endif
            if !decoderSuspended { startDecoder() }
            transport.onGuestVideoReset = { [weak self] in
                guard let self, self.active else { return }
                #if os(iOS)
                self.onRemoteVideoReset?()
                #endif
                self.invalidateCodec()
                self.onImage(nil, .embedded)
                self.onDecodedCodec?(nil)
                if !self.decoderSuspended { self.startDecoder() }
            }
        }
    }

    #if os(iOS)
    private func observeViewerActivity() {
        if UIApplication.shared.applicationState == .background { suspendViewer() }
        let notifications = NotificationCenter.default
        notifications.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.suspendViewer() }
            .store(in: &viewerLifecycle)
        notifications.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.resumeViewer() }
            .store(in: &viewerLifecycle)
    }

    private func suspendViewer() {
        guard active, !decoderSuspended else { return }
        decoderSuspended = true
        reportViewerActivity()
        transport.onGuestVideoPacket = nil
        invalidateCodec()
        onImage(nil, .embedded)
        onDecodedCodec?(nil)
    }

    private func resumeViewer() {
        guard active, decoderSuspended else { return }
        decoderSuspended = false
        startDecoder()
        reportViewerActivity()
        let attempt = generation
        // The host can replay the last captured frame even when its desktop is still.
        // Retry briefly if the first request races ICE recovery or keyframe throttling.
        foregroundRefresh = Task { [weak self] in
            for delay in [Duration.zero, .milliseconds(400), .seconds(1), .seconds(2)] {
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, self.active, self.generation == attempt, self.viewerCanReceiveScreen() else { return }
                try? await self.transport.requestGuestVideoKeyframe(screenID: self.screenID)
            }
        }
    }

    private func reportViewerActivity() {
        let previous = viewerActivityUpdate
        previous?.cancel()
        let paused = decoderSuspended
        viewerActivityUpdate = Task { [weak self] in
            await previous?.value
            // WebKit may still be resuming when UIKit first reports the foreground.
            // A keyframe request alone cannot restart a host whose viewer is paused.
            let delays: [Duration] = paused ? [.zero] : [.zero, .milliseconds(400), .seconds(1), .seconds(2)]
            for delay in delays {
                if delay > .zero {
                    do { try await Task.sleep(for: delay) } catch { return }
                }
                guard let self, self.active, !Task.isCancelled, self.decoderSuspended == paused else { return }
                if (try? await self.transport.setGuestVideoViewerPaused(paused, screenID: self.screenID)) != nil { return }
            }
        }
    }
    #endif

    private func setViewerPaused(_ paused: Bool) {
        guard active, viewerPaused != paused else { return }
        viewerPaused = paused
        if paused {
            invalidateCodec()
        } else if let frame = latestSource {
            // A still desktop may have produced no new source frame since suspension.
            // Start a fresh encoder so the receiver can immediately decode the latest image.
            encode(frame.pixels, at: frame.time, cursorMode: frame.cursorMode)
        }
    }

    func encode(_ pixels: CVPixelBuffer, at time: CMTime, cursorMode: GuestCursorMode = .embedded) {
        guard active else { return }
        latestSource = (pixels, time, cursorMode)
        guard !viewerPaused else { return }
        if cursorMode != encodingCursorMode {
            invalidateCodec()
            encodingCursorMode = cursorMode
        }
        if encoder == nil { startEncoder() }
        encoder?.encode(pixels, at: time)
    }

    func setPreference(_ preference: ScreenVideoPreference) {
        guard active, adaptation.preference != preference else { return }
        adaptation.setPreference(preference)
        applyEncoderProfile()
    }

    func setViewerViewport(_ viewport: ScreenVideoViewport?) {
        guard active, viewerViewport != viewport else { return }
        viewerViewport = viewport
        encoder?.setViewerViewport(viewport)
    }

    private func selectEncodingCodec(_ requested: GuestVideoCodec) {
        let codec = hevcEncodingFailed ? .h264 : requested
        guard active, codec != encodingCodec else { return }
        encodingCodec = codec
        invalidateCodec()
        // A fresh stream starts with an independently decodable picture, even on an idle desktop.
        if let frame = latestSource { encode(frame.pixels, at: frame.time, cursorMode: frame.cursorMode) }
    }

    private func applyEncoderProfile() {
        let profile = adaptation.profile
        encoderPressure?.withLock { $0 = GuestVideoQueuePressure(window: profile.pressureWindow) }
        encoder?.setProfile(profile)
    }

    func suspendCapture() {
        guard active, encoder != nil || latestSource != nil else { return }
        latestSource = nil
        invalidateCodec()
        let previous = reset
        reset = Task { [weak self] in
            await previous?.value
            guard let self, self.active, !Task.isCancelled else { return }
            do { try await self.transport.resetGuestVideo(screenID: self.screenID) }
            catch { if self.active { self.onFailure(error.localizedDescription) } }
        }
    }

    private func startEncoder() {
        let attempt = generation
        // Encoder callbacks never wait on WebKit. Sequence gaps trigger IDR recovery.
        let (packets, writer) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(3))
        let queuePressure = OSAllocatedUnfairLock(initialState: GuestVideoQueuePressure(window: adaptation.profile.pressureWindow))
        encoderPressure = queuePressure
        let codec = encodingCodec
        encoder = GuestVideoEncoder(codec: codec, cursorMode: encodingCursorMode, onPacket: { packet in
            if case .dropped = writer.yield(packet) {
                queuePressure.withLock { $0.recordDrop(at: ProcessInfo.processInfo.systemUptime) }
            }
        }, onError: { [weak self] error in
            Task { @MainActor in
                guard let self, self.active, self.generation == attempt else { return }
                if codec == .hevc {
                    self.hevcEncodingFailed = true
                    self.selectEncodingCodec(.h264)
                } else {
                    self.onFailure(error.localizedDescription)
                }
            }
        })
        encoder?.setProfile(adaptation.profile)
        encoder?.setViewerViewport(viewerViewport)
        let pendingReset = reset
        delivery = Task { [weak self] in
            await pendingReset?.value
            for await packet in packets {
                guard let self, self.active, self.generation == attempt, !Task.isCancelled else { return }
                do {
                    let result = try await self.transport.sendGuestVideoPacket(packet, screenID: self.screenID)
                    guard self.active, self.generation == attempt else { return }
                    // WebKit itself can fall behind before the network send buffer fills.
                    // Count an actual eviction as pressure; silence from a still desktop is normal.
                    let now = ProcessInfo.processInfo.systemUptime
                    let pressure = queuePressure.withLock { $0.consume(at: now) }
                    if self.adaptation.recordDelivery(result, at: now, queuePressure: pressure) != nil {
                        self.applyEncoderProfile()
                    }
                    if result != .delivered { self.requestKeyframe() }
                } catch {
                    if self.active, self.generation == attempt { self.onFailure(error.localizedDescription) }
                    return
                }
            }
        }
    }

    private func requestKeyframe() {
        guard active, let encoder, pendingKeyframeRequest == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = lastKeyframeRequest {
            let delay = max(0.15, adaptation.profile.frameInterval) - (now - previous)
            if delay > 0 {
                // Coalesce requests during a burst. Dropping this last retry
                // would leave a stationary, congested desktop waiting forever.
                pendingKeyframeRequest = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    self.pendingKeyframeRequest = nil
                    self.requestKeyframe()
                }
                return
            }
        }
        lastKeyframeRequest = now
        encoder.forceKeyFrame()
    }

    private func startDecoder() {
        let attempt = generation
        let (images, writer) = AsyncStream<(CGImage, GuestCursorMode, GuestVideoCodec)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        decoder = GuestVideoDecoder(onImage: { writer.yield(($0, $1, $2)) }, onNeedsKeyFrame: { [weak self] in
            Task { @MainActor in
                guard let self, self.active, self.generation == attempt, self.viewerCanReceiveScreen() else { return }
                try? await self.transport.requestGuestVideoKeyframe(screenID: self.screenID)
            }
        }, onHEVCUnavailable: { [weak self] in
            Task { @MainActor in
                guard let self, self.active, self.generation == attempt, !self.requestedH264Fallback else { return }
                self.requestedH264Fallback = true
                do { try await self.transport.setGuestVideoCodec(.h264, screenID: self.screenID) }
                catch { if self.active && !Task.isCancelled { self.onFailure(error.localizedDescription) } }
            }
        })
        transport.onGuestVideoPacket = { [weak self] packet in
            guard let self, self.active, self.generation == attempt else { return }
            self.receiveCounters.packetBytes += UInt64(packet.count)
            self.decoder?.decode(packet)
        }
        delivery = Task { [weak self] in
            for await (image, cursorMode, codec) in images {
                guard let self, self.active, self.generation == attempt, !Task.isCancelled else { return }
                guard self.viewerCanReceiveScreen() else { continue }
                #if os(iOS)
                self.foregroundRefresh?.cancel()
                self.foregroundRefresh = nil
                #endif
                self.receiveCounters.presentedFrames += 1
                self.onImage(image, cursorMode)
                self.onDecodedCodec?(codec)
            }
        }
    }

    private func invalidateCodec() {
        generation += 1
        delivery?.cancel()
        delivery = nil
        encoder?.finish()
        encoder = nil
        encoderPressure = nil
        decoder?.reset()
        decoder = nil
        pendingKeyframeRequest?.cancel()
        pendingKeyframeRequest = nil
        lastKeyframeRequest = nil
        #if os(iOS)
        foregroundRefresh?.cancel()
        foregroundRefresh = nil
        #endif
    }

    func stop() {
        active = false
        latestSource = nil
        #if os(iOS)
        viewerActivityUpdate?.cancel()
        viewerActivityUpdate = nil
        viewerLifecycle.removeAll()
        #endif
        invalidateCodec()
        onDecodedCodec?(nil)
        reset?.cancel()
        reset = nil
        transport.onGuestVideoPacket = nil
        transport.onGuestVideoReset = nil
        transport.onGuestVideoKeyframeRequested = nil
        transport.onGuestVideoCodecRequested = nil
        transport.onGuestVideoViewerPaused = nil
    }
}
