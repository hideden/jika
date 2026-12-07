import SwiftUI

/// The field is outside WebKit so typing a search can never type into the shell.
@MainActor
struct MacTerminalFindBar: View {
    @ObservedObject var workspace: TerminalWorkspace
    @State private var isPresented = false
    @State private var query = ""
    @State private var noMatch = false
    @State private var lookup: Task<Void, Never>?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        ZStack {
            if isPresented {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(JIKAStyle.accent)
                    TextField("terminal.find", text: $query)
                        .textFieldStyle(.plain)
                        .frame(width: 148)
                        .focused($fieldFocused)
                        .onSubmit { find() }
                        .accessibilityIdentifier("terminal.find.field")
                    if noMatch { Text("search.no.matches").font(.caption).foregroundStyle(.secondary) }
                    Button { find(previous: true) } label: { Image(systemName: "chevron.up") }
                        .accessibilityLabel("search.previous").disabled(query.isEmpty)
                    Button { find() } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("search.next").disabled(query.isEmpty)
                    Button { close() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("search.close")
                }
                .buttonStyle(.borderless)
                .padding(10)
                .foregroundStyle(JIKAStyle.ink)
                .background(JIKAStyle.surface, in: RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: JIKAStyle.buttonRadius)
                        .strokeBorder(JIKAStyle.separator)
                        .allowsHitTesting(false)
                }
                .padding(8)
                .onAppear { fieldFocused = true }
                .onExitCommand { close() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .terminalSearchAction)) { notification in
            guard notification.object as? TerminalWorkspace === workspace else { return }
            guard workspace.selectedDisplay != nil, let action = notification.userInfo?["action"] as? String else { return }
            isPresented = true
            fieldFocused = true
            if action == "next" || action == "previous" { find(previous: action == "previous") }
        }
        .onChange(of: query) { _, _ in find(incremental: true) }
        .onChange(of: workspace.selectedTabID) { _, _ in
            if workspace.selectedDisplay == nil { close() }
            else if isPresented { find(incremental: true) }
        }
        .onDisappear { lookup?.cancel() }
    }

    private func find(previous: Bool = false, incremental: Bool = false) {
        lookup?.cancel()
        guard let display = workspace.selectedDisplay else { return }
        let text = query
        noMatch = false
        lookup = Task {
            if incremental && !text.isEmpty {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            let found = await display.findText(text, previous: previous, incremental: incremental)
            guard !Task.isCancelled, workspace.selectedDisplay === display else { return }
            noMatch = !text.isEmpty && !found
        }
    }

    private func close() {
        lookup?.cancel()
        noMatch = false
        isPresented = false
        fieldFocused = false
        workspace.selectedDisplay?.dismissSearch()
    }
}
