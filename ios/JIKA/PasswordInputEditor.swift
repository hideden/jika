import SwiftUI
import UIKit

@MainActor
struct PasswordInputEditor: View {
    let onCancel: () -> Void
    let onSend: (String) -> Bool

    @State private var text = ""
    @State private var sendFailed = false
    @State private var position = CGPoint(x: 0.5, y: 0.08)
    @State private var measuredPanelHeight: CGFloat = 0
    @GestureState private var drag = CGSize.zero
    private var panelSize = DraftPanelSize()

    static func accepts(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy {
            $0.properties.generalCategory != .control && !CharacterSet.newlines.contains($0)
        }
    }

    var body: some View {
        GeometryReader { region in
            let margin: CGFloat = 8
            let width = max(0, min(280, region.size.width - 2 * margin))
            let panelHeight = max(panelSize.baseHeight, measuredPanelHeight)
            let height = max(0, min(panelHeight, region.size.height - 2 * margin))
            let travel = CGSize(width: max(0, region.size.width - width - 2 * margin),
                                height: max(0, region.size.height - height - 2 * margin))
            ZStack(alignment: .topLeading) {
                // Keep the remote view visible while local edits own the input.
                Color.clear.contentShape(Rectangle()).onTapGesture {}
                    .accessibilityHidden(true)
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 3) {
                            Button {
                                text = ""
                                onCancel()
                            } label: {
                                Image(systemName: "xmark").font(.body.weight(.medium)).foregroundStyle(.secondary)
                                    .frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("action.close")
                            .accessibilityIdentifier("password.input.cancel")

                            HStack(spacing: 0) {
                                Image(systemName: "line.3.horizontal")
                                    .font(.caption2).foregroundStyle(.secondary)
                                    .frame(width: 24, height: panelSize.fieldHeight)
                                    .contentShape(Rectangle())
                                    .gesture(moveGesture(within: travel))
                                    .accessibilityHidden(true)
                                HelperTextField(text: Binding(get: { text }, set: { edited in
                                    text = edited
                                    sendFailed = false
                                }))
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .privacySensitive()
                            }
                            .padding(.trailing, 6)
                            .frame(height: panelSize.fieldHeight)
                            .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                            DraftSubmitButton(identifier: "password.input.send", title: L("action.send"), action: send)
                                .frame(width: 44, height: 44)
                                .disabled(!Self.accepts(text))
                        }
                        if sendFailed {
                            Text("keyboard.password.input.unavailable")
                                .font(.footnote).foregroundStyle(JIKAStyle.danger).padding(.horizontal, 7)
                        } else if !text.isEmpty && !Self.accepts(text) {
                            Text("keyboard.password.input.invalid")
                                .font(.footnote).foregroundStyle(JIKAStyle.danger).padding(.horizontal, 7)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, panelSize.verticalInset)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredPanelHeight = $0 }
                }
                .scrollDisabled(panelHeight <= height)
                .scrollDismissesKeyboard(.never)
                .buttonStyle(.plain)
                .frame(width: width, height: height)
                .modifier(DraftPanelGlass())
                .accessibilityAddTraits(.isModal)
                .offset(x: margin + min(travel.width, max(0, position.x * travel.width + drag.width)),
                        y: margin + min(travel.height, max(0, position.y * travel.height + drag.height)))
            }
        }
        .onDisappear { text = "" }
    }

    private func moveGesture(within travel: CGSize) -> some Gesture {
        DragGesture(coordinateSpace: .global)
            .updating($drag) { value, state, _ in state = value.translation }
            .onEnded { value in
                if travel.width > 0 { position.x = min(1, max(0, position.x + value.translation.width / travel.width)) }
                if travel.height > 0 { position.y = min(1, max(0, position.y + value.translation.height / travel.height)) }
            }
    }

    private func send() {
        guard Self.accepts(text) else { return }
        if onSend(text) { text = "" }
        else { sendFailed = true }
    }
}

private struct HelperTextField: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.font = .preferredFont(forTextStyle: .callout)
        field.adjustsFontForContentSizeCategory = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.textContentType = .password
        field.isSecureTextEntry = false
        field.placeholder = L("keyboard.password.input.field")
        field.accessibilityLabel = L("keyboard.password.input")
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.autocapitalizationType = .none
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.inlinePredictionType = .no
        field.returnKeyType = .done
        field.accessibilityIdentifier = "password.input.field"
        field.accessibilityHint = L("keyboard.password.input.hint")
        field.delegate = field
        field.addAction(UIAction { [weak field] _ in
            guard let field else { return }
            text = field.text ?? ""
        }, for: .editingChanged)
        return field
    }

    func updateUIView(_ field: Field, context: Context) {
        if field.text != text && field.markedTextRange == nil { field.text = text }
    }

    static func dismantleUIView(_ field: Field, coordinator: ()) {
        field.delegate = nil
        field.resignFirstResponder()
        field.text = nil
    }

    final class Field: UITextField, UITextFieldDelegate {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            Task { @MainActor [weak self] in
                guard let self, window != nil else { return }
                becomeFirstResponder()
            }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool { false }
    }
}
