import SwiftUI

@MainActor
struct PhonePushRegistration: View {
    @ObservedObject var model: SessionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PhoneQRExchangeSheet(title: L("pairing.add.mac"), onClose: { dismiss() }) {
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
                        Picker("guest.connection.method", selection: guestMethod) {
                            Text("QR").tag(GuestExchangeMethod.qr)
                            Text("invitation.code.title").tag(GuestExchangeMethod.code)
                            Text("exchange.method.manual").tag(GuestExchangeMethod.manual)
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
            .navigationTitle(guestMethod == nil ? title : L("guest.connect.action"))
            .navigationBarTitleDisplayMode(.inline)
            .presentationDragIndicator(.visible)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.close", action: onClose).accessibilityIdentifier("phone.qr.close")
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
