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

    /// Mirrors every loved song to Music.app in batches, so favourites reach the iPhone.
    /// One script holding thousands of file literals compiles slowly and can fail, so it goes in chunks.
    func mirrorAllFavorites() async {
        guard !isWorking else { return }
        let paths = (try? database.lovedTrackPaths()) ?? []
        guard !paths.isEmpty else {
            report = "No loved songs to mirror."
            return
        }
        isWorking = true
        defer { isWorking = false }
        var mirrored = 0
        for chunk in paths.chunked(into: 100) {
            let items = chunk.map { "POSIX file \(quote($0))" }.joined(separator: ", ")
            let script = """
            tell application "Music"
                set done to 0
                repeat with p in {\(items)}
                    try
                        set t to (first track of library playlist 1 whose location is p)
                        set favorited of t to true
                        set done to done + 1
                    end try
                end repeat
                return done
            end tell
            """
            if let output = try? await run(script), let count = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) {
                mirrored += count
            }
        }
        report = "Mirrored \(mirrored) of \(paths.count) favourites to Apple Music."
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
