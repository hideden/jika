import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

enum SignalQRImage {
    private static let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

    /// The raster uses one opaque pixel per module, including a white quiet zone.
    static func make(frame: String) -> CGImage? {
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(frame.utf8)
        generator.correctionLevel = "M"
        guard let code = generator.outputImage else { return nil }
        let bounds = code.extent.insetBy(dx: -4, dy: -4)
        let white = CIImage(color: .white).cropped(to: bounds)
        return context.createCGImage(code.composited(over: white), from: bounds)
    }
}

struct SignalQRDisplay: View {
    #if os(macOS)
    static let maximumSide: CGFloat = 448
    #else
    static let maximumSide: CGFloat = 320
    #endif

    let token: String
    let kind: SignalQR.Kind

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?
    @State private var part = 0
    @State private var total = 0
    @State private var error: String?

    var body: some View {
        VStack(alignment: .center, spacing: 6) {
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if let image {
                Color.white
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        GeometryReader { geometry in
                            // Round down to whole physical pixels so that edges stay sharp.
                            let modules = CGFloat(image.width)
                            let side = min(geometry.size.width, geometry.size.height)
                            let pixelsPerModule = floor(side * displayScale / modules)
                            let size = pixelsPerModule > 0 ? modules * pixelsPerModule / displayScale : side
                            Image(decorative: image, scale: 1)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: size, height: size)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .padding(6)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: Self.maximumSide, maxHeight: Self.maximumSide)
                    .accessibilityLabel("\(kind.title) の QR コード")
                if total > 1 {
                    Text("QR \(part) / \(total) · カメラを向けたままお待ちください")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
                    .accessibilityLabel("QR コードを準備中")
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: token) { await displayFrames() }
    }

    @MainActor
    private func displayFrames() async {
        image = nil
        error = nil
        do {
            let frames = try SignalQR.frames(for: token, kind: kind)
            total = frames.count
            var index = 0
            while !Task.isCancelled && !frames.isEmpty {
                guard let next = SignalQRImage.make(frame: frames[index]) else {
                    error = L("QR コードを表示できません。接続コードをコピーしてください。")
                    return
                }
                image = next
                part = index + 1
                guard frames.count > 1 else { return }
                try await Task.sleep(for: .milliseconds(550))
                index = (index + 1) % frames.count
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}
