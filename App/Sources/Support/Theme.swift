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
}

/// The chosen theme, remembered between launches.
@Observable
final class ThemeStore {
    /// The chosen theme's id. An AppTheme raw value from before the color themes may be stored here too.
    static let key = "app.theme"

    var current: Theme {
        didSet { UserDefaults.standard.set(current.id, forKey: Self.key) }
    }

    init() {
        current = Self.stored() ?? Theme.builtIns[0]
    }

    /// Chooses the theme and remembers it.
    func select(_ theme: Theme) {
        current = theme
    }

    /// The theme saved in UserDefaults, migrating an AppTheme raw value ("system", "light", "dark") stored before the
    /// color themes existed.
    static func stored(in defaults: UserDefaults = .standard) -> Theme? {
        guard let id = defaults.string(forKey: key) else { return nil }
        if let theme = Theme.builtIns.first(where: { $0.id == id }) { return theme }
        // AppTheme stays the bridge to the old stored appearance values.
        if let appearance = AppTheme(rawValue: id) {
            return Theme.builtIns.first { $0.id == appearance.rawValue }
        }
        return nil
    }
}