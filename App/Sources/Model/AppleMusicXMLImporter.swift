import Foundation
import LibraryKit
import Observation

/// Reads favourites out of a Music / iTunes Library.xml export and applies them to the local library.
///
/// The XML stores a Favorited flag but its file URLs point at where the music used to live. Tracks are matched
/// by path, then file name plus size, then a file name that is unique in the library (see TrackMatcher).
@MainActor
@Observable
final class AppleMusicXMLImporter {
    private(set) var isWorking = false
    private(set) var report = ""

    func importFavorites(from url: URL, database: LibraryDatabase) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        let result = await Task.detached(priority: .utility) { () -> Result<[AppleMusicXMLTrack], Error> in
            do { return .success(try AppleMusicXML.favorites(from: url)) }
            catch { return .failure(error) }
        }.value

        switch result {
        case .failure(let error):
            report = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
        case .success(let favorites):
            guard !favorites.isEmpty else {
                report = "No favourites found in \(url.lastPathComponent)."
                return
            }
            do {
                let matcher = TrackMatcher(tracks: try database.trackLocations())
                let incoming = favorites.compactMap { track in
                    track.filePath.map { (path: $0, fileSize: track.size) }
                }
                let (ids, summary) = matcher.matchAll(incoming)
                try database.setLoved(true, trackIds: ids)
                report = "Found \(favorites.count) favourites; loved \(summary.matched) local songs "
                    + "(\(summary.exactPath) by path, \(summary.nameAndSize) by name and size, \(summary.uniqueName) by name). "
                    + "\(summary.unmatched) had no local match."
            } catch {
                report = "Favourites import failed: \(error.localizedDescription)"
            }
        }
    }
}
