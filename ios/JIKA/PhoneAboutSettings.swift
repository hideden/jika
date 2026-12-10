import SwiftUI

/// The "Support" and "About" sections that close the settings root.
@MainActor
struct PhoneAboutSettings: View {
    @Environment(\.locale) private var locale

    var body: some View {
        Section {
            PhoneWebLink(title: "about.support", symbol: "questionmark.circle", destination: JIKALinks.docs(for: locale))
                .accessibilityIdentifier("phone.settings.support")
            NavigationLink {
                DebugLogView()
            } label: {
                Label("debug.log.title", systemImage: "list.bullet.rectangle")
            }
            .accessibilityIdentifier("phone.settings.debugLog")
        } header: {
            Text("settings.support.title")
        } footer: {
            Text("settings.support.log.hint")
        }
        Section {
            LabeledContent("about.version") {
                Text(.aboutVersionValue(JIKABrand.version, JIKABrand.build))
            }
            // Support requests ask for the build, so a long press offers it as plain text.
            .contextMenu {
                Button {
                    UIPasteboard.general.string = PhoneAboutSettings.versionForClipboard
                } label: {
                    Label("action.copy", systemImage: "doc.on.doc")
                }
            }
            .accessibilityIdentifier("phone.settings.version")
            PhoneWebLink(title: "about.privacy", destination: JIKALinks.privacy(for: locale))
                .accessibilityIdentifier("phone.settings.privacy")
            NavigationLink("about.licenses") { OpenSourceLicensesView() }
                .accessibilityIdentifier("phone.settings.licenses")
        } header: {
            Text(.menuAboutApp(JIKABrand.name))
        }
    }

    static var versionForClipboard: String { "\(JIKABrand.name) \(JIKABrand.version) (\(JIKABrand.build))" }
}

/// A settings row that leaves the app for a web page.
private struct PhoneWebLink: View {
    let title: LocalizedStringKey
    var symbol: String?
    let destination: URL

    var body: some View {
        Link(destination: destination) {
            HStack {
                // Only the icon keeps the tint, as in the navigation rows beside it.
                if let symbol {
                    Label { Text(title).foregroundStyle(Color.primary) } icon: { Image(systemName: symbol) }
                } else {
                    Text(title).foregroundStyle(Color.primary)
                }
                Spacer(minLength: 8)
                Image(systemName: "arrow.up.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
    }
}

struct OpenSourceLicensesView: View {
    var licenses = OpenSourceLicense.bundled()

    var body: some View {
        List(licenses) { license in
            NavigationLink {
                ScrollView {
                    Text(verbatim: license.text)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                .background(JIKAStyle.canvas)
                .navigationTitle(license.name)
                .navigationBarTitleDisplayMode(.inline)
            } label: {
                Text(verbatim: license.name)
            }
            .listRowBackground(JIKAStyle.surface)
        }
        .phoneGroupedSurface()
        .navigationTitle("about.licenses")
        .navigationBarTitleDisplayMode(.inline)
    }
}
