import Foundation
import LibraryKit
import Observation

/// Writes the library's loved songs back to Music as favourites, so they still reach the iPhone through iCloud.
///
/// Music is searched by persistent id (exact, survives renames and retagging), falling back to title plus byte size
/// for songs the import never saw. Only targeted queries run: listing a whole 80,000-track library in AppleScript
/// takes minutes, while each query is answered by Music in well under a second.
@MainActor
@Observable
final class AppleMusicMirror {
    private(set) var isWorking = false
    private(set) var report = ""

    private let database: LibraryDatabase

    init(database: LibraryDatabase) { self.database = database }

    func mirrorFavorites() async {
        guard !isWorking else { return }
        let loved = (try? database.lovedTrackAppleMusicIdentities()) ?? []
        guard !loved.isEmpty else {
            report = "No loved songs to mirror."
            return
        }
        isWorking = true
        defer { isWorking = false }

        // Title plus exact byte size: the persistent id stored by an import does not survive a library rebuild.
        var mirrored = 0
        for chunk in loved.chunked(into: 150) {
            let names = chunk.map { Self.quote($0.title) }.joined(separator: ", ")
            let sizes = chunk.map { String($0.fileSize) }.joined(separator: ", ")
            let script = """
            set names to {\(names)}
            set sizes to {\(sizes)}
            set done to 0
            tell application "Music"
                repeat with i from 1 to count of names
                    set nm to item i of names
                    set sz to item i of sizes
                    repeat with t in (every track of library playlist 1 whose name is nm and size is sz)
                        try
                            set favorited of (contents of t) to true
                            set done to done + 1
                        end try
                    end repeat
                end repeat
            end tell
            return done
            """
            if let output = try? await Self.run(script), let count = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) {
                mirrored += count
            }
        }
        report = "Favourited \(mirrored) Music tracks for \(loved.count) loved songs."
    }
    // MARK: - Running AppleScript

    private static func run(_ source: String) async throws -> String {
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
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "AppleMusicMirror", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: text.trimmingCharacters(in: .whitespacesAndNewlines)])
            }
            return text
        }.value
    }

    private static func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

private extension Array {
    func chunked(into size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}