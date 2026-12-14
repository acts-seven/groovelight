import Foundation
@testable import PlayerCore
import Testing

@MainActor
struct PlaybackPrefsTests {
    private func freshDefaults() -> UserDefaults {
        let suite = "PlaybackPrefsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test func model12IsTheRegisteredInitialLegacyOutputPreference() {
        let defaults = freshDefaults()
        PlaybackPrefs.register(in: defaults)
        #expect(defaults.string(forKey: PlaybackPrefs.outputDevice) == "Model 12")
        #expect(defaults.object(forKey: PlaybackPrefs.outputDeviceIdentity) == nil)
    }

    @Test func outputIdentityPersistsAndSystemDefaultOverridesTheInitialPreference() {
        let suite = "PlaybackPrefsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        PlaybackPrefs.register(in: defaults)

        PlaybackPrefs.saveOutputDeviceIdentity("BlackHole2ch_UID", to: defaults)
        #expect(PlaybackPrefs.selectedOutputDeviceIdentity(in: defaults) == "BlackHole2ch_UID")
        let reopened = UserDefaults(suiteName: suite)!
        #expect(PlaybackPrefs.selectedOutputDeviceIdentity(in: reopened) == "BlackHole2ch_UID")

        PlaybackPrefs.saveOutputDeviceIdentity(nil, to: defaults)
        #expect(PlaybackPrefs.selectedOutputDeviceIdentity(in: reopened) == nil)
        #expect(defaults.string(forKey: PlaybackPrefs.outputDeviceIdentity) == "")
    }

    #if os(macOS)
    @Test(.enabled(if: OutputDevice.outputs.contains { $0.name == "Model 12" }))
    func legacyModel12NameMigratesToItsStableIdentity() throws {
        let model12 = try #require(OutputDevice.outputs.first { $0.name == "Model 12" })
        let defaults = freshDefaults()
        PlaybackPrefs.register(in: defaults)
        defaults.set("Model 12", forKey: PlaybackPrefs.outputDevice)

        PlaybackPrefs.migrateOutputDevicePreference(in: defaults, outputs: OutputDevice.outputs)

        #expect(defaults.string(forKey: PlaybackPrefs.outputDeviceIdentity) == model12.identity)
        #expect(PlaybackPrefs.selectedOutputDeviceIdentity(in: defaults) == model12.identity)
    }

    @Test func missingLegacyNameMigratesToSystemDefaultSentinel() {
        let defaults = freshDefaults()
        PlaybackPrefs.register(in: defaults)
        defaults.set("nu-music absent \(UUID().uuidString)", forKey: PlaybackPrefs.outputDevice)

        PlaybackPrefs.migrateOutputDevicePreference(in: defaults, outputs: OutputDevice.outputs)

        #expect(defaults.string(forKey: PlaybackPrefs.outputDeviceIdentity) == "")
        #expect(PlaybackPrefs.selectedOutputDeviceIdentity(in: defaults) == nil)
    }

    @Test func storedIdentityIsPreservedWhileItsDeviceIsAbsent() {
        let defaults = freshDefaults()
        PlaybackPrefs.register(in: defaults)
        defaults.set("nu-music absent identity", forKey: PlaybackPrefs.outputDeviceIdentity)

        PlaybackPrefs.migrateOutputDevicePreference(in: defaults, outputs: OutputDevice.outputs)

        #expect(defaults.string(forKey: PlaybackPrefs.outputDeviceIdentity) == "nu-music absent identity")
        #expect(PlaybackPrefs.selectedOutputDeviceIdentity(in: defaults) == "nu-music absent identity")
    }

    @Test(.enabled(if: OutputDevice.outputs.contains { $0.name == "Model 12" } && OutputDevice.outputs.count >= 2))
    func storedOutputIsAppliedBeforeBitPerfectCapturesTheDevice() throws {
        let model12 = try #require(OutputDevice.outputs.first { $0.name == "Model 12" })
        let previous = try #require(OutputDevice.outputs.first { $0.id != model12.id })
        let systemDefaultID = OutputDevice.systemDefault?.id
        let player = PlaybackController()
        try player.routeOutput(to: previous)
        defer { player.releaseOutputDevice() }

        let defaults = freshDefaults()
        PlaybackPrefs.register(in: defaults)
        PlaybackPrefs.saveOutputDeviceIdentity(model12.identity, to: defaults)
        defaults.set(true, forKey: PlaybackPrefs.bitPerfect)

        PlaybackPrefs.apply(to: player, defaults: defaults)

        #expect(player.outputDeviceIDs == [model12.id, model12.id])
        #expect(player.bitPerfect)
        #expect(player.bitPerfectOriginalDeviceID == model12.id)
        #expect(OutputDevice.systemDefault?.id == systemDefaultID)
    }
    #endif
}
