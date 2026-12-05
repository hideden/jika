import CloudKit
import SwiftUI

@MainActor
struct CloudDeviceDirectorySettings: View {
    @ObservedObject var model: SessionModel
    @State private var showingDirectory = false

    var body: some View {
        Section {
            Button {
                showingDirectory = true
            } label: {
                Label("cloud.directory.title", systemImage: "icloud")
            }
            .accessibilityIdentifier("settings.cloudDirectory")
            .disabled(!ConnectionRoute.icloud.isEnabled(in: model.cloudPreferences))
        }
        .sheet(isPresented: $showingDirectory) {
            CloudDeviceDirectorySheet(model: model)
        }
        .onChange(of: ConnectionRoute.icloud.isEnabled(in: model.cloudPreferences)) { _, enabled in
            if !enabled { showingDirectory = false }
        }
    }
}

@MainActor
private struct CloudDeviceDirectorySheet: View {
    let model: SessionModel
    @Environment(\.dismiss) private var dismiss
    @State private var accountRevision = 0

    var body: some View {
        NavigationStack {
            CloudDeviceDirectoryList(model: model)
                .id(accountRevision)
                .navigationTitle("cloud.directory.title")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("action.done") { dismiss() }
                    }
                }
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
            accountRevision += 1
        }
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 320, idealHeight: 420)
        #endif
    }
}

@MainActor
private struct CloudDeviceDirectoryList: View {
    @ObservedObject var model: SessionModel
    @State private var directory = CloudPersonalDeviceDirectory()
    @State private var devices: [PersonalDevice] = []
    @State private var selected: PersonalDevice?
    @State private var busy = false
    @State private var loaded = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            if let errorMessage {
                Text(verbatim: errorMessage).foregroundStyle(JIKAStyle.danger)
            } else if loaded && devices.isEmpty {
                Text("cloud.directory.empty").foregroundStyle(.secondary)
            }
            ForEach(devices) { device in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: device.name).font(.headline)
                        if device.id == model.ownFingerprint {
                            Text(verbatim: DeviceConnectionDiagram.localDeviceLabel)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text(verbatim: groupedFingerprint(device.id))
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button(role: .destructive) { selected = device } label: {
                        Label("cloud.directory.remove", systemImage: "trash")
                            .labelStyle(.iconOnly)
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityHint(Text(verbatim: device.name + ", " + groupedFingerprint(device.id)))
                    .disabled(busy)
                }
            }
        }
        .overlay {
            if busy && devices.isEmpty { ProgressView() }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    Task { await update() }
                } label: {
                    Label("device.refresh", systemImage: "arrow.clockwise")
                }
                .disabled(busy)
            }
        }
        .task { await update() }
        .alert(item: $selected) { device in
            let message = [device.name, groupedFingerprint(device.id), L("cloud.directory.remove.hint")]
                .joined(separator: "\n\n")
            return Alert(title: Text("cloud.directory.remove.confirm"), message: Text(verbatim: message),
                         primaryButton: .destructive(Text("cloud.directory.remove")) {
                             Task { await update(removing: device.id) }
                         }, secondaryButton: .cancel(Text("action.cancel")))
        }
    }

    private func update(removing fingerprint: String? = nil) async {
        guard !busy, ConnectionRoute.icloud.isEnabled(in: model.cloudPreferences) else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let roster: [PersonalDevice]
            if let fingerprint {
                roster = try await directory.removeDevice(fingerprint: fingerprint)
                model.refreshPersonalDevices()
            } else {
                roster = try await directory.devices()
            }
            devices = roster.sorted {
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
            loaded = true
        } catch {
            guard !Task.isCancelled else { return }
            devices = []
            loaded = false
            errorMessage = error.localizedDescription
        }
    }
}
