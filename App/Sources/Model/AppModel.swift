import AppKit
import BeatKit
import Foundation
import LibraryKit
import Observation
import PlayerCore
import Skins
import SwiftUI

enum SidebarItem: Hashable {
    /// Search results for the toolbar search field (the sidebar's Search item focuses it).
    case search
    /// Picks of the day and the listening dashboard.
    case home
    /// Everything about playing music on one screen: waveforms, Auto Mix, queue, output, library.
    case dashboard
    case recentlyAdded
    case artists
    /// Classical music by composer (albums listed there are not in Artists).
    case composers
    case albums
    case songs
    case genres
    case shelf
    case allPlaylists
    case lovedSongs
    case playlist(Int64)
    /// A portable player or memory card, by volume id.
    case device(String)
}

/// App-wide state: library database, scanner, player and UI flags shared across windows.
@MainActor
@Observable
final class AppModel {
    let database: LibraryDatabase
    /// Writes loved songs back to Music, so favourites reach the iPhone.
    let appleMusicMirror: AppleMusicMirror
    /// Reads favourites out of Music / iTunes XML exports.
    let xmlImporter = AppleMusicXMLImporter()
    let artwork: ArtworkCache
    let player = PlaybackController()
    #if os(macOS)
    /// Every selectable Core Audio output, including software outputs such as BlackHole.
    private(set) var availableOutputDevices: [OutputDevice] = []
    /// The persisted stable identity. Nil means System Default; an absent identity resolves to the system default.
    private(set) var selectedOutputDeviceIdentity: String?
    /// The Picker/Menu value: empty means System Default, including when the saved device is absent.
    var outputSelectionIdentity: String {
        guard let selectedOutputDeviceIdentity,
              availableOutputDevices.contains(where: { $0.identity == selectedOutputDeviceIdentity }) else { return "" }
        return selectedOutputDeviceIdentity
    }
    var outputSelectionLabel: String {
        guard !outputSelectionIdentity.isEmpty,
              let device = availableOutputDevices.first(where: { $0.identity == outputSelectionIdentity }) else {
            return "System Default"
        }
        return outputDeviceLabel(device)
    }

    func outputDeviceLabel(_ device: OutputDevice) -> String {
        let base = OutputDevice.label(name: device.name, identity: device.identity, occurrenceCount: 1)
        let occurrences = availableOutputDevices.filter {
            OutputDevice.label(name: $0.name, identity: $0.identity, occurrenceCount: 1) == base
        }.count
        return OutputDevice.label(name: device.name, identity: device.identity, occurrenceCount: occurrences)
    }
    #endif
    /// The user's cassettes for Now Playing's cassette skin.
    let cassettes = CassetteStore(folder: CassetteStore.defaultFolder())
    /// The chosen color theme, shared by every window.
    let themes = ThemeStore()
    let equalizer: EqualizerStore
    /// Home's picks of the day.
    let home: HomeStore
    let metadata: MetadataStore
    /// Set at the end of `init` (they need the model).
    private(set) var backup: BackupManager!
    private(set) var files: FilesStore!
    private(set) var playlistFiles: PlaylistTransfer!
    private(set) var devices: DeviceStore!
    private(set) var wireless: WirelessSyncService!
    /// Library folders that could not be opened at the last scan (an unplugged drive, a moved folder).
    var unavailableFolders: Set<String> = []

    var selection: SidebarItem? = .home {
        didSet {
            guard selection != oldValue else { return }
            path = []
            // Leaving the results clears the search, so the field never shows text the page does not reflect.
            if oldValue == .search { searchText = "" }
        }
    }
    /// Pages pushed on the detail navigation stack.
    var path: [Route] = []

    enum Route: Hashable {
        case album(AlbumSummary)
        /// A musician, producer, songwriter or studio from the credits.
        case person(CreditPerson)
        /// An artist's page pushed from search results (the Artists page shows it beside the artist list instead).
        case artist(String)
        /// Every search result of one category ("Albums ›" in the results), for a query.
        case searchCategory(SearchCategory, String)
    }

    /// The pushed album pages (the common case; person pages are reached with `showPerson`).
    var albumPath: [AlbumSummary] {
        get { path.compactMap { if case let .album(album) = $0 { album } else { nil } } }
        set { path = newValue.map(Route.album) }
    }
    /// Artist selected on the Artists page (kept here so other pages can open an artist). Choosing one, even the same
    /// one again, closes the album pages opened over it, as in Music.
    var selectedArtist: String? {
        didSet { if selection == .artists, !path.isEmpty { path = [] } }
    }
    /// Composer selected on the Composers page; choosing one closes the pages opened over it.
    var selectedComposer: String? {
        didSet { if selection == .composers, !path.isEmpty { path = [] } }
    }
    /// Genre selected on the Genres page; choosing one closes the pages opened over it.
    var selectedGenre: String? {
        didSet { if selection == .genres, !path.isEmpty { path = [] } }
    }
    /// Smart playlist editor sheet request (nil playlist creates a new one).
    var smartPlaylistEditor: SmartEditorRequest?

    struct SmartEditorRequest: Identifiable {
        let id = UUID()
        var playlist: Playlist?
    }

    /// All playlists, kept current for menus (menus cannot load data when they open).
    private(set) var playlists: [Playlist] = []
    /// Keyboard shortcuts of the menu commands, with the user's changes.
    let shortcuts = ShortcutStore()
    var searchText = "" {
        didSet {
            // Typing anywhere shows the results.
            if !searchText.trimmingCharacters(in: .whitespaces).isEmpty, selection != .search { selection = .search }
        }
    }
    /// Bumped to move the keyboard focus to the toolbar search field.
    private(set) var searchFocusRequest = 0
    var isShowingNowPlaying = false
    /// The "Mix this next" sheet: songs that fit the current song's tempo and key.
    var isShowingMixSuggestions = false
    /// Song whose beat grid is being corrected by hand.
    var gridEditorTrack: Track?
    /// What the right side panel shows, nil when it is closed.
    var sidePanel: SidePanel?

