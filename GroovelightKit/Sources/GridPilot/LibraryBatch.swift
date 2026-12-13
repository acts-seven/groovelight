import Darwin
import Foundation
import LibraryKit

struct LibraryBatch: Sendable {
    private typealias Song = BatchAnalysisCache.Song
    private typealias Fingerprint = BatchAnalysisCache.Fingerprint
    private let library: URL
    private let workers: Int
    private let limit: Int
    private static let bufferLimit: Int64 = 192 * 1024 * 1024

    init?(arguments: [String]) {
        guard arguments.count >= 2 else { return nil }
        library = URL(fileURLWithPath: arguments[0], isDirectory: false)
        var options = arguments.dropFirst()
        switch options.removeFirst() {
        case "--plan": limit = 0
        case "--all": limit = .max
        case "--limit":
            guard let raw = options.popFirst(), let n = Int(raw), n > 0 else { return nil }
            limit = n
        default: return nil
        }
        if options.isEmpty {
            workers = 2
        } else {
            guard options.count == 2, options.first == "--workers",
                  let n = Int(options.last ?? ""), (1...6).contains(n) else { return nil }
            workers = n
        }
    }

    private enum Outcome: Sendable {
        case measured(Fingerprint, AudioAnalysis, Data)
        case failed(Int64, String)
    }

    private struct Progress {
        var saved = 0, skipped = 0, failed = 0
        var bytes: Int64 = 0
        var offlineVolumes = Set<String>()
        let start = ProcessInfo.processInfo.systemUptime
        var count: Int { saved + skipped + failed }

        /// A missing album must not prevent every subsequent album from being analysed on each restart.
        mutating func readFailed(_ song: Song, _ error: Error) {
            let parts = song.path.split(separator: "/", maxSplits: 2)
            if parts.count == 3, parts[0] == "Volumes" {
                let root = "/Volumes/\(parts[1])/"
                if !FileManager.default.fileExists(atPath: root), offlineVolumes.insert(root).inserted {
                    FileHandle.standardError.write(Data("Source volume unavailable. Skipping it until the next run.\n".utf8))
                }
            }
            failed += 1
            FileHandle.standardError.write(Data("Track \(song.id) failed. \(error.localizedDescription)\n".utf8))
        }

        mutating func record(_ result: Outcome, in store: BatchAnalysisCache) throws {
            switch result {
            case let .measured(key, analysis, overview):
                try store.save(key, analysis: analysis, overview: overview)
                saved += 1
                bytes += key.bytes
            case let .failed(id, message):
                failed += 1
                FileHandle.standardError.write(Data("Track \(id) failed. \(message)\n".utf8))
            }
        }

        func report(total: Int) {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let line = "\(count)/\(total) saved=\(saved) cached=\(skipped) failed=\(failed) bytes=\(bytes) seconds=\(String(format: "%.2f", elapsed))\n"
            FileHandle.standardOutput.write(Data(line.utf8))
        }
    }

    /// Read each buffered source once. Don't let a multi-terabyte scan displace the system file cache.
    private static func read(_ key: Fingerprint) throws -> Data {
        let file = try FileHandle(forReadingFrom: key.url)
        defer { try? file.close() }
        _ = fcntl(file.fileDescriptor, F_NOCACHE, 1)
        // Tell macOS the entire bounded region is needed so the disk can issue larger reads.
        // Some filesystems ignore these hints. The normal read below still checks every byte.
        if let count = Int32(exactly: key.bytes), count > 0 {
            _ = fcntl(file.fileDescriptor, F_RDAHEAD, 1)
            var request = radvisory(ra_offset: 0, ra_count: count)
            _ = fcntl(file.fileDescriptor, F_RDADVISE, &request)
        }
        guard let data = try file.read(upToCount: Int(key.bytes)), data.count == key.bytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    private static func measure(_ song: Song, _ key: Fingerprint, data: Data?) throws -> Outcome {
        do {
            try Task.checkCancellation()
            let result = try TempoAnalyzer.analyzeForBatch(url: key.url, start: song.startTime,
                                                          end: song.endTime, data: data)
            try Task.checkCancellation()
            guard try song.fingerprint() == key else {
                return .failed(song.id, "Source changed during analysis")
            }
            return .measured(key, result.analysis, result.overview)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed(song.id, error.localizedDescription)
        }
    }

    func run() async throws -> Int {
        let tracks = try BatchAnalysisCache.tracks(libraryURL: library)
        let bytes = tracks.reduce(Int64(0)) { $0 + $1.fileSize }
        let hours = tracks.reduce(0.0) { $0 + $1.duration } / 3600
        let large = tracks.lazy.filter { $0.fileSize > Self.bufferLimit }.count
        let plan = "eligible=\(tracks.count) sourceBytes=\(bytes) hours=\(String(format: "%.2f", hours)) streamed=\(large) workers=\(workers)\n"
        FileHandle.standardOutput.write(Data(plan.utf8))
        guard limit > 0, !tracks.isEmpty else { return 0 }
        let store = try BatchAnalysisCache(libraryURL: library)
        let selection = tracks.prefix(limit)
        var progress = Progress()
        var nextReport = 100
        try await withThrowingTaskGroup(of: Outcome.self) { group in
            var active = 0
            var cueBuffer = BatchAnalysisCache.CueBuffer()
            for index in selection.indices {
                let song = selection[index]
                // Drop the previous source even when its last CUE entries were already cached.
                if index > selection.startIndex, selection[index - 1].path != song.path {
                    cueBuffer = BatchAnalysisCache.CueBuffer()
                }
                try Task.checkCancellation()
                if progress.count >= nextReport {
                    progress.report(total: selection.count)
                    nextReport += 100
                }
                if progress.offlineVolumes.contains(where: { song.path.hasPrefix($0) }) {
                    progress.failed += 1
                    continue
                }
                let process = ProcessInfo.processInfo
                while process.thermalState == .serious || process.thermalState == .critical {
                    try await Task.sleep(for: .seconds(15))
                }
                let key: Fingerprint
                do {
                    key = try song.fingerprint()
                } catch {
                    progress.readFailed(song, error)
                    continue
                }
                if try store.contains(key) {
                    progress.skipped += 1
                    continue
                }

                // Slots include the next read. An oversized file gets the drive to itself.
                let stream = key.bytes > Self.bufferLimit
                let slots = stream || process.isLowPowerModeEnabled || process.thermalState != .nominal ? 1 : workers
                while active >= slots, let done = try await group.next() {
                    active -= 1
                    try progress.record(done, in: store)
                }
                if stream {
                    cueBuffer = BatchAnalysisCache.CueBuffer()
                    try progress.record(Self.measure(song, key, data: nil), in: store)
                } else {
                    let data: Data
                    do {
                        let share = index + 1 < selection.endIndex && selection[index + 1].path == song.path
                        data = try cueBuffer.read(key, keep: share) { try Self.read(key) }
                    } catch {
                        progress.readFailed(song, error)
                        continue
                    }
                    group.addTask(priority: .utility) { try Self.measure(song, key, data: data) }
                    active += 1
                }
            }
            for try await done in group {
                try progress.record(done, in: store)
            }
        }
        progress.report(total: selection.count)
        return progress.failed
    }
}
