import AppKit
import LibraryKit
import PlayerCore
import SwiftUI

/// Vertical track list used by album, playlist and artist pages.
///
/// Only the rows in (or near) the visible part of the enclosing scroll view are built: a playlist of tens of thousands
/// of songs would otherwise create a row body for every one of them. Rows are a fixed height, so the rows that are not
/// built are replaced by padding of exactly the same height and the scroll view keeps its full content size.
struct TrackList: View {
    enum Style { case album, playlist }

    var tracks: [Track]
    var style: Style
    /// Show each row's format and resolution (used when an album mixes configurations).
    var showsQuality = false
    var showsFavouriteDate = false
    /// Tighter rows for small surfaces (the Shelf's flipped cover).
    var isCompact = false
    /// Album the list belongs to (album page, flipped Shelf cover): its songs' menus skip "Go to Album".
    var albumKey: String? = nil
    @Environment(AppModel.self) private var model
    @AppStorage(PlayerBarDensity.key) private var density = PlayerBarDensity.automatic
    @State private var selection: Set<Int64> = []
    @State private var window: NSWindow?
    @State private var visibleRange: Range<Int> = 0..<0
    @State private var frameBox = FrameBox()

    /// Fixed height of a row (its divider is an overlay), so the unbuilt rows can be reserved as padding.
    private var rowHeight: CGFloat {
        let base: CGFloat = isCompact ? 36 : (style == .album ? 44 : 48)
        switch density {
        case .automatic, .medium: return base
        case .compact: return style == .playlist ? max(30, base - 6) : base
        case .full: return base + 6
        }
    }

    private var viewportHeight: CGFloat { window?.contentView?.bounds.height ?? 900 }

    /// The rows to build. Before the first measurement, the start of the list, so it is never blank.
    private var shownRange: Range<Int> {
        if visibleRange.isEmpty, !tracks.isEmpty { return 0..<min(tracks.count, 40) }
        return visibleRange
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(shownRange, id: \.self) { index in
                row(at: index)
            }
        }
        .padding(.top, CGFloat(shownRange.lowerBound) * rowHeight)
        .padding(.bottom, CGFloat(max(0, tracks.count - shownRange.upperBound)) * rowHeight)
        .background(WindowReader(window: $window).frame(width: 0, height: 0))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            frameBox.frame = frame
            updateVisible(frame)
        }
        .onChange(of: tracks.count) { _, _ in updateVisible(frameBox.frame) }
        .onChange(of: rowHeight) { _, _ in updateVisible(frameBox.frame) }
    }

    private func row(at index: Int) -> some View {
        let track = tracks[index]
        return TrackRow(track: track, index: index, style: style, isSelected: selection.contains(track.id ?? -1),
                        showsQuality: showsQuality, showsFavouriteDate: showsFavouriteDate, isCompact: isCompact, rowHeight: rowHeight,
                        menuTracks: { selectedTracks(including: track) }, contextAlbumKey: albumKey) {
            model.play(tracks, startAt: index)
        }
        .contentShape(.rect)
        .onTapGesture(count: 2) { model.play(tracks, startAt: index) }
        .simultaneousGesture(TapGesture().onEnded {
            if let id = track.id { selection = [id] }
        })
        .contextMenu { TrackContextMenu(tracks: selectedTracks(including: track), contextAlbumKey: albumKey) }
        // The selected songs when it is one of them.
        .draggable(TrackTransfer(ids: selectedTracks(including: track).compactMap(\.id)))
        .overlay(alignment: .bottom) {
            // Aligned with the title in both styles (padding + number column or cover + spacing).
            if index < tracks.count - 1 {
                Divider().padding(.leading, 56)
            }
        }
    }

    /// Which rows the enclosing scroll view shows, from the list's frame in the window. The window height is an upper
    /// bound for the page's own viewport, so a few extra rows may be built, never too few.
    private func updateVisible(_ frame: CGRect) {
        guard !tracks.isEmpty, rowHeight > 0 else {
            visibleRange = 0..<0
            return
        }
        let overscan = 8
        let top = max(0, -frame.minY)
        let bottom = min(frame.height, viewportHeight - frame.minY)
        let first = max(0, Int((top / rowHeight).rounded(.down)) - overscan)
        let last = min(tracks.count, Int((max(bottom, top) / rowHeight).rounded(.up)) + overscan)
        let range = first..<max(first, last)
        if range != visibleRange { visibleRange = range }
    }

    private func selectedTracks(including track: Track) -> [Track] {
        guard let id = track.id, selection.contains(id), selection.count > 1 else { return [track] }
        return tracks.filter { selection.contains($0.id ?? -1) }
    }
}

