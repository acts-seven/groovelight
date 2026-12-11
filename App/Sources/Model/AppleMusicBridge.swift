import AppKit
import Foundation
import LibraryKit
import Observation

/// Keeps Apple Music as the source of truth for favourites, so loved songs still reach the iPhone.
///
/// nu-music scans the files itself (fast, and it never moves them) but favourites are mirrored to Music.app with
/// AppleScript. Changes are optimistic in the UI and written asynchronously, so favouriting never waits on the bridge.
@MainActor
@Observable
final class AppleMusicBridge {
    enum BridgeError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self { case .failed(let message): return message }
        }
    }

    private(set) var isWorking = false
    private(set) var report = ""

    private let database: LibraryDatabase
    /// Favourite writes are chained, so two osascript runs never drive Music.app at the same time.
    private var pendingWrite: Task<Void, Never>?

    init(database: LibraryDatabase) { self.database = database }

    // MARK: - Import

    /// Pulls the favourited tracks out of Music.app and marks the matching local files as loved.
    func importFavorites() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let script = """
            tell application "Music"
                if not (exists library playlist 1) then return ""
                set out to ""
                repeat with t in (every track of library playlist 1 whose favorited is true)
                    try
                        set out to out & (POSIX path of (location of t)) & linefeed
                    end try
                end repeat
                return out
            end tell
            """
            let output = try await run(script)
            let paths = output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
            // Music.app may still hold the pre-move paths, so match by path, then name and size, then unique name.
            let matcher = TrackMatcher(tracks: try database.trackLocations())
            let (ids, summary) = matcher.matchAll(paths.map { (path: $0, fileSize: nil) })
            try database.setLoved(true, trackIds: ids)
            report = "Imported \(summary.matched) of \(paths.count) favourites from Apple Music."
        } catch {
            report = "Apple Music favourites import failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Export

    /// Mirrors one favourite change back to Music.app. Adds the file to the library if it isn't there yet.
    /// Writes are queued: the next one starts only when the previous AppleScript has finished.
    func setFavorite(path: String, loved: Bool) async {
        let previous = pendingWrite
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await self.writeFavorite(path: path, loved: loved)
        }
        pendingWrite = task
        await task.value
    }

    private func writeFavorite(path: String, loved: Bool) async {
        let escaped = quote(path)
        let script = """
        tell application "Music"
            set p to POSIX file \(escaped)
            try
                set t to (first track of library playlist 1 whose location is p)
            on error
                set t to (add (POSIX file \(escaped)) to library playlist 1)
            end try
            set favorited of t to \(loved ? "true" : "false")
        end tell
        """
        _ = try? await run(script)
    }

    /// Mirrors every loved song to Music.app, so favourites reach the iPhone.
    ///
    /// Searching Music's 80,000 tracks once per favourite would take hours in AppleScript. Instead the locations are
    /// read in one pass, matched here, and written back in batches by row index.
    func mirrorAllFavorites() async {
        guard !isWorking else { return }
        let loved = (try? database.lovedTrackPaths()) ?? []
        guard !loved.isEmpty else {
            report = "No loved songs to mirror."
            return
        }
        isWorking = true
        defer { isWorking = false }

        do {
            // One Apple event for every location (per-track calls would be 76,000 events), and a list joined once
            // at the end instead of quadratic string concatenation.
            let listing = try await run("""
            tell application "Music"
                set locs to location of every track of library playlist 1
                set out to {}
                set i to 0
                repeat with l in locs
                    set i to i + 1
                    try
                        set end of out to (i as text) & tab & (POSIX path of l)
                    end try
                end repeat
                set AppleScript's text item delimiters to linefeed
                return out as text
            end tell
            """)
            var indexByPath: [String: Int] = [:]
            for line in listing.split(whereSeparator: \.isNewline) {
                let parts = line.split(separator: "\t", maxSplits: 1)
                guard parts.count == 2, let index = Int(parts[0]) else { continue }
                indexByPath[String(parts[1])] = index
            }
            let indices = loved.compactMap { indexByPath[$0] }
            guard !indices.isEmpty else {
                report = "None of the \(loved.count) loved songs are in Music.app yet."
                return
            }
            for batch in stride(from: 0, to: indices.count, by: 250) {
                let slice = indices[batch..<min(batch + 250, indices.count)]
                _ = try await run("""
                tell application "Music"
                    repeat with i in {\(slice.map(String.init).joined(separator: ", "))}
                        try
                            set favorited of track i of library playlist 1 to true
                        end try
                    end repeat
                end tell
                """)
            }
            report = "Mirrored \(indices.count) favourites to Apple Music."
        } catch {
            report = "Could not mirror favourites: \(error.localizedDescription)"
        }
    }

    // MARK: - Running AppleScript

    private func run(_ source: String) async throws -> String {
        try await Task.detached(priority: .utility) {
            let url = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("nu-music-\(UUID().uuidString).applescript")
            try source.write(to: url, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: url) }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = [url.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self)
            guard process.terminationStatus == 0 else { throw BridgeError.failed(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return text
        }.value
    }

    private func quote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

private extension Array {
    /// Splits into chunks of at most `size`, for AppleScript batches.
    func chunked(into size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        return stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
