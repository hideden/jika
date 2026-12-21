import SwiftUI

@MainActor
struct SignalQRReader: View {
    @State private var assembler: SignalQR.Assembler
    @State private var message: String?
    @State private var submitted = false
    let registrationScanner: Bool
    let cameraHeight: CGFloat?
    let instruction: String
    let onReceive: (String, SignalQR.Kind) -> Void

    init(kind: SignalQR.Kind, cameraHeight: CGFloat? = nil,
         instruction: String = L("qr.scan.full.code.hint"),
         onReceive: @escaping (String, SignalQR.Kind) -> Void) {
        registrationScanner = kind == .keyRegistration
        _assembler = State(initialValue: SignalQR.Assembler(kind: kind))
        self.cameraHeight = cameraHeight
        self.instruction = instruction
        self.onReceive = onReceive
    }

    var body: some View {
        QRScanner { frame in
            guard !submitted else { return }
            do {
                let token = try registrationScanner ? assembler.addRegistration(frame) : assembler.add(frame)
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
            Text(.qrScanProgress(assembler.receivedCount, assembler.totalCount))
                .font(.callout.monospacedDigit())
        } else if !instruction.isEmpty {
            Text(instruction)
                .font(.callout)
        }
    }
}
