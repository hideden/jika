import SwiftUI

@MainActor
struct BrowserPortSettingsView: View {
    @ObservedObject var tab: RemoteBrowserTab
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var error: String?

    private var typedPort: UInt16? {
        guard !input.isEmpty, input.utf8.allSatisfy({ (48...57).contains($0) }), let port = UInt16(input),
              port > 0, port != tab.portSettingsOrigin?.port, !tab.additionalPorts.contains(port) else { return nil }
        return port
    }

    var body: some View {
        NavigationStack {
            Form {
                if let origin = tab.portSettingsOrigin {
                    if !tab.suggestedPorts.isEmpty {
                        Section("browser.ports.suggested") {
                            ForEach(tab.suggestedPorts, id: \.self) { port in
                                HStack {
                                    Text(verbatim: String(port))
                                    Spacer()
                                    Button("browser.ports.allow") { change(port, allowed: true, on: origin) }
                                        .accessibilityValue(Text(verbatim: String(port)))
                                }
                            }
                        }
                    }
                    Section {
                        HStack {
                            TextField("browser.ports.new", text: $input)
                                #if os(iOS)
                                .keyboardType(.numberPad)
                                #endif
                                .onSubmit { if let typedPort { change(typedPort, allowed: true, on: origin) } }
                            Button("browser.ports.add") {
                                if let typedPort { change(typedPort, allowed: true, on: origin) }
                            }.disabled(typedPort == nil)
                        }
                    } header: { Text(verbatim: origin.authority) }
                    if !tab.additionalPorts.isEmpty {
                        Section("browser.ports.allowed") {
                            ForEach(tab.additionalPorts, id: \.self) { port in
                                HStack {
                                    Text(verbatim: String(port))
                                    Spacer()
                                    Button("browser.ports.remove", role: .destructive) { change(port, allowed: false, on: origin) }
                                        .accessibilityValue(Text(verbatim: String(port)))
                                }
                            }
                        }
                        Button("browser.reload", systemImage: "arrow.clockwise") { tab.reload(); dismiss() }
                    }
                    if let error { Text(verbatim: error).foregroundStyle(.red) }
                } else {
                    Text("browser.ports.inactive")
                }
            }
            .formStyle(.grouped)
            .disabled(tab.updatingPorts)
            .navigationTitle("browser.ports.title")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("action.done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 440, minHeight: 300, idealHeight: 400)
        #else
        .presentationDetents([.medium, .large])
        #endif
    }

    private func change(_ port: UInt16, allowed: Bool, on page: BrowserLoopbackOrigin) {
        error = nil
        Task {
            do {
                try await tab.setPort(port, allowed: allowed, on: page)
                input = ""
            } catch is CancellationError {
            } catch { self.error = error.localizedDescription }
        }
    }
}
