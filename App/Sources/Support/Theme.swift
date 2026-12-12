import AppKit
import Observation
import SwiftUI

/// A color theme: the brand color and the two waveform colors, kept as hex text so a theme can be saved and shared.
struct Theme: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var name: String
    var brandHex: String
    var waveformIncomingHex: String
    var waveformOutgoingHex: String

    /// One per AppTheme case, same names: the appearance themes are also the color themes.
    static let builtIns: [Theme] = [
        // Between the light and dark accents, so System reads on either background.
        Theme(id: AppTheme.system.rawValue, name: AppTheme.system.title,
              brandHex: "#4D72C4", waveformIncomingHex: "#4D72C4", waveformOutgoingHex: "#6679A2"),
        // AccentColor's light variant.
        Theme(id: AppTheme.light.rawValue, name: AppTheme.light.title,
              brandHex: "#2A4CA0", waveformIncomingHex: "#2A4CA0", waveformOutgoingHex: "#556690"),
        // AccentColor's dark variant.
        Theme(id: AppTheme.dark.rawValue, name: AppTheme.dark.title,
              brandHex: "#6F98E8", waveformIncomingHex: "#6F98E8", waveformOutgoingHex: "#788CB4"),
    ]

    var brand: Color { Color(hex: brandHex) }
    var waveformIncoming: Color { Color(hex: waveformIncomingHex) }
    var waveformOutgoing: Color { Color(hex: waveformOutgoingHex) }

    /// A fresh custom theme, before the user names it and picks its colors.
    static func newCustom() -> Theme {
        Theme(id: "custom-\(UUID().uuidString)", name: "My Theme",
              brandHex: "#4D72C4", waveformIncomingHex: "#4D72C4", waveformOutgoingHex: "#6679A2")
    }

    var isBuiltIn: Bool { Self.builtIns.contains { $0.id == id } }
}

extension Color {
    /// A color from "#RRGGBB" or "RRGGBB" (optionally with alpha, "#RRGGBBAA"), as themes store their colors.
    init(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6 || text.count == 8, let value = UInt64(text, radix: 16) else {
            // A malformed theme color: gray reads as wrong without pretending to be a theme color.
            self = .gray
            return
        }
        let hasAlpha = text.count == 8
        let red = Double((value >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let green = Double((value >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let blue = Double((value >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let alpha = hasAlpha ? Double(value & 0xFF) / 255 : 1
        self.init(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// The color as "#RRGGBB", as a theme saves a color the user picked in the theme editor.
    var hexString: String {
        guard let color = NSColor(self).usingColorSpace(.sRGB) else { return "#808080" }
        let red = Int((color.redComponent * 255).rounded())
        let green = Int((color.greenComponent * 255).rounded())
        let blue = Int((color.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}

/// The chosen theme, remembered between launches.
@Observable
final class ThemeStore {
    /// The chosen theme's id. An AppTheme raw value from before the color themes may be stored here too.
    static let key = "app.theme"
    /// The user's own themes, as JSON.
    static let customKey = "app.themes.custom"

    @ObservationIgnored private let defaults: UserDefaults

    var current: Theme {
        didSet {
            defaults.set(current.id, forKey: Self.key)
            Self.active = current
        }
    }

    /// The user's themes, listed after the built-ins.
    var customThemes: [Theme] {
        didSet {
            Self.saveCustom(customThemes, in: defaults)
        }
    }

    /// Every theme the user can choose: the built-ins and their own.
    var allThemes: [Theme] { Theme.builtIns + customThemes }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        customThemes = Self.customThemes(in: defaults)
        current = Self.stored(in: defaults) ?? Theme.builtIns[0]
        Self.active = current
    }

    /// Chooses the theme and remembers it.
    func select(_ theme: Theme) {
        current = theme
    }

    /// Adds a theme or replaces one already saved (by id), and chooses it.
    func save(_ theme: Theme) {
        if let index = customThemes.firstIndex(where: { $0.id == theme.id }) {
            customThemes[index] = theme
        } else {
            customThemes.append(theme)
        }
        select(theme)
    }

    /// Removes one of the user's themes; the System theme takes over when it was the chosen one.
    func delete(_ theme: Theme) {
        customThemes.removeAll { $0.id == theme.id }
        if current.id == theme.id { select(Theme.builtIns[0]) }
    }

    /// The theme saved in UserDefaults, migrating an AppTheme raw value ("system", "light", "dark") stored before the
    /// color themes existed.
    static func stored(in defaults: UserDefaults = .standard) -> Theme? {
        guard let id = defaults.string(forKey: key) else { return nil }
        if let theme = allThemes(in: defaults).first(where: { $0.id == id }) { return theme }
        // AppTheme stays the bridge to the old stored appearance values.
        if let appearance = AppTheme(rawValue: id) {
            return Theme.builtIns.first { $0.id == appearance.rawValue }
        }
        return nil
    }

    static func customThemes(in defaults: UserDefaults = .standard) -> [Theme] {
        guard let data = defaults.data(forKey: customKey),
              let themes = try? JSONDecoder().decode([Theme].self, from: data) else { return [] }
        return themes
    }

    static func allThemes(in defaults: UserDefaults = .standard) -> [Theme] {
        Theme.builtIns + customThemes(in: defaults)
    }

    private static func saveCustom(_ themes: [Theme], in defaults: UserDefaults) {
        if themes.isEmpty {
            defaults.removeObject(forKey: customKey)
        } else if let data = try? JSONEncoder().encode(themes) {
            defaults.set(data, forKey: customKey)
        }
    }

    // MARK: - The current theme for Color.brand

    /// The theme in use. `Color.brand` reads it from view bodies that have no store in their environment. Every
    /// write happens on the main thread (the store is owned by the main-actor AppModel), so this snapshot is safe.
    nonisolated(unsafe) static var active: Theme = Theme.builtIns[0]

    /// The theme in use, without needing a store in the environment.
    nonisolated static var currentTheme: Theme { active }
}

/// The theme in the environment, for views that want its colors (and to redraw when it changes) without reading the store.
private struct ThemeEnvironmentKey: EnvironmentKey {
    static let defaultValue = Theme.builtIns[0]
}

extension EnvironmentValues {
    var theme: Theme {
        get { self[ThemeEnvironmentKey.self] }
        set { self[ThemeEnvironmentKey.self] = newValue }
    }
}