    enum SidePanel {
        case queue, lyrics
    }

    var isShowingQueue: Bool {
        get { sidePanel == .queue }
        set { sidePanel = newValue ? .queue : (sidePanel == .queue ? nil : sidePanel) }
    }

    var isShowingLyricsPanel: Bool {
        get { sidePanel == .lyrics }
        set { sidePanel = newValue ? .lyrics : (sidePanel == .lyrics ? nil : sidePanel) }
    }
    var isShowingLyrics = false
    /// Up Next in Now Playing: beside the cover, or in a vintage player's place (like the lyrics).
    var isShowingNowPlayingQueue = false
    var scanProgress: ScanProgress?
    var lastScanSummary: ScanSummary?
    var errorMessage: String?

    @ObservationIgnored private let scanner: LibraryScanner
    /// Keeps the library in step with its folders (watching, catching up at launch, drives, timers).
    private(set) var sync: LibrarySync!
    /// Last.fm: now playing, scrobbles and loves.
    private(set) var lastfm: LastFMStore!
    /// Pauses playback after a while or at the end of the song.
    private(set) var sleepTimer: SleepTimer!
    /// Measures songs without ReplayGain tags for volume normalization.
    private(set) var loudness: LoudnessStore!
    private(set) var tempo: TempoStore!
    /// The command line tool's requests (`groovelight`).
    @ObservationIgnored private(set) var control: ControlService!
    /// The app's model, for the app delegate (files opened with the app).
    static weak var current: AppModel?
    @ObservationIgnored private let nowPlaying = NowPlayingCenter()

    static let volumeKey = "player.volume"

