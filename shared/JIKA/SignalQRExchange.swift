import SwiftUI

@MainActor
struct SignalQRReader: View {
    @State private var assembler: SignalQR.Assembler
    @State private var message: String?
    @State private var submitted = false
    let cameraHeight: CGFloat?
    let instruction: String
    let onReceive: (String, SignalQR.Kind) -> Void

    init(kind: SignalQR.Kind, cameraHeight: CGFloat? = nil,
         instruction: String = L("相手の画面の QR 全体をカメラに映してください。"),
         onReceive: @escaping (String, SignalQR.Kind) -> Void) {
        _assembler = State(initialValue: SignalQR.Assembler(kind: kind))
        self.cameraHeight = cameraHeight
        self.instruction = instruction
        self.onReceive = onReceive
    }

    var body: some View {
        QRScanner { frame in
            guard !submitted else { return }
            do {
                let token = try assembler.add(frame)
                message = nil
                if let token {
                    submitted = true
                    onReceive(token, assembler.kind)
                }
            } catch {
                message = error.localizedDescription
            }
        }
        #if os(iOS)
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 28))
        .frame(maxWidth: cameraHeight, maxHeight: cameraHeight)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone.qr.preview")
        .frame(maxWidth: .infinity, alignment: .center)
        #else
        .frame(height: cameraHeight)
        .clipShape(RoundedRectangle(cornerRadius: 15))
        #endif
        if let message {
            Text(message).foregroundStyle(JIKAStyle.danger).font(.callout)
        } else if assembler.totalCount > 0 {
            Text("読み取り済み \(assembler.receivedCount) / \(assembler.totalCount)")
                .font(.callout.monospacedDigit())
        } else if !instruction.isEmpty {
            Text(instruction)
                .font(.callout)
        }
    }
}
