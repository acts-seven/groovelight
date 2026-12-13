import Foundation
import LibraryKit
import Observation

/// Read a user-selected library export without opening or controlling Music.
@MainActor
@Observable
final class AppleMusicXMLImporter {
    private(set) var isWorking = false
    private(set) var report = ""

    func importFavorites(from url: URL, database: LibraryDatabase) async {
        guard !isWorking else { return }
        isWorking = true
        report = ""
        defer { isWorking = false }

        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        do {
            let result = try await Task.detached(priority: .utility) {
                try database.importAppleMusicFavorites(from: url)
            }.value
            if result.found == 0 {
                report = "No favourites found in \(url.lastPathComponent)."
            } else {
                let found = result.found == 1 ? "1 favourite" : "\(result.found) favourites"
                let added = result.added == 1 ? "1 song" : "\(result.added) songs"
                report = "Found \(found) in \(url.lastPathComponent). Added \(added) to Loved Songs."
                if result.unmatched > 0 {
                    report += " Couldn’t match \(result.unmatched) to a local song."
                }
            }
        } catch {
            report = "Could not import \(url.lastPathComponent). \(error.localizedDescription)"
        }
    }
}
