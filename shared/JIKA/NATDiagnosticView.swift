import SwiftUI

struct NATDiagnosticButton: View {
    var settings = false
    @State private var presented = false

    var body: some View {
        Button {
            presented = true
        } label: {
            HStack(spacing: 9) {
                Label("nat.title", systemImage: "network")
                if settings {
                    Spacer()
                    Image(systemName: "chevron.forward").font(.caption.bold()).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(JIKAStyle.accentText)
        .accessibilityIdentifier("connection.nat.open")
        .sheet(isPresented: $presented) { NATDiagnosticView() }
    }
}

@MainActor
struct NATDiagnosticView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @State private var runID: UUID?
    @State private var stage = NATDiagnosis.Stage.ipv4
    @State private var checkGateway = false
    @State private var checkedGateway = false
    @State private var report: NATDiagnosis?
    @State private var comparing = false

    init(report: NATDiagnosis? = nil) {
        _report = State(initialValue: report)
    }

    var body: some View {
        NavigationStack {
            Group {
                if comparing {
                    NATComparisonPage(code: report?.code, language: locale.language.languageCode == .japanese ? "ja" : "en")
                } else {
                    diagnosis
                }
            }
            .navigationTitle(comparing ? Text("nat.compare") : Text("nat.title"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if comparing {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { comparing = false } label: { Label("action.back", systemImage: "chevron.backward") }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.close") { runID = nil; dismiss() }
                        .accessibilityIdentifier("connection.nat.close")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 660, minHeight: 440, idealHeight: 640)
        #endif
        .tint(JIKAStyle.accentText)
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { runID = nil }
        }
        .task(id: runID) {
            guard let id = runID else { return }
            let result = await NATProbe.run(includeGateway: checkGateway) { next in
                Task { @MainActor in
                    if id == runID { stage = next }
                }
            }
            guard !Task.isCancelled, id == runID else { return }
            checkedGateway = checkGateway
            report = result
            runID = nil
        }
    }

    private var diagnosis: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let report {
                    summary(report)
                    if !report.routeChanged {
                        share(report)
                        measurements(report)
                    }
                }
                if runID != nil {
                    progress
                } else {
                    controls
                }
                if report == nil && runID == nil { compareButton }
            }
            .frame(maxWidth: 580)
            .padding(18)
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(JIKAStyle.ink)
        .background(JIKAStyle.canvas)
        .accessibilityIdentifier("connection.nat.diagnosis")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            if report == nil {
                path
                Text("nat.intro").font(.title3.bold())
                Text("nat.description").font(.callout).foregroundStyle(JIKAStyle.muted)
                Divider()
            }
            Toggle("nat.router.option", isOn: $checkGateway)
                .toggleStyle(.switch)
                .accessibilityIdentifier("connection.nat.includeGateway")
            Text("nat.router.hint").font(.footnote).foregroundStyle(JIKAStyle.muted)
            Button {
                report = nil
                stage = .ipv4
                runID = UUID()
            } label: {
                Label {
                    if report == nil { Text("nat.start") } else { Text("nat.repeat") }
                } icon: {
                    Image(systemName: report == nil ? "waveform.path.ecg" : "arrow.clockwise")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(JIKAPrimaryButtonStyle())
            .accessibilityIdentifier("connection.nat.start")
            Text("nat.privacy").font(.footnote).foregroundStyle(JIKAStyle.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .natSurface()
    }

    private var path: some View {
        HStack(spacing: 8) {
            #if os(macOS)
            Image(systemName: "laptopcomputer")
            #else
            Image(systemName: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")
            #endif
            wire
            Image(systemName: "wifi.router")
            wire
            Image(systemName: "globe")
        }
        .foregroundStyle(JIKAStyle.accentText)
        .font(.system(size: 26, weight: .medium))
        .frame(maxWidth: 340)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .accessibilityHidden(true)
    }

    private var wire: some View {
        HStack(spacing: 0) {
            Circle().frame(width: 5, height: 5)
            Rectangle().frame(height: 1.5)
            Circle().frame(width: 5, height: 5)
        }
        .opacity(0.5)
    }

    private var progress: some View {
        VStack(spacing: 18) {
            path
            ProgressView()
            Text(stage.title).font(.headline)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("connection.nat.stage")
            Text("nat.progress.hint").font(.footnote).foregroundStyle(JIKAStyle.muted)
            Button("action.cancel") { runID = nil }.buttonStyle(JIKASecondaryButtonStyle())
                .accessibilityIdentifier("connection.nat.cancel")
        }
        .frame(maxWidth: .infinity)
        .natSurface()
    }

    private func summary(_ result: NATDiagnosis) -> some View {
        let heading = result.summary.heading
        return VStack(alignment: .leading, spacing: 9) {
            Label {
                Text(heading.0).font(.title3.bold())
            } icon: {
                Image(systemName: heading.1).foregroundStyle(heading.2)
            }
            Text(result.summary.hint).font(.callout).foregroundStyle(JIKAStyle.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("connection.nat.summary")
        .natSurface()
    }

    private func share(_ result: NATDiagnosis) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("nat.code").font(.subheadline.weight(.medium)).foregroundStyle(JIKAStyle.muted)
            ViewThatFits(in: .horizontal) {
                HStack { code(result); Spacer(); copy(result) }
                VStack(alignment: .leading, spacing: 10) { code(result); copy(result) }
            }
            Text("nat.share.hint").font(.footnote).foregroundStyle(JIKAStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
            compareButton
        }
        .natSurface()
    }

    private func code(_ result: NATDiagnosis) -> some View {
        Text(verbatim: result.code)
            .font(.headline.monospaced()).foregroundStyle(JIKAStyle.accentText)
            .textSelection(.enabled)
            .accessibilityIdentifier("connection.nat.code")
    }

    private func copy(_ result: NATDiagnosis) -> some View {
        CopyButton(title: L("action.copy"), value: result.code)
            .accessibilityIdentifier("connection.nat.copy")
    }

    private var compareButton: some View {
        Button { comparing = true } label: {
            Label("nat.compare", systemImage: "arrow.left.arrow.right")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(JIKASecondaryButtonStyle())
        .accessibilityIdentifier("connection.nat.compare")
    }

    private func measurements(_ result: NATDiagnosis) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("nat.details").font(.headline)
            LabeledContent("nat.ipvfour") { status(result.ipv4) }
            LabeledContent("nat.ipvsix") { status(result.ipv6) }
            if result.ipv4 {
                Divider()
                metric("nat.mapping", code: result.mapping.rawValue, explanation: result.mapping.explanation)
                Divider()
                metric("nat.filtering", code: result.filtering.rawValue, explanation: result.filtering.explanation)
            }
            if let router = result.gateway {
                Divider()
                Text("nat.gateway").font(.headline)
                LabeledContent { status(router.upnp) } label: { Text(verbatim: "UPnP IGD") }
                LabeledContent { status(router.pcp) } label: { Text(verbatim: "PCP") }
                LabeledContent { status(router.natPMP) } label: { Text(verbatim: "NAT-PMP") }
                if router.differentWAN {
                    Text("nat.gateway.mismatch").font(.footnote).foregroundStyle(JIKAStyle.warning)
                }
                Text("nat.gateway.detail").font(.footnote).foregroundStyle(JIKAStyle.muted)
            } else if checkedGateway {
                Text("nat.gateway.unknown").font(.footnote).foregroundStyle(JIKAStyle.muted)
            }
            Text("nat.snapshot").font(.footnote).foregroundStyle(JIKAStyle.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
        .natSurface()
    }

    private func status(_ replied: Bool) -> some View {
        Group {
            if replied { Text("nat.responded") } else { Text("nat.unconfirmed") }
        }
        .foregroundStyle(replied ? JIKAStyle.accentText : JIKAStyle.muted)
    }

    private func metric(_ label: LocalizedStringKey, code: String, explanation: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent(label) {
                if code == "X" { Text("nat.unknown") } else { Text(verbatim: code).font(.body.monospaced().bold()) }
            }
            Text(explanation).font(.footnote).foregroundStyle(JIKAStyle.muted)
        }
    }
}

private extension View {
    func natSurface() -> some View {
        self.frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: JIKAStyle.cardRadius).strokeBorder(JIKAStyle.separator))
    }
}

private extension NATDiagnosis.Stage {
    var title: LocalizedStringKey {
        switch self {
        case .ipv4: "nat.stage.vfour"
        case .mapping: "nat.stage.mapping"
        case .filtering: "nat.stage.filter"
        case .ipv6: "nat.stage.vsix"
        case .gateway: "nat.stage.router"
        }
    }
}

private extension NATDiagnosis.Summary {
    var heading: (LocalizedStringKey, String, Color) {
        switch self {
        case .open: ("nat.summary.open", "checkmark.circle.fill", JIKAStyle.accentText)
        case .addressOnly: ("nat.summary.address", "arrow.left.arrow.right.circle.fill", JIKAStyle.accentText)
        case .strict: ("nat.summary.strict", "line.3.horizontal.decrease.circle", JIKAStyle.warning)
        case .varies: ("nat.summary.varies", "arrow.triangle.branch", JIKAStyle.warning)
        case .partial: ("nat.summary.partial", "questionmark.circle", JIKAStyle.muted)
        case .v6Only: ("nat.summary.vsix", "globe", JIKAStyle.accentText)
        case .noResponse: ("nat.summary.none", "exclamationmark.circle", JIKAStyle.warning)
        case .changed: ("nat.summary.changed", "arrow.clockwise", JIKAStyle.warning)
        }
    }

    var hint: LocalizedStringKey {
        switch self {
        case .open: "nat.hint.open"
        case .addressOnly: "nat.hint.address"
        case .strict: "nat.hint.strict"
        case .varies: "nat.hint.varies"
        case .partial: "nat.hint.partial"
        case .v6Only: "nat.hint.vsix"
        case .noResponse: "nat.hint.none"
        case .changed: "nat.hint.changed"
        }
    }
}

private extension NATDiagnosis.Mapping {
    var explanation: LocalizedStringKey {
        switch self {
        case .independent: "nat.mapping.independent"
        case .address: "nat.mapping.address"
        case .addressPort: "nat.mapping.port"
        case .dependent: "nat.mapping.dependent"
        case .differentIPs: "nat.mapping.ips"
        case .unknown: "nat.mapping.unknown"
        }
    }
}

private extension NATDiagnosis.Filtering {
    var explanation: LocalizedStringKey {
        switch self {
        case .independent: "nat.filtering.independent"
        case .address: "nat.filtering.address"
        case .addressPort: "nat.filtering.port"
        case .unknown: "nat.filtering.unknown"
        }
    }
}