/// The last measured frame, kept off the view's state: scrolling changes it every frame and only the visible range
/// (which changes once per row) should redraw the list.
private final class FrameBox {
    var frame: CGRect = .zero
}

struct TrackRow: View {
    var track: Track
    var index: Int
    var style: TrackList.Style
    var isSelected: Bool
    var showsQuality = false
    var showsFavouriteDate = false
    var isCompact = false
    /// Fixed height from the list, so offscreen rows can be reserved without building them.
    var rowHeight: CGFloat = 0
    /// Songs the "⋯" menu acts on: the multi-selection when this row is part of it, otherwise this song.
    var menuTracks: () -> [Track] = { [] }
    var contextAlbumKey: String? = nil
    /// Starts playback at this row (queueing the rest of the list).
    var onPlay: () -> Void
    @Environment(AppModel.self) private var model
    @State private var isHovering = false
    @State private var isHoveringPlayCell = false

    static let playCellWidth: CGFloat = 34
    static let rowLeadingPadding: CGFloat = 10

    private func playOrToggle(isCurrent: Bool) {
        if isCurrent { model.player.togglePlayPause() } else { onPlay() }
    }

    /// The play strip is an overlay with its own hover tracking; while the pointer is on it the row's own hover reports
    /// false, so the row counts as hovered when either one is.
    private var isRowHovered: Bool { isHovering || isHoveringPlayCell }

    /// Width of the leading play target: padding plus the number column (albums) or the song's cover (playlists).
    private var playTargetWidth: CGFloat {
        Self.rowLeadingPadding + (style == .album ? Self.playCellWidth : Self.artworkSize)
    }

    static let artworkSize: CGFloat = 34

