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

    @Test func model12IsTheRegisteredInitialOutputPreference() {
        let defaults = freshDefaults()
        PlaybackPrefs.register(in: defaults)
        #expect(defaults.string(forKey: PlaybackPrefs.outputDevice) == "Model 12")
        #expect(PlaybackPrefs.selectedOutputDeviceName(in: defaults) == "Model 12")
    }

    @Test func outputSelectionPersistsAndSystemDefaultOverridesTheInitialPreference() {
        let suite = "PlaybackPrefsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        PlaybackPrefs.register(in: defaults)

        PlaybackPrefs.saveOutputDeviceName("BlackHole 2ch", to: defaults)
        #expect(PlaybackPrefs.selectedOutputDeviceName(in: defaults) == "BlackHole 2ch")
        let reopened = UserDefaults(suiteName: suite)!
        #expect(PlaybackPrefs.selectedOutputDeviceName(in: reopened) == "BlackHole 2ch")

        PlaybackPrefs.saveOutputDeviceName(nil, to: defaults)
        #expect(PlaybackPrefs.selectedOutputDeviceName(in: reopened) == nil)
        #expect(defaults.string(forKey: PlaybackPrefs.outputDevice) == "")
    }

    #if os(macOS)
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
        PlaybackPrefs.saveOutputDeviceName("Model 12", to: defaults)
        defaults.set(true, forKey: PlaybackPrefs.bitPerfect)

        PlaybackPrefs.apply(to: player, defaults: defaults)

        #expect(player.outputDeviceIDs == [model12.id, model12.id])
        #expect(player.bitPerfect)
        #expect(player.bitPerfectOriginalDeviceID == model12.id)
        #expect(OutputDevice.systemDefault?.id == systemDefaultID)
    }
    #endif
}
