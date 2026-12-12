import SwiftUI

extension Notification.Name {
    /// Posted by the menu command that opens the keyboard shortcuts sheet.
    static let showKeyboardShortcuts = Notification.Name("dev.actsseven.groovelight.showKeyboardShortcuts")
}

/// Opens the keyboard shortcuts sheet from anywhere (the menu command in GroovelightApp calls this).
enum KeyboardShortcutsRequest {
    static func show() {
        NotificationCenter.default.post(name: .showKeyboardShortcuts, object: nil)
    }
}

/// Every command and the shortcut it currently has, grouped like Settings, Shortcuts. Presented as a sheet.
struct KeyboardShortcutsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyboard Shortcuts").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search shortcuts", text: $query)
                    .textFieldStyle(.plain)
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .background(.quaternary, in: .rect(cornerRadius: 8))
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(ShortcutAction.Group.allCases) { group in
                        let actions = actions(in: group)
                        if !actions.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(group.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                ForEach(actions) { action in
                                    row(for: action)
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            Divider()
            Text("Change these in Settings, Shortcuts.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
        }
        .frame(width: 480, height: 580)
    }

    private func actions(in group: ShortcutAction.Group) -> [ShortcutAction] {
        ShortcutAction.allCases.filter { action in
            action.group == group
                && (query.isEmpty || action.title.localizedCaseInsensitiveContains(query))
        }
    }

    private func row(for action: ShortcutAction) -> some View {
        HStack(spacing: 8) {
            Text(action.title)
            if model.shortcuts.isCustomized(action) {
                Circle()
                    .fill(.secondary)
                    .frame(width: 4, height: 4)
                    .help("Changed from the default")
            }
            Spacer()
            if let shortcut = model.shortcuts.shortcut(for: action) {
                Text(ShortcutStore.display(shortcut))
                    .font(.system(size: 12, weight: .medium).monospaced())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.quaternary, in: .rect(cornerRadius: 5))
            } else {
                Text("None")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}