    var body: some View {
        let isCurrent = model.player.current?.id == track.id
        let isPlaying = isCurrent && model.player.state == .playing
        HStack(spacing: 12) {
            // Icons only; the click target is the full-height leading strip overlaid on the row (see below).
            if style == .album {
                ZStack {
                    if isRowHovered {
                        Image(systemName: isCurrent && isPlaying ? "pause.fill" : "play.fill")
                            .foregroundStyle(isCurrent ? Color.brand : .primary)
                    } else if isCurrent {
                        Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                            .foregroundStyle(Color.brand)
                            .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                    } else {
                        Text(track.trackNumber.map(String.init) ?? "")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12).monospacedDigit())
                .frame(width: Self.playCellWidth, height: 22)
                .background {
                    Circle()
                        .fill(.primary.opacity(isHoveringPlayCell ? 0.1 : 0))
                        .frame(width: 26, height: 26)
                }
            } else {
                // Playlists: play / pause (on hover) and the playing speaker sit on the song's cover.
                ArtworkImage(hash: track.artworkHash, size: .small, cornerRadius: 4)
                    .frame(width: Self.artworkSize, height: Self.artworkSize)
                    .overlay {
                        CoverPlayOverlay(isRowHovered: isRowHovered, isTargetHovered: isHoveringPlayCell,
                                         isCurrent: isCurrent, isPlaying: isPlaying)
                    }
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(track.title)
                    .font(.system(size: isCompact ? 12 : 13, weight: isCurrent ? .semibold : .regular))
                    .lineLimit(1)
                // A compilation's songs name their artists even without an album artist set.
                if style == .playlist || (track.artist != nil && track.artist != track.albumArtist && (track.albumArtist != nil || track.isCompilation)) {
                    Text(style == .playlist ? "\(track.displayArtist) — \(track.displayAlbum)" : track.displayArtist)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if showsQuality {
                AudioQualityButton(track: track, isMini: true, isCompactText: true)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if showsFavouriteDate, let date = track.dateFavourited {
                FavouriteDateLabel(date: date)
                    .font(.system(size: 11))
            }
            if track.isLoved {
                Image(systemName: "heart.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.pink)
            }
            Text(formatDuration(track.duration))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(.secondary)
            // Always visible, with a hover container: a control that only appears on hover is hard to discover.
            TrackMenuButton(tracks: menuTracks, contextAlbumKey: contextAlbumKey)
        }
        .padding(.horizontal, Self.rowLeadingPadding)
        .padding(.vertical, isCompact ? 5 : (style == .album ? 9 : 6))
        .frame(height: rowHeight > 0 ? rowHeight : nil)
        .background(isSelected ? Color.brand.opacity(0.18) : (isRowHovered ? Color.primary.opacity(0.05) : .clear), in: .rect(cornerRadius: 6))
        .onHover { isHovering = $0 }
        // Play target: the row's whole leading strip (padding + icon column or cover, full row height). A real view rather
        // than an enlarged contentShape, which SwiftUI does not hit test outside the view's own frame. High priority
        // so it wins over the row's double-click, selection and drag gestures, and it works before hover registers.
        .overlay(alignment: .leading) {
            Color.clear
                .frame(width: playTargetWidth)
                .contentShape(.rect)
                .onHover { isHoveringPlayCell = $0 }
                .highPriorityGesture(TapGesture().onEnded { playOrToggle(isCurrent: isCurrent) })
                .help(isCurrent && isPlaying ? "Pause" : "Play")
                .accessibilityElement()
                .accessibilityLabel(isCurrent && isPlaying ? "Pause" : "Play \(track.title)")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { playOrToggle(isCurrent: isCurrent) }
                #if DEBUG
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    if let id = track.id { DebugHitTargets.playCells[id] = frame }
                }
                #endif
        }
    }
}

/// Play / pause and the playing speaker drawn over a song's cover (playlist rows, Up Next): play or pause while the row
/// is hovered, the animated speaker on the current song otherwise.
struct CoverPlayOverlay: View {
    var isRowHovered: Bool
    /// The pointer is on the play target itself: the scrim darkens a little.
    var isTargetHovered: Bool
    var isCurrent: Bool
    var isPlaying: Bool
    var cornerRadius: CGFloat = 4

    var body: some View {
        if isRowHovered || isCurrent {
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(.black.opacity(isTargetHovered ? 0.55 : 0.4))
                Group {
                    if isRowHovered {
                        Image(systemName: isCurrent && isPlaying ? "pause.fill" : "play.fill")
                    } else {
                        Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                            .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                    }
                }
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            }
            .allowsHitTesting(false)
        }
    }
}

/// "⋯" button opening the same menu as a right click.
struct TrackMenuButton: View {
    var tracks: () -> [Track]
    var contextAlbumKey: String? = nil
    /// A 16 pt hit target for dense rows (the songs table), instead of the 22 pt one.
    var isCompact = false
    @State private var isHovering = false

    var body: some View {
        Menu {
            TrackContextMenu(tracks: tracks(), contextAlbumKey: contextAlbumKey)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: isCompact ? 11 : 13, weight: .semibold))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: isCompact ? 16 : 22, height: isCompact ? 16 : 22)
                .background(Circle().fill(.primary.opacity(isHovering ? 0.1 : 0)))
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovering = $0 }
        .help("More actions (or right-click the song)")
        .accessibilityLabel("More")
        #if DEBUG
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            if let id = tracks().first?.id { DebugHitTargets.menuButtons[id] = frame }
        }
        #endif
    }
}

