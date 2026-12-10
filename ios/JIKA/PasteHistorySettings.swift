import SwiftUI

/// A section for the General settings form.
@MainActor
struct PasteHistorySettingsSection: View {
    @ObservedObject private var history: RemotePasteHistory
    @State private var deleteFailed = false

    init() {
        self.init(history: .shared)
    }

    init(history: RemotePasteHistory) {
        self.history = history
    }

    var body: some View {
        Section {
            Toggle("paste.history.save", isOn: Binding(get: { history.isRecordingEnabled }, set: { enabled in
                do {
                    try history.setRecordingEnabled(enabled)
                    deleteFailed = false
                } catch {
                    // The saved history is still there, so saving stays on. Redraw the switch that was just turned off.
                    deleteFailed = true
                    history.objectWillChange.send()
                }
            }))
            .accessibilityIdentifier("phone.settings.pasteHistory")
        } header: {
            Text("paste.history.title")
        } footer: {
            if deleteFailed {
                Text("paste.history.clear.failed").foregroundStyle(.red)
            } else {
                Text("paste.history.save.hint")
            }
        }
        .listRowBackground(JIKAStyle.surface)
    }
}
