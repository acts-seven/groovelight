import Foundation
import SwiftUI
import Testing

/// The theme choices and the user's own themes survive a relaunch (UserDefaults), and old appearance values migrate.
@MainActor
struct ThemeStoreTests {
    /// A fresh defaults domain per test, so the tests do not see each other's themes.
    private func freshDefaults() -> UserDefaults {
        let suite = "ThemeStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func oldAppearanceValueMigratesToItsTheme() {
        let defaults = freshDefaults()
        defaults.set("dark", forKey: ThemeStore.key)
        #expect(ThemeStore.stored(in: defaults)?.id == AppTheme.dark.rawValue)
    }

    @Test func customThemePersistsAndStaysSelected() {
        let defaults = freshDefaults()
        let store = ThemeStore(defaults: defaults)
        var theme = Theme.newCustom()
        theme.name = "Sunset"
        theme.brandHex = "#FF8800"
        store.save(theme)
        #expect(store.current.id == theme.id)

        // What the next launch reads back.
        let reopened = ThemeStore(defaults: defaults)
        #expect(reopened.customThemes == [theme])
        #expect(reopened.current.id == theme.id)
        #expect(reopened.allThemes.count == Theme.builtIns.count + 1)
    }

    @Test func deletingTheChosenThemeFallsBackToSystem() {
        let defaults = freshDefaults()
        let store = ThemeStore(defaults: defaults)
        let theme = Theme.newCustom()
        store.save(theme)
        store.delete(theme)
        #expect(store.current.id == Theme.builtIns[0].id)
        #expect(ThemeStore(defaults: defaults).customThemes.isEmpty)
    }

    @Test func hexRoundTrip() {
        let color = Color(hex: "#2A4CA0")
        #expect(color.hexString == "#2A4CA0")
    }
}