    init() {
        #if DEBUG
        // `-GLDebugResetPreferences YES` starts a debug run from clean preferences. Only in an unsandboxed debug build,
        // whose preferences are its own: the `defaults` tool resolves this bundle id to the installed app's container.
        if UserDefaults.standard.bool(forKey: "GLDebugResetPreferences"),
           ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil, let domain = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        #endif
        var support = URL.applicationSupportDirectory.appendingPathComponent("Groovelight", isDirectory: true)
        #if DEBUG
        // `-GLDebugDataDir <folder>`: another library (the 50,000-song performance library, for example).
        if let folder = UserDefaults.standard.string(forKey: "GLDebugDataDir") { support = URL(fileURLWithPath: folder, isDirectory: true) }
        #endif
        do {
            database = try LibraryDatabase(url: support.appendingPathComponent("Library.sqlite"))
            artwork = try ArtworkCache(directory: support.appendingPathComponent("Artwork", isDirectory: true))
            appleMusicMirror = AppleMusicMirror(database: database)
        } catch {
            fatalError("Could not open the library database: \(error)")
        }
        scanner = LibraryScanner(database: database, artwork: artwork)
        equalizer = EqualizerStore(player: player)
        // The volume of the last session.
        if let volume = UserDefaults.standard.object(forKey: Self.volumeKey) as? Float { player.volume = min(max(volume, 0), 1) }
        player.onVolumeChanged = { UserDefaults.standard.set($0, forKey: AppModel.volumeKey) }
        metadata = MetadataStore(database: database, artwork: artwork)
        home = HomeStore(database: database)

        player.onItemStarted = { [weak self] item in
            guard let self else { return }
            self.nowPlaying.update(item: item, artworkURL: item.artworkURL, player: self.player)
            self.autoMixPlayed.append(item.id)
            if self.autoMixPlayed.count > 60 { self.autoMixPlayed.removeFirst() }
            self.topUpAutoMixQueue()
            self.prefetchLyrics(trackId: item.id)
            self.lastfm.started(item)
            let upcoming = [item.id] + (self.player.queue.nextForAutoAdvance.map { [$0.id] } ?? [])
            // Unmeasured songs about to play are measured first, so their level is right next time.
            if self.player.normalization != .off, item.trackGain == nil {
                self.loudness.prioritize(upcoming)
            }
            // The songs about to be mixed are measured first, so their grid and phrase length are ready for it.
            self.tempo.prioritize(upcoming)
        }
        player.onItemFinished = { [weak self] item, listened in
            self?.recordListen(item: item, seconds: listened)
            self?.lastfm.finished(item, listened: listened)
        }
        // A song whose file is gone: its folder is checked, so the library catches up with what moved or was deleted.
        player.onItemFailed = { [weak self] item in self?.sync.checkFolder(of: item.url) }
        player.onOutputFailed = { [weak self] message in
            // A table selection can start playback. Let its delegate return before presenting an alert.
            DispatchQueue.main.async {
                guard let self, self.player.lastError == message else { return }
                self.errorMessage = message
            }
        }
        nowPlaying.attach(to: player)
        ArtworkLoader.shared.cache = artwork

        sync = LibrarySync(model: self, scanner: scanner)
#if DEBUG
        // Scripted setup: open with -GLAddFolder /path/to/music to add and scan a large library without the panel.
        if let index = CommandLine.arguments.firstIndex(of: "-GLAddFolder"), index + 1 < CommandLine.arguments.count {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            let known = try? database.writer.read { db in
                try LibraryRoot.fetchOne(db, sql: "SELECT * FROM libraryRoot WHERE path = ?",
                                         arguments: [url.standardizedFileURL.path])
            }
            if known != nil {
                // Already a library folder (a relaunch): check it again instead of failing on the duplicate.
                Task { await self.sync.checkEverything(loud: true) }
            } else {
                addLibraryFolder(url)
            }
        }
        // -GLImportFavoritesXML /path/Library.xml: apply an Apple Music export's favourites to the library.
        if let index = CommandLine.arguments.firstIndex(of: "-GLImportFavoritesXML"), index + 1 < CommandLine.arguments.count {
            let url = URL(fileURLWithPath: CommandLine.arguments[index + 1])
            Task { await self.xmlImporter.importFavorites(from: url, database: self.database) }
        }
        // -GLMirrorFavorites: copy the library's loved songs back to Music.app.
        if CommandLine.arguments.contains("-GLMirrorFavorites") {
            Task { await self.appleMusicMirror.mirrorFavorites() }
        }
#endif

        metadata.sync = sync
        lastfm = LastFMStore(database: database)
        sleepTimer = SleepTimer(player: player)
        loudness = LoudnessStore(database: database)
        loudness.isPlaying = { [weak self] in self?.player.state == .playing }
        tempo = TempoStore(database: database)
        tempo.isPlaying = { [weak self] in self?.player.state == .playing }
        tempo.onSavedAnalysis = { [weak self] id in
            guard let self, player.queue.items.contains(where: { $0.id == id }) else { return }
            do { try refreshPlaybackAnalysis(trackID: id) }
            catch { NSLog("Groovelight: unable to update a queued grid: %@", error.localizedDescription) }
        }
        PlaybackPrefs.register()
        PlaybackPrefs.apply(to: player)
        player.onWillStartMix = { [weak self] in
            guard let self, self.player.bitPerfect else { return }
            self.setBitPerfect(false)
        }
        loudness.setEnabled(player.normalization != .off)
        tempo.setEnabled(UserDefaults.standard.bool(forKey: PlaybackPrefs.tempoAnalysis))
        backup = BackupManager(model: self)
        files = FilesStore(model: self)
        playlistFiles = PlaylistTransfer(model: self)
        wireless = WirelessSyncService(model: self)
        devices = DeviceStore(model: self)
        #if os(macOS)
        // PlaybackPrefs.apply already selected the stored output before bit-perfect captured it. Only load the UI list
        // here; routing again after bit-perfect would be too late and is unnecessary.
        availableOutputDevices = OutputDevice.outputs
        selectedOutputDeviceIdentity = PlaybackPrefs.selectedOutputDeviceIdentity()
        #endif
        // After launch: SwiftUI can create this model before AppKit's application exists (`NSApp` is nil then).
        NotificationCenter.default.addObserver(forName: NSApplication.didFinishLaunchingNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppTheme.current.apply() }
        }
        restoreQueue()
        watchMixGridDemand()
        startSavingQueue()
        control = ControlService(model: self)
        control.start()
        Self.current = self
        Task { await openLibraryRoots() }
        Task { [database] in
            do {
                for try await value in database.observe({ try LibraryDatabase.playlists($0) }) { self.playlists = value }
            } catch {}
        }
        #if DEBUG
        // Lets unsandboxed debug builds be pointed at a fixture library: `-GLDebugLibraryPath /path/to/music`.
        if let path = UserDefaults.standard.string(forKey: "GLDebugLibraryPath") {
            // Created when missing: a sandboxed test copy can use a folder in its own container.
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            addLibraryFolder(URL(fileURLWithPath: path, isDirectory: true))
        }
        #endif
    }

    // MARK: - Library folders

    func chooseLibraryFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add Folder"
        panel.message = "Choose a folder that contains your music."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        addLibraryFolder(url)
    }

    func addLibraryFolder(_ url: URL) {
        do {
            let bookmark = try FolderAccess.makeBookmark(for: url)
            _ = url.startAccessingSecurityScopedResource()
            let root = try database.addRoot(path: url.standardizedFileURL.path, bookmark: bookmark)
            unavailableFolders.remove(root.path)
            Task { await sync.foldersChanged(newRootId: root.id) }
        } catch {
            errorMessage = "Could not add folder: \(error.localizedDescription)"
        }
    }

    func removeRoot(_ root: LibraryRoot) {
        guard let id = root.id else { return }
        do {
            try database.removeRoot(id)
            unavailableFolders.remove(root.path)
            Task { await sync.foldersChanged() }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Checks every file of every library folder, showing progress (Rescan Now).
    func rescanAll() {
        sync.checkEverything(loud: true)
    }

    /// Rescans every library folder and returns when done (after an import).
    func rescanAndWait() async {
        await sync.checkEverythingAndWait()
    }

    /// Rescans only these folders and returns when done (after an import, which knows where its songs went).
    func rescanAndWait(folders: [String]) async {
        await sync.checkFoldersAndWait(folders)
    }

    private func roots() async throws -> [LibraryRoot] {
        try await database.writer.read { try LibraryDatabase.roots($0) }
    }

    private func openLibraryRoots() async {
        guard let roots = try? await roots() else { return }
        for root in roots {
            do {
                let access = try FolderAccess.startAccessing(root.bookmark)
                if let refreshed = access.refreshedBookmark {
                    _ = try? database.addRoot(path: root.path, bookmark: refreshed)
                }
            } catch {
                // Restored from another Mac, or the folder moved: Settings, Library offers to locate it.
                unavailableFolders.insert(root.path)
                continue
            }
        }
        await sync.start()
    }

    /// After a restore: reopen each library folder from its bookmark (works on the same Mac); folders that cannot be
    /// opened (another Mac, moved music) are listed for the user to locate. Then rescans what is available.
    func reopenLibraryAfterRestore() async {
        guard let roots = try? await roots() else { return }
        var missing: [LibraryRoot] = []
        for root in roots {
            guard let id = root.id, let access = try? FolderAccess.startAccessing(root.bookmark),
                  FileManager.default.fileExists(atPath: access.url.path) else {
                missing.append(root)
                continue
            }
            // The bookmark may point somewhere else now (the folder was moved or renamed): follow it.
            let resolved = access.url.standardizedFileURL.path
            if resolved != root.path || access.refreshedBookmark != nil {
                _ = try? database.relocateRoot(id, to: resolved, bookmark: access.refreshedBookmark ?? root.bookmark)
            }
        }
        backup.foldersToLocate = missing
        unavailableFolders = Set(missing.map(\.path))
        await sync.foldersChanged()
        sync.checkEverything(loud: false)
    }

    // MARK: - Queue across launches

    static let queueKey = "player.queue"
    static let positionKey = "player.position"

    /// The queue and song of the last session, paused where it was (Play resumes there).
    private func restoreQueue() {
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: Self.queueKey) else { return }
        let position = defaults.object(forKey: Self.positionKey) as? Double
        let revision = player.queue.snapshotRevision
        player.beginQueueRestore()
        Task { [weak self, database, artwork] in
            do {
                let (prepared, unchanged, sameSong) = try await database.writer.read { db in
                    let snapshot = try JSONDecoder().decode(PlayQueue.Snapshot.self, from: data)
                    let ids = Set(snapshot.itemIds)
                    var items: [Int64: PlayableItem] = [:]
                    items.reserveCapacity(ids.count)
                    let cursor = try Track.fetchCursor(db, keys: ids)
                    while let track = try cursor.next() {
                        if let id = track.id { items[id] = Self.makePlayable(track, artwork: artwork) }
                    }
                    var queue = PlayQueue()
                    queue.restore(snapshot, items: items)
                    let unchanged = queue.items.count == snapshot.itemIds.count && queue.currentIndex == snapshot.currentIndex
                    let savedID = snapshot.currentIndex.flatMap { snapshot.itemIds.indices.contains($0) ? snapshot.itemIds[$0] : nil }
                    return (queue, unchanged, savedID == queue.current?.id)
                }
                guard let self, player.queue.snapshotRevision == revision, player.current == nil else { return }
                savedPosition = position
                // A restore that dropped missing tracks needs one save to repair the persisted order.
                savedQueueRevision = unchanged ? prepared.snapshotRevision : nil
                player.finishQueueRestore(prepared, position: sameSong ? position : nil)
            } catch {
                self?.player.finishQueueRestore(nil)
                NSLog("nu-music: could not restore the saved queue: %@", error.localizedDescription)
            }
        }
    }

    /// Saves the queue when it changes and the position every few seconds, and once more when the app quits.
    private func startSavingQueue() {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                self?.saveQueue()
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.saveQueue()
                // Exclusive access and the device's original rate go back to the system.
                self?.player.releaseOutputDevice()
            }
        }
    }

    /// Nil until a successful restore or save. An empty player after a read error must not erase the last session.
    @ObservationIgnored private var savedQueueRevision: UInt64?
    @ObservationIgnored private var savedPosition: TimeInterval?

    func saveQueue() {
        let defaults = UserDefaults.standard
        let queue = player.queue
        guard queue.currentIndex != nil else {
            guard savedQueueRevision != nil else { return }
            defaults.removeObject(forKey: Self.queueKey)
            defaults.removeObject(forKey: Self.positionKey)
            savedQueueRevision = nil
            savedPosition = nil
            return
        }
        if queue.snapshotRevision != savedQueueRevision {
            do {
                let data = try JSONEncoder().encode(queue.snapshot)
                defaults.set(data, forKey: Self.queueKey)
                savedQueueRevision = queue.snapshotRevision
            } catch {
                NSLog("nu-music: could not save the queue: %@", error.localizedDescription)
                return
            }
        }
        if player.currentTime != savedPosition {
            defaults.set(player.currentTime, forKey: Self.positionKey)
            savedPosition = player.currentTime
        }
    }

    // MARK: - Playback

    func playableItem(for track: Track) -> PlayableItem {
        Self.makePlayable(track, artwork: artwork)
    }

    nonisolated private static func makePlayable(_ track: Track, artwork: ArtworkCache) -> PlayableItem {
        PlayableItem(id: track.id ?? 0, url: track.url, title: track.title, artist: track.displayArtist,
                     album: track.displayAlbum, duration: track.duration,
                     artworkURL: track.artworkHash.map { artwork.url(for: $0, size: .large) },
                     // A cue track plays only its range of the shared audio file.
                     startTime: track.startTime, endTime: track.endTime, sampleRate: track.sampleRate,
                     albumKey: track.albumKey,
                     // ReplayGain tags first, otherwise the measured loudness.
                     trackGain: track.replayGainTrackGain ?? track.loudness.map(LoudnessMeter.gain(forLoudness:)),
                     albumGain: track.replayGainAlbumGain, bitDepth: track.bitDepth,
                     bpm: track.bpmExact ?? track.bpm.map(Double.init),
                     beatPhase: track.beatPhase, beatsPerBar: track.beatsPerBar, barsPerPhrase: track.barsPerPhrase,
                     // Legacy rows have a cue from the old detector but no attack provenance.
                     firstKick: track.gridStability == nil ? nil : track.firstKickAt,
                     lastKick: track.gridStability == nil ? nil : track.lastKickAt, beatConfidence: track.beatConfidence,
                     downbeatConfidence: track.downbeatConfidence, gridStability: track.gridStability,
                     phraseStartBar: track.phraseStartBar, gridLocked: track.gridLocked,
                     openingVerifications: track.openingVerifications,
                     musicalKey: track.keyTonic.map { MusicalKey(tonic: $0, isMinor: track.keyMinor ?? false) })
    }

    func play(_ tracks: [Track], startAt index: Int = 0, shuffle: Bool = false, position: TimeInterval? = nil) {
        guard !tracks.isEmpty else { return }
        player.play(tracks.map(playableItem), startAt: index, shuffle: shuffle, position: position)
    }

    func playNext(_ tracks: [Track]) {
        player.playNext(tracks.map(playableItem))
        // The songs about to play are measured first, so their grid and phrase length are ready for the mix.
        tempo.prioritize(tracks.prefix(3).compactMap(\.id))
    }

    /// Adds songs to the end of Up Next.
    func addToUpNext(_ tracks: [Track]) {
        player.playLater(tracks.map(playableItem))
        tempo.prioritize(tracks.prefix(3).compactMap(\.id))
    }

    // MARK: - Auto Mix queue

    /// How many songs the auto-DJ keeps lined up ahead of the one playing.
    private static let autoMixKeepAhead = 5
    /// Why each auto-picked song is in the queue, by track id ("126 BPM · 9A · House").
    private(set) var autoMixReasons: [Int64: String] = [:]
    /// The genres of the last few songs, so the set drifts instead of flipping genre.
    @ObservationIgnored private var autoMixGenres: [String] = []
    /// Songs the auto-DJ has played, so it does not loop them.
    @ObservationIgnored private var autoMixPlayed: [Int64] = []
    @ObservationIgnored private var autoMixTask: Task<Void, Never>?
    @ObservationIgnored private var autoMixRefillPending = false
    @ObservationIgnored private lazy var legacyMixGrids = LegacyMixGrids(database: database) { [weak self] track in
        guard let self, player.isAutomixing else { return }
        applyPlaybackAnalysis(track)
    }

    private func applyPlaybackAnalysis(_ track: Track) {
        let item = playableItem(for: track)
        let gainedTempo = player.current?.id == item.id && (player.current?.bpm ?? 0) <= 0 && (item.bpm ?? 0) > 0
        player.updateAnalysis(from: item)
        // A single unmeasured song may have exhausted its first recommendation lookup.
        if gainedTempo { topUpAutoMixQueue() }
    }

    /// Follow the actual current and next items, including shuffle, removals and keyboard navigation.
    private func watchMixGridDemand() {
        let ids = withObservationTracking {
            guard player.isAutomixing, player.beatmatchEnabled, !player.bitPerfect, !tempo.isPaused,
                  player.state == .playing else { return [Int64]() }
            // Validate the incoming track first. Only these two IDs are eligible, even with a long queue.
            return [player.queue.nextForAutoAdvance, player.queue.current].compactMap { item in
                guard let item else { return nil }
                return item.id
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.watchMixGridDemand() }
        }
        legacyMixGrids.update(ids)
    }


    /// Puts a song back in the analysis backlog and measures it next.
    func remeasure(_ track: Track) {
        guard let id = track.id else { return }
        Task { [database, tempo] in
            try? database.clearTempo(trackId: id)
            tempo?.prioritize([id])
        }
    }

    /// Turns Auto Mix on or off and remembers it; coming on fills the queue with songs the auto-DJ picks.
    func setAutoMix(_ on: Bool) {
        if on, player.bitPerfect { setBitPerfect(false) }
        UserDefaults.standard.set(on, forKey: PlaybackPrefs.autoMix)
        player.isAutomixing = on
        if on {
            topUpAutoMixQueue()
        } else {
            autoMixRefillPending = false
            autoMixTask?.cancel()
        }
    }

    func setBitPerfect(_ on: Bool) {
        if on { setAutoMix(false) }
        UserDefaults.standard.set(on, forKey: PlaybackPrefs.bitPerfect)
        player.bitPerfect = on
    }

    #if os(macOS)
    /// Re-enumerates connected outputs and applies the saved choice (or the system-default fallback).
    func refreshOutputDevices() {
        availableOutputDevices = OutputDevice.outputs
        guard !player.bitPerfect else { return }
        player.selectOutputDevice(OutputDevice.resolve(identity: selectedOutputDeviceIdentity))
    }

    /// Selects any connected output, or System Default when nil, and remembers its stable identity.
    func selectOutputDevice(identity: String?) {
        guard !player.bitPerfect else { return }
        guard player.selectOutputDevice(OutputDevice.resolve(identity: identity)) else { return }
        selectedOutputDeviceIdentity = identity
        PlaybackPrefs.saveOutputDeviceIdentity(identity)
    }
    #endif

    /// Keeps the queue topped up with songs the auto-DJ picks, while Auto Mix is on.
    func topUpAutoMixQueue() {
        guard player.isAutomixing, player.state != .stopped else { return }
        // A song can start during a database read. The stale pick will be discarded,
        // so remember to fill against the latest queue after the read finishes.
        guard autoMixTask == nil else {
            autoMixRefillPending = true
            return
        }
        autoMixTask = Task { [weak self] in
            guard let self else { return }
            await fillAutoMixQueue()
            autoMixTask = nil
            if autoMixRefillPending {
                autoMixRefillPending = false
                topUpAutoMixQueue()
            }
        }
    }

    private func fillAutoMixQueue() async {
        for _ in 0..<8 {
            let waiting = player.queue.items.count - ((player.queue.currentIndex ?? -1) + 1)
            guard !Task.isCancelled, player.isAutomixing, player.state != .stopped, waiting < Self.autoMixKeepAhead else { return }
            guard await pickNextForAutoMix() else { return }
        }
    }

    /// Picks one song that is a small step from the one playing and queues it. False when nothing fits.
    private func pickNextForAutoMix() async -> Bool {
        let revision = player.queue.snapshotRevision
        guard let current = player.queue.current,
              let row = try? await database.writer.read({ db in try Track.fetchOne(db, key: current.id) }),
              !Task.isCancelled, player.queue.snapshotRevision == revision else { return false }
        let now = Date.now
        if let genre = row.genre, !genre.isEmpty, autoMixGenres.last != genre {
            autoMixGenres.append(genre)
            if autoMixGenres.count > 4 { autoMixGenres.removeFirst() }
        }
        // Pick against the current audible speed, including any temporary tempo match.
        let playingAt = (current.bpm ?? row.bpmExact ?? row.bpm.map(Double.init) ?? 0) * player.currentDeckRate
        let currentCandidate = AutoMixCandidate(id: current.id,
                                                bpm: playingAt,
                                                key: current.musicalKey, genre: row.genre, year: row.year,
                                                loudness: row.loudness, artist: row.artist ?? "",
                                                playCount: row.playCount, lastPlayedAt: row.lastPlayedAt)
        guard currentCandidate.bpm > 0 else { return false }
        guard let candidates = try? await database.writer.read({ [items = player.queue.items, played = autoMixPlayed] db in
            try LibraryDatabase.autoMixCandidates(db, currentBPM: currentCandidate.bpm,
                                                  excluding: items.map(\.id) + played, limit: 400)
        }),
              !candidates.isEmpty, !Task.isCancelled, player.queue.snapshotRevision == revision else { return false }
        let recentArtist = player.queue.history.last?.artist
        guard let pick = AutoMixPicker.pick(from: candidates, current: currentCandidate, recentArtist: recentArtist,
                                            genreChangesInLastSongs: genreChangesInLastSongs, now: now),
              let track = try? await database.writer.read({ db in try Track.fetchOne(db, key: pick.id) }),
              !Task.isCancelled, player.isAutomixing, player.state != .stopped, player.queue.snapshotRevision == revision else { return false }
        player.playLater([playableItem(for: track)])
        // Measured while it is waiting: its grid and phrase length are ready when its turn comes.
        tempo.prioritize([pick.id])
        autoMixReasons[pick.id] = Self.reason(for: pick, from: currentCandidate)
        NSLog("Auto Mix: queued %@ - %@", track.title, Self.reason(for: pick, from: currentCandidate))
        if let genre = pick.genre, !genre.isEmpty, autoMixGenres.last != genre {
            autoMixGenres.append(genre)
            if autoMixGenres.count > 4 { autoMixGenres.removeFirst() }
        }
        return true
    }

    /// How many times the genre changed over the last few songs.
    private var genreChangesInLastSongs: Int {
        zip(autoMixGenres, autoMixGenres.dropFirst()).filter { $0 != $1 }.count
    }

    /// One line saying why a song was picked: "2 BPM faster · same key · Minimal House".
    private static func reason(for pick: AutoMixCandidate, from current: AutoMixCandidate) -> String {
        var parts: [String] = []
        let delta = Int((pick.bpm - current.bpm).rounded())
        parts.append(delta == 0 ? "same tempo" : "\(abs(delta)) BPM \(delta > 0 ? "faster" : "slower")")
        if let key = pick.key, let from = current.key {
            let steps = from.distance(to: key)
            parts.append(steps == 0 ? "same key" : "key \(steps) step\(steps == 1 ? "" : "s") away")
        }
        if let genre = firstGenre(pick.genre), genre != firstGenre(current.genre) { parts.append(genre) }
        return parts.joined(separator: " · ")
    }

    /// The first of a song's genres ("Dub Techno; Dub" -> "Dub Techno").
    private static func firstGenre(_ genre: String?) -> String? {
        guard let genre else { return nil }
        let first = genre.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return first.isEmpty ? nil : first
    }

    /// Queues the songs right after the one playing and starts a beat-matched mix into them.
    func mixNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        let playing = player.state == .playing
        setAutoMix(true)
        playNext(tracks)
        if playing { player.next() }
    }

    /// Plays songs with Auto Mix on, so the player mixes through them instead of cutting between them.
    func mix(_ tracks: [Track], shuffle: Bool = false) {
        guard !tracks.isEmpty else { return }
        setAutoMix(true)
        play(tracks, shuffle: shuffle)
    }

    /// Play Now keeps the other upcoming songs in order during a running Auto Mix.
    func playQueueIndex(_ index: Int) {
        guard player.queue.items.indices.contains(index) else { return }
        if player.isAutomixing, player.state == .playing, let current = player.queue.currentIndex, index > current {
            mixIntoQueueIndex(index)
        } else {
            player.jump(toQueueIndex: index)
        }
    }

    /// Makes the queued song the next one and starts a mix into it.
    func mixIntoQueueIndex(_ index: Int) {
        guard let current = player.queue.currentIndex, index > current, player.queue.items.indices.contains(index) else { return }
        if !player.isAutomixing { setAutoMix(true) }
        if index != current + 1 { moveQueueIndexToTop(index) }
        if player.state == .playing { player.next() }
    }

    /// Moves a queued song to the front of Up Next, right after the one playing.
    func moveQueueIndexToTop(_ index: Int) {
        guard let current = player.queue.currentIndex, index > current, index < player.queue.items.count else { return }
        player.moveInQueue(fromOffsets: IndexSet([index]), toOffset: current + 1)
    }

    /// A group of songs that menus can play or queue.
    enum SongSource {
        case album(String)
        case playlist(Int64)
        case lovedSongs
    }

    func tracks(of source: SongSource) async -> [Track] {
        (try? await database.writer.read { db in
            switch source {
            case .album(let key): try LibraryDatabase.tracks(db, albumKey: key)
            case .playlist(let id): try LibraryDatabase.tracks(db, playlistId: id)
            case .lovedSongs: try LibraryDatabase.lovedTracks(db)
            }
        }) ?? []
    }

    /// Queues an album or playlist right after the current song (`next`) or at the end of Up Next.
    func enqueue(_ source: SongSource, next: Bool) {
        Task {
            let tracks = await tracks(of: source)
            if next { playNext(tracks) } else { addToUpNext(tracks) }
        }
    }

    func playAlbum(_ album: AlbumSummary, shuffle: Bool = false) {
        Task {
            do {
                let tracks = try await database.writer.read { try LibraryDatabase.tracks($0, albumKey: album.albumKey) }
                play(tracks, shuffle: shuffle)
            } catch {
                errorMessage = "Could not load \(album.title): \(error.localizedDescription)"
            }
        }
    }

    func currentTrack() async -> Track? {
        guard let id = player.current?.id else { return nil }
        return try? await database.writer.read { try Track.fetchOne($0, key: id) }
    }

    /// Looks up lyrics online as soon as a song starts, so they are ready when the lyrics panel opens.
    private func prefetchLyrics(trackId: Int64) {
        Task {
            guard let track = try? await database.writer.read({ try Track.fetchOne($0, key: trackId) }) else { return }
            await metadata.ensureLyrics(for: track)
        }
    }

    /// Shows the search page and focuses the toolbar search field (the sidebar's Search item, Command-F).
    func showSearch() {
        isShowingNowPlaying = false
        if selection != .search { selection = .search } else { path = [] }
        searchFocusRequest += 1
    }

    /// Switches to the Artists page with `name` selected.
    func showArtist(_ name: String) {
        searchText = ""
        selectedArtist = name
        selection = .artists
    }

    /// Switches to the Composers page with `name` selected.
    func showComposer(_ name: String) {
        searchText = ""
        selectedComposer = name
        selection = .composers
    }

    /// Opens the page of a person from the credits (what they did in the library), on top of the current page.
    func showPerson(_ person: CreditPerson) {
        isShowingNowPlaying = false
        path.append(.person(person))
    }

    /// Creates a playlist of songs (e.g. everything a person is credited on) with a generated cover showing its name,
    /// and opens it.
    func createPlaylist(named name: String, tracks: [Track]) {
        do {
            var cover = PlaylistCover.randomGenerated()
            cover.showsTitle = true
            let playlist = try database.createPlaylist(named: name, trackIds: tracks.compactMap(\.id), cover: cover)
            if let id = playlist.id { selection = .playlist(id) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens an album's page on top of the current section.
    func showAlbum(albumKey: String) {
        Task {
            guard let album = try? await database.writer.read({ db in
                try LibraryDatabase.albums(db).first { $0.albumKey == albumKey }
            }) else { return }
            if !albumPath.isEmpty {
                // Replacing the pushed page in place leaves a stale page; going back first, then pushing, works.
                albumPath = []
                try? await Task.sleep(for: .milliseconds(350))
            }
            albumPath = [album]
        }
    }

    /// Shows the album of the song that is playing (from the Search page or the Shelf, on the Albums page).
    func goToCurrentSong() {
        isShowingNowPlaying = false
        Task {
            guard let track = await currentTrack() else { return }
            if selection == .search || selection == .shelf { selection = .albums }
            showAlbum(albumKey: track.albumKey)
        }
    }

    /// Loves the song that is playing, or undoes it.
    func toggleLovedCurrent() {
        Task {
            if let track = await currentTrack() { toggleLoved(track) }
        }
    }

    /// Lyrics in Now Playing when it is open, otherwise in the side panel.
    func toggleLyrics() {
        if isShowingNowPlaying {
            withAnimation(.smooth) {
                isShowingLyrics.toggle()
                if isShowingLyrics { isShowingNowPlayingQueue = false }
            }
        } else {
            isShowingLyricsPanel.toggle()
        }
    }

    /// Up Next beside Now Playing's cover or in its player's place while it shows, in the side panel otherwise.
    func toggleUpNext() {
        if isShowingNowPlaying {
            withAnimation(.smooth) {
                isShowingNowPlayingQueue.toggle()
                if isShowingNowPlayingQueue { isShowingLyrics = false }
            }
        } else {
            isShowingQueue.toggle()
        }
    }

    /// Playback speed from the menu (saved like the setting).
    func setRate(_ rate: Float) {
        player.rate = rate
        UserDefaults.standard.set(Double(player.rate), forKey: PlaybackPrefs.rate)
    }

    /// Volume to go back to when unmuting.
    @ObservationIgnored private var volumeBeforeMute: Float = 0.8

    func toggleMute() {
        if player.volume > 0 {
            volumeBeforeMute = player.volume
            player.volume = 0
        } else {
            player.volume = max(volumeBeforeMute, 0.1)
        }
    }

    /// Back from a pushed page (album, artist, person).
    func goBack() {
        if !path.isEmpty { path.removeLast() }
    }

    /// Opens the album page of a track (after its album changed, the old page would be empty).
    /// After a fix saved in the background: reopens the album (maybe renamed) only if its page is still the one shown.
    func reopenAlbum(containing trackId: Int64?, ifShowingOneOf albumKeys: Set<String>) async {
        guard let shown = albumPath.last, albumKeys.contains(shown.albumKey) else { return }
        await showAlbum(containing: trackId)
    }

    func showAlbum(containing trackId: Int64?) async {
        guard !albumPath.isEmpty, let trackId,
              let album = try? await database.writer.read({ db -> AlbumSummary? in
                  guard let track = try Track.fetchOne(db, key: trackId) else { return nil }
                  return try LibraryDatabase.albums(db).first { $0.albumKey == track.albumKey }
              }) else { return }
        // Replacing the pushed page in place leaves a stale page; going back first, then pushing, works.
        albumPath = []
        try? await Task.sleep(for: .milliseconds(350))
        albumPath = [album]
    }

    /// Logs the listen: plays count when at least half the track (or 4 minutes) was heard, early stops count as skips.
    private func recordListen(item: PlayableItem, seconds: TimeInterval) {
        guard seconds > 0 else { return }
        _ = try? database.recordListen(trackId: item.id, startedAt: .now.addingTimeInterval(-seconds), listened: seconds)
    }

    /// Measures a song's tempo from its audio and stores it, for beat-matched crossfades.
    func detectBPM(for track: Track) {
        guard let id = track.id, track.gridLocked != true else { return }
        Task {
            do {
                let analysis = try await Task.detached(priority: .utility) {
                    try TempoAnalyzer.analyzeDetailed(url: track.url, start: track.startTime, end: track.endTime)
                }.value
                try database.setAnalysis(analysis, trackId: id)
                try refreshPlaybackAnalysis(trackID: id)
            } catch {
                errorMessage = "Could not analyze " + track.title + ". " + error.localizedDescription
            }
        }
    }

    /// Saves the user's exact tempo and bar anchor, and refreshes the queue without restarting playback.
    func saveGrid(for track: Track, bpm: Double, phase: Double) throws {
        guard let id = track.id else { throw CocoaError(.fileNoSuchFile) }
        let grid = BeatGrid(bpm: bpm, firstBeat: phase, beatsPerBar: track.beatsPerBar ?? 4,
                            barsPerPhrase: track.barsPerPhrase ?? 8, downbeatConfidence: 1,
                            phraseStartBar: track.phraseStartBar ?? 0, isLocked: true)
        try database.setGrid(grid, trackId: id)
        try refreshPlaybackAnalysis(trackID: id)
        legacyMixGrids.gridChanged(id)
    }

    private func refreshPlaybackAnalysis(trackID: Int64) throws {
        guard let track = try database.writer.read({ try LibraryDatabase.track($0, id: trackID) }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        applyPlaybackAnalysis(track)
    }

    /// Re-measures songs that already have a BPM tag so they also get a beat phase and a key.
    /// Runs in the background, pausing while music plays; a few hours for a very large library.
    func reanalyzeForBeatmatch() {
        Task { [database] in
            try? database.clearTempoForReanalysis()
            tempo.setEnabled(true)
        }
    }

    func toggleLoved(_ track: Track) {
        guard let id = track.id else { return }
        let loved = !track.isLoved
        do {
            try database.setLoved(loved, trackId: id)
            lastfm.lovedChanged(trackIds: [id], loved: loved)
        } catch {
            errorMessage = "Could not update this favourite. \(error.localizedDescription)"
        }
    }

    // MARK: - Playlists

    func newPlaylist(with tracks: [Track] = []) {
        do {
            let playlist = try database.createPlaylist(named: "Untitled Playlist", trackIds: tracks.compactMap(\.id),
                                                       cover: .randomGenerated())
            if let id = playlist.id { selection = .playlist(id) }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Edit Playlist sheet (name and cover).
    var playlistEditor: PlaylistEditRequest?

    struct PlaylistEditRequest: Identifiable {
        let id = UUID()
        var playlist: Playlist
    }

    /// Get Info sheet (manual tag editor) for one or more songs.
    var infoEditor: InfoRequest?

    struct InfoRequest: Identifiable {
        let id = UUID()
        var tracks: [Track]
    }

    func getInfo(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        infoEditor = InfoRequest(tracks: tracks)
    }

    /// Song credits sheet.
    var creditsTrack: Track?

    func getInfo(albumKey: String) {
        Task { getInfo(await tracks(of: .album(albumKey))) }
    }

    func editPlaylist(_ playlist: Playlist) {
        playlistEditor = PlaylistEditRequest(playlist: playlist)
    }

    func newSmartPlaylist() {
        smartPlaylistEditor = SmartEditorRequest(playlist: nil)
    }

    func editSmartPlaylist(_ playlist: Playlist) {
        smartPlaylistEditor = SmartEditorRequest(playlist: playlist)
    }

    func playPlaylist(_ id: Int64, shuffle: Bool = false) {
        Task {
            let tracks = (try? await database.writer.read { try LibraryDatabase.tracks($0, playlistId: id) }) ?? []
            play(tracks, shuffle: shuffle)
        }
    }

    func deletePlaylist(_ id: Int64) {
        try? database.deletePlaylist(id)
        if selection == .playlist(id) { selection = .allPlaylists }
    }

    /// Loves songs (dropping them on Loved Songs).
    func love(trackIds: [Int64]) {
        try? database.setLoved(true, trackIds: trackIds)
        lastfm.lovedChanged(trackIds: trackIds, loved: true)
    }

    func add(_ tracks: [Track], to playlist: Playlist) {
        addTrackIDs(tracks.compactMap(\.id), to: playlist)
    }

    @discardableResult
    func addTrackIDs(_ ids: [Int64], to playlist: Playlist?) -> Bool {
        guard !ids.isEmpty, let playlist, !playlist.isSmart, let id = playlist.id else { return false }
        do {
            try database.addTracks(ids, toPlaylist: id)
            return true
        } catch {
            errorMessage = "Could not add songs to the playlist: \(error.localizedDescription)"
            return false
        }
    }

    func showInFinder(_ tracks: [Track]) {
        NSWorkspace.shared.activateFileViewerSelecting(tracks.map(\.url))
    }
}
