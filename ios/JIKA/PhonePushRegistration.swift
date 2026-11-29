import SwiftUI

@MainActor
struct PhonePushRegistration: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PhoneQRExchangeSheet(title: L("Mac を追加"), onClose: { dismiss() }) {
            PushRegistrationForm(model: model, cameraHeight: 280) { dismiss() }
        }
    }
}

@MainActor
struct PhoneQRExchangeSheet<Content: View>: View {
    let title: String
    let onClose: () -> Void
    @ViewBuilder let content: () -> Content
    @Environment(\.phoneGuestMethod) private var guestMethod

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let guestMethod {
                        Picker("ゲスト接続の方法", selection: guestMethod) {
                            Text("QR").tag(GuestExchangeMethod.qr)
                            Text("招待コード").tag(GuestExchangeMethod.code)
                            Text("手動").tag(GuestExchangeMethod.manual)
                        }
                        .pickerStyle(.segmented)
                    }
                    content()
                }
                .padding(.vertical, 18)
                .padding(.horizontal, 20)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .background(JIKAStyle.canvas)
            .navigationTitle(guestMethod == nil ? title : L("ゲストとして接続"))
            .navigationBarTitleDisplayMode(.inline)
            .presentationDragIndicator(.visible)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる", action: onClose).accessibilityIdentifier("phone.qr.close")
                }
            }
        }
    }
}

@MainActor
struct PhoneInvitationScanner: View {
    let kind: SignalQR.Kind
    let instruction: String
    let onScan: (String) -> Void

    var body: some View {
        SignalQRReader(kind: kind, cameraHeight: 280, instruction: instruction) { value, _ in onScan(value) }
            .multilineTextAlignment(.center)
            .foregroundStyle(JIKAStyle.muted)
    }
}

private struct PhoneGuestMethodKey: EnvironmentKey {
    static let defaultValue: Binding<GuestExchangeMethod>? = nil
}

extension EnvironmentValues {
    var phoneGuestMethod: Binding<GuestExchangeMethod>? {
        get { self[PhoneGuestMethodKey.self] }
        set { self[PhoneGuestMethodKey.self] = newValue }
    }
}
