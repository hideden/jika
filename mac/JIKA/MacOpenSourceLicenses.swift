import AppKit
import SwiftUI

/// The third-party licenses shipped with the terminal: their names beside the selected text.
@MainActor
struct MacOpenSourceLicensesView: View {
    var licenses = OpenSourceLicense.bundled()
    @State private var selection: String?

    var body: some View {
        HStack(spacing: 0) {
            // The same rows as the Settings sidebar.
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(licenses) { license in
                        let chosen = license.id == selected?.id
                        Button { selection = license.id } label: {
                            Text(verbatim: license.name)
                                .font(.system(size: 13, weight: chosen ? .semibold : .regular))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .frame(height: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(chosen ? JIKAStyle.accentText : JIKAStyle.ink)
                        .background(chosen ? JIKAStyle.accentSoft : .clear,
                                    in: RoundedRectangle(cornerRadius: JIKAStyle.insetRadius))
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
                .padding(10)
            }
            .frame(width: 200)
            .background(JIKAStyle.sidebar)
            Divider()
            ScrollView {
                Text(verbatim: selected?.readableText ?? "")
                    .font(.system(size: 13))
                    .lineSpacing(3)
                    .foregroundStyle(JIKAStyle.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: 640, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.vertical, 20)
            }
            .id(selected?.id)
            .background(JIKAStyle.canvas)
        }
        .frame(minWidth: 520, minHeight: 340)
        .onAppear {
            // The terminal itself comes first; its add-ons and their parts follow in the list.
            if selection == nil { selection = (licenses.first { $0.name == "xterm" } ?? licenses.first)?.id }
        }
    }

    private var selected: OpenSourceLicense? {
        licenses.first { $0.id == selection } ?? licenses.first
    }
}

/// One licenses window, opened from the Help menu or below the version in Settings.
@MainActor
final class MacOpenSourceLicensesWindow: NSObject, NSWindowDelegate {
    static let shared = MacOpenSourceLicensesWindow()
    private(set) var window: NSWindow?

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let controller = NSHostingController(rootView: MacOpenSourceLicensesView())
        controller.sizingOptions = []
        let window = NSWindow(contentViewController: controller)
        window.title = L("about.licenses")
        window.styleMask.insert(.resizable)
        window.setContentSize(NSSize(width: 720, height: 500))
        window.isReleasedWhenClosed = false
        window.delegate = self
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        window = nil
    }
}
