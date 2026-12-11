import Foundation
import Testing
@testable import LibraryKit

#if os(macOS)
@Suite struct FastFileWalkerTests {
    @Test func findsTheSameFilesAsFileManager() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("walker-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default

        func write(_ relative: String, bytes: Int) throws {
            let url = root.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(repeating: 7, count: bytes).write(to: url)
        }

        try write("a.aif", bytes: 10)
        try write("artist/album/b.wav", bytes: 20)
        try write("artist/album/c.mp3", bytes: 30)
        try write(".hidden/d.aif", bytes: 40)
        try write("artist/.DS_Store", bytes: 1)
        try write("thing.app/inside.aif", bytes: 50)

        // /var is a symlink to /private/var: compare by components, not by prefix.
        let rootDepth = root.resolvingSymlinksInPath().pathComponents.count
        func relative(_ url: URL) -> String {
            url.resolvingSymlinksInPath().pathComponents.dropFirst(rootDepth).joined(separator: "/")
        }
        let walked = FastFileWalker.walk(root).map { relative($0.url) }.sorted()

        var expected: [String] = []
        let keys: [URLResourceKey] = [.isRegularFileKey]
        let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                       options: [.skipsHiddenFiles, .skipsPackageDescendants])!
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                expected.append(relative(url))
            }
        }

        #expect(walked == expected.sorted(), "walked: \(walked) expected: \(expected.sorted())")
    }

    @Test func reportsSizeAndModificationDate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("walker-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("song.aif")
        try Data(repeating: 3, count: 123).write(to: file)

        let entry = try #require(FastFileWalker.walk(root).first)
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        #expect(entry.size == Int64(values.fileSize ?? 0))
        #expect(abs(entry.modifiedAt.timeIntervalSince(values.contentModificationDate ?? .distantPast)) < 2)
    }
}
#endif