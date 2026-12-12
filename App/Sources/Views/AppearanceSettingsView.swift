import SwiftUI

/// Appearance settings: the color theme with a live preview, the user's own themes, and the player bar size.
/// Opened from the paint palette in the main window's toolbar.
struct AppearanceSettingsView: View {
    @Environment(ThemeStore.self) private var themes
    @Environment(\.dismiss) private var dismiss
    @AppStorage(PlayerBarDensity.key) private var density = PlayerBarDensity.automatic
    @State private var editing: Theme?
    @State private var isNewTheme = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Appearance").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    themesSection
                    densitySection
                }
                .padding(20)
            }
        }
        .frame(width: 540, height: 620)
        .sheet(item: $editing) { theme in
            ThemeEditorView(theme: theme, isNew: isNewTheme) { saved in
                themes.save(saved)
            }
        }
    }

    private var themesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Theme").font(.headline)
                Spacer()
                Button {
                    isNewTheme = true
                    editing = Theme.newCustom()
                } label: {
                    Label("New Theme", systemImage: "plus")
                }
            }
            // Live preview: the chosen colors as the player bar and its waveforms will use them.
            ThemePreview(theme: themes.current)
                .frame(height: 64)
            ForEach(themes.allThemes) { theme in
                themeRow(theme)
            }
        }
    }

    private func themeRow(_ theme: Theme) -> some View {
        let isCurrent = theme.id == themes.current.id
        return HStack(spacing: 12) {
            Circle()
                .fill(theme.brand)
                .frame(width: 16, height: 16)
                .overlay(Circle().strokeBorder(.white.opacity(0.4), lineWidth: 1))
            VStack(alignment: .leading, spacing: 1) {
                Text(theme.name)
                Text(theme.isBuiltIn ? "Built-in" : "Custom")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isCurrent {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(theme.brand)
                    .accessibilityLabel("Selected")
            }
            if !theme.isBuiltIn {
                Button {
                    isNewTheme = false
                    editing = theme
                } label: {
                    Image(systemName: "pencil")
                }
                .buttonStyle(.borderless)
                .help("Edit \(theme.name)")
                Button {
                    themes.delete(theme)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("Delete \(theme.name)")
            }
        }
        .padding(8)
        .background(isCurrent ? theme.brand.opacity(0.12) : Color.clear, in: .rect(cornerRadius: 8))
        .contentShape(.rect)
        .onTapGesture { themes.select(theme) }
    }

    private var densitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Player Bar").font(.headline)
            Picker("Player bar size", selection: $density) {
                ForEach(PlayerBarDensity.allCases) { size in
                    Text(size.title).tag(size)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text("Automatic drops controls as the window narrows. Compact, Medium and Full always keep that layout, and the song rows follow the choice too.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// A miniature player bar in a theme's colors: brand, and the two waveform colors.
struct ThemePreview: View {
    var theme: Theme

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6)
                .fill(theme.brand.gradient)
                .frame(width: 40, height: 40)
                .overlay(Image(systemName: "music.note").foregroundStyle(.white))
            VStack(alignment: .leading, spacing: 4) {
                Text("Now Playing")
                    .font(.system(size: 12, weight: .semibold))
                HStack(spacing: 2) {
                    ForEach(0..<12, id: \.self) { index in
                        Capsule()
                            .fill(index.isMultiple(of: 2) ? theme.waveformIncoming : theme.waveformOutgoing)
                            .frame(width: 3, height: CGFloat([6, 12, 8, 16, 10, 14][index % 6]))
                    }
                }
                .frame(height: 16)
            }
            Spacer()
            Image(systemName: "play.fill")
                .foregroundStyle(theme.brand)
            Image(systemName: "forward.fill")
                .foregroundStyle(theme.waveformOutgoing)
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
    }
}

/// Edits one of the user's themes: its name and its three colors.
struct ThemeEditorView: View {
    var theme: Theme
    var isNew: Bool
    var onSave: (Theme) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var brand: Color
    @State private var incoming: Color
    @State private var outgoing: Color

    init(theme: Theme, isNew: Bool, onSave: @escaping (Theme) -> Void) {
        self.theme = theme
        self.isNew = isNew
        self.onSave = onSave
        _name = State(initialValue: theme.name)
        _brand = State(initialValue: theme.brand)
        _incoming = State(initialValue: theme.waveformIncoming)
        _outgoing = State(initialValue: theme.waveformOutgoing)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "New Theme" : "Edit Theme")
                .font(.title3.bold())
            TextField("Name", text: $name)
            ColorPicker("Brand color", selection: $brand, supportsOpacity: false)
            ColorPicker("Incoming waveform", selection: $incoming, supportsOpacity: false)
            ColorPicker("Outgoing waveform", selection: $outgoing, supportsOpacity: false)
            ThemePreview(theme: preview)
                .frame(height: 64)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Save") {
                    onSave(preview)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    /// The theme as it is being edited, for the preview and for saving.
    private var preview: Theme {
        var theme = theme
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        theme.name = trimmed.isEmpty ? "My Theme" : trimmed
        theme.brandHex = brand.hexString
        theme.waveformIncomingHex = incoming.hexString
        theme.waveformOutgoingHex = outgoing.hexString
        return theme
    }
}