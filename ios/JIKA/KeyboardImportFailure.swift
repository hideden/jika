import SwiftUI
import UIKit

struct KeyboardImportFailure: Identifiable {
    let id = UUID()
    let fileName: String
    let field: String?
    let reason: String

    init(fileName: String, error: Error) {
        self.fileName = fileName
        let issue = error as? KeyboardValidationIssue
        field = issue?.field
        if case KeyboardLayoutError.filename = error {
            reason = L("keyboard.library.filename")
        } else {
            reason = issue?.reason ?? error.localizedDescription
        }
    }

    var report: String {
        var parts = ["JIKA · " + L("keyboard.library.import.failed"), L("keyboard.library.error.file") + "\n" + fileName]
        if let field { parts.append(L("keyboard.library.error.field") + "\n" + field) }
        parts.append(L("keyboard.library.error.reason") + "\n" + reason)
        return parts.joined(separator: "\n\n")
    }

    @MainActor func copy(to pasteboard: UIPasteboard) {
        pasteboard.string = report
    }
}

extension View {
    func keyboardImportFailureSheet(_ failure: Binding<KeyboardImportFailure?>) -> some View {
        sheet(item: failure) { KeyboardImportFailureView(failure: $0) }
    }
}

private struct KeyboardImportFailureView: View {
    let failure: KeyboardImportFailure
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        detail("keyboard.library.error.file", failure.fileName)
                        if let field = failure.field { detail("keyboard.library.error.field", field, monospaced: true) }
                        detail("keyboard.library.error.reason", failure.reason)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .textSelection(.enabled)
                }
                Button {
                    failure.copy(to: .general)
                    copied = true
                } label: {
                    Label(copied ? "clipboard.copied" : "keyboard.library.error.copy",
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .padding()
                .accessibilityIdentifier("keyboard.library.error.copy")
            }
            .navigationTitle("keyboard.library.import.failed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("action.close") { dismiss() } }
            }
        }
    }

    private func detail(_ label: LocalizedStringKey, _ text: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(verbatim: text).font(monospaced ? .body.monospaced() : .body)
        }
        .accessibilityElement(children: .combine)
    }
}
