import Combine
import CoreGraphics

/// One still from the viewer, scoped to its authorized connection.
@MainActor
final class ScreenThumbnailStore: ObservableObject {
    struct Snapshot: Sendable {
        let image: CGImage
        let sourceWidth: Int
        let sourceHeight: Int
    }

    @Published private(set) var snapshot: Snapshot?
    private var rendering: Task<Void, Never>?

    func capture(_ image: CGImage) {
        rendering?.cancel()
        rendering = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled, let still = Self.downsample(image) else { return }
            await self?.publish(still)
        }
    }

    func clear() {
        rendering?.cancel()
        rendering = nil
        if snapshot != nil { snapshot = nil }
    }

    private func publish(_ still: Snapshot) {
        guard !Task.isCancelled else { return }
        snapshot = still
        rendering = nil
    }

    private nonisolated static func downsample(_ source: CGImage) -> Snapshot? {
        let scale = min(1, 640 / Double(max(source.width, source.height)))
        let width = max(1, Int((Double(source.width) * scale).rounded()))
        let height = max(1, Int((Double(source.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }
        return Snapshot(image: image, sourceWidth: source.width, sourceHeight: source.height)
    }
}