struct TrackContextMenu: View {
    var tracks: [Track]
    /// Album page the menu is shown on, if any: "Go to Album" is left out there.
    var contextAlbumKey: String? = nil
    @Environment(AppModel.self) private var model

    var body: some View {
        Button("Play") { model.play(tracks) }
        Button("Play Next") { model.playNext(tracks) }
        Button("Mix Next" + model.shortcuts.hint(.mixNext)) { model.mixNext(tracks) }
        Button("Start Auto Mix") { model.mix(tracks) }
        Button("Add to Up Next") { model.addToUpNext(tracks) }
        Divider()
        if tracks.count == 1, let track = tracks.first {
            Button((track.isLoved ? "Undo Love" : "Love") + model.shortcuts.hint(.love)) { model.toggleLoved(track) }
        }
        Menu("Add to Playlist") {
            Button("New Playlist") { model.newPlaylist(with: tracks) }
            Divider()
            ForEach(model.playlists.filter { !$0.isSmart }) { playlist in
                Button(playlist.name) { model.add(tracks, to: playlist) }
            }
        }
        Divider()
        // Only when every song shares the artist or album.
        if let artist = Set(tracks.map(\.artistPageName)).onlyElement, let artist {
            Button("Go to Artist") { model.showArtist(artist) }
        }
        if let albumKey = Set(tracks.map(\.albumKey)).onlyElement, albumKey != contextAlbumKey {
            Button("Go to Album") { model.showAlbum(albumKey: albumKey) }
        }
        Divider()
        Button("Get Info…") { model.getInfo(tracks) }
        if tracks.count == 1, let track = tracks.first {
            Button("Credits…") { model.creditsTrack = track }
            Button("Detect BPM & Key") { model.detectBPM(for: track) }
                .disabled(track.gridLocked == true)
            Button("Edit Beat Grid…") { model.gridEditorTrack = track }
        }
        Button("Fix Metadata…") { model.metadata.review(tracks) }
        Button("Show in Finder") { model.showInFinder(tracks) }
        SendToMenu(source: .tracks(tracks))
    }
}

/// Missing dates stay at the end even when switching from newest to oldest.
struct FavouriteDateComparator: SortComparator {
    var order: SortOrder = .reverse

    func compare(_ lhs: Date?, _ rhs: Date?) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (left?, right?): order == .reverse ? right.compare(left) : left.compare(right)
        case (nil, nil): .orderedSame
        case (nil, _): .orderedDescending
        case (_, nil): .orderedAscending
        }
    }
}

struct FavouriteDateLabel: View {
    let date: Date

    var body: some View {
        Text(date, format: .dateTime.day().month(.abbreviated).year())
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .help(date.formatted(date: .long, time: .shortened))
            .accessibilityLabel("Favourited \(date.formatted(date: .long, time: .shortened))")
    }
}

extension Track {
    var dateFavourited: Date? { isLoved ? lovedAt : nil }

    /// Name of the song's page under Artists (album artist first, as the Artists list groups them). Nil for
    /// compilations, which are not listed under an artist.
    var artistPageName: String? {
        guard !isCompilation else { return nil }
        for name in [albumArtist, artist] {
            if let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        }
        return "Unknown Artist"
    }
}

extension Set {
    /// The element when the set has exactly one.
    var onlyElement: Element? { count == 1 ? first : nil }
}

/// "Play Next" and "Add to Up Next" for an album or playlist menu.
struct QueueMenuItems: View {
    var source: AppModel.SongSource
    var orderedTracks: [Track]? = nil
    @Environment(AppModel.self) private var model

    var body: some View {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            if let orderedTracks { model.playNext(orderedTracks) } else { model.enqueue(source, next: true) }
        }
        Button("Add to Up Next", systemImage: "text.line.last.and.arrowtriangle.forward") {
            if let orderedTracks { model.addToUpNext(orderedTracks) } else { model.enqueue(source, next: false) }
        }
        SendToMenu(source: source.sendSource)
    }
}
