import Foundation
import Testing
@testable import PlayerCore

struct PlayQueueTests {
    static func items(_ count: Int) -> [PlayableItem] {
        (1...count).map {
            PlayableItem(id: Int64($0), url: URL(fileURLWithPath: "/m/\($0).flac"), title: "T\($0)", artist: "A", album: "B", duration: 100)
        }
    }

    @Test func advancesAndStopsAtEnd() {
        var queue = PlayQueue()
        queue.set(Self.items(3), startAt: 1)
        #expect(queue.current?.id == 2)
        #expect(queue.nextForAutoAdvance?.id == 3)
        #expect(queue.advanceAfterEnd()?.id == 3)
        #expect(queue.nextForAutoAdvance == nil)
        #expect(queue.advanceAfterEnd() == nil)
        #expect(queue.current == nil)
    }

    @Test func repeatModes() {
        var queue = PlayQueue()
        queue.set(Self.items(2), startAt: 1)
        queue.repeatMode = .all
        #expect(queue.nextForAutoAdvance?.id == 1)
        #expect(queue.advanceAfterEnd()?.id == 1)
        queue.repeatMode = .one
        #expect(queue.nextForAutoAdvance?.id == 1)
        #expect(queue.advanceAfterEnd()?.id == 1)
        // Next button escapes repeat-one.
        #expect(queue.nextForSkip?.id == 2)
        #expect(queue.skipForward()?.id == 2)
    }

    @Test func movingUpcomingSongsKeepsThePlayingOccurrence() {
        var queue = PlayQueue()
        let songs = Self.items(4)
        queue.set([songs[0], songs[1], songs[0], songs[2], songs[3]], startAt: 2)
        queue.move(fromOffsets: IndexSet(integer: 4), toOffset: 3)
        #expect(queue.currentIndex == 2)
        #expect(queue.nextForSkip?.id == 4)
        queue.move(fromOffsets: IndexSet([0, 2]), toOffset: 5)
        #expect(queue.currentIndex == 4)
        #expect(queue.nextForSkip == nil)
        queue.repeatMode = .one
        #expect(queue.nextForSkip?.id == 2)
        #expect(queue.nextForAutoAdvance?.id == 1)
    }

    @Test func shuffleKeepsStartFirstAndRestoresOrder() {
        var queue = PlayQueue()
        var generator = SeededGenerator(seed: 42)
        queue.set(Self.items(10), startAt: 4, shuffle: true, using: &generator)
        #expect(queue.current?.id == 5)
        #expect(Set(queue.items.map(\.id)) == Set(1...10))
        queue.setShuffle(false)
        #expect(queue.items.map(\.id) == Array(1...10))
        #expect(queue.current?.id == 5)
    }

    @Test func playNextAndLater() {
        var queue = PlayQueue()
        queue.set(Self.items(3), startAt: 0)
        let extra = PlayableItem(id: 99, url: URL(fileURLWithPath: "/m/99.mp3"), title: "X", artist: "A", album: "B", duration: 1)
        queue.playNext([extra])
        #expect(queue.upcoming.first?.id == 99)
        var extra2 = extra
        extra2.id = 100
        queue.playLater([extra2])
        #expect(queue.items.last?.id == 100)
    }

    @Test func removingBeforeCurrentKeepsCurrent() {
        var queue = PlayQueue()
        queue.set(Self.items(4), startAt: 2)
        queue.remove(at: 0)
        #expect(queue.current?.id == 3)
        queue.move(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        #expect(queue.current?.id == 3)
        #expect(queue.items.first?.id == 4)
    }
}

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}

extension PlayQueueTests {
    @Test func positionTicksAndMetadataLeaveSnapshotRevisionUnchanged() {
        var queue = PlayQueue()
        let items = Self.items(5)
        queue.set(items)
        let saved = queue.snapshot
        let revision = queue.snapshotRevision
        var correction = items[1]
        correction.bpm = 128
        queue.updateMetadata(correction)
        queue.repeatMode = .off
        queue.setShuffle(false)
        queue.remove(at: 0) // Can't remove the current track.
        _ = queue.jump(to: 0)
        _ = queue.nextForAutoAdvance
        #expect(queue.snapshot == saved)
        #expect(queue.snapshotRevision == revision)
        #expect(queue.items[1].bpm == 128)
    }

    @Test func persistedQueueChangesInvalidateSnapshotRevision() {
        var queue = PlayQueue()
        let items = Self.items(8)
        func check(_ change: (inout PlayQueue) -> Void) {
            let before = queue.snapshotRevision
            change(&queue)
            #expect(queue.snapshotRevision != before)
        }
        check { $0.set(Array(items.prefix(4))) }
        check { $0.set(Array(items.prefix(5))) }
        check { $0.playNext([items[5]]) }
        check { $0.playLater([items[6]]) }
        check { $0.move(fromOffsets: IndexSet(integer: 1), toOffset: 3) }
        check { $0.remove(at: 1) }
        check { $0.repeatMode = .all }
        check { _ = $0.skipForward() }
        check { _ = $0.advanceAfterEnd() }
        check { $0.setShuffle(true) }
        let saved = queue.snapshot
        check { $0.removeUpcoming() }
        let available = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        check { $0.restore(saved, items: available) }
        #expect(queue.snapshot == saved)
        check { $0.clear() }
    }

    @Test func snapshotRestoresTheQueue() throws {
        var queue = PlayQueue()
        var generator = SeededGenerator(seed: 7)
        queue.set(Self.items(6), startAt: 2, shuffle: true, using: &generator)
        queue.repeatMode = .all
        queue.playNext([Self.items(9)[8]])
        let saved = try JSONDecoder().decode(PlayQueue.Snapshot.self, from: JSONEncoder().encode(queue.snapshot))

        var restored = PlayQueue()
        let all = Dictionary(uniqueKeysWithValues: Self.items(9).map { ($0.id, $0) })
        restored.restore(saved, items: all)
        #expect(restored.items == queue.items && restored.current == queue.current)
        #expect(restored.isShuffled && restored.repeatMode == .all)
        // Turning shuffle off goes back to the original order, as before the restart.
        restored.setShuffle(false)
        queue.setShuffle(false)
        #expect(restored.items == queue.items)
    }

    @Test func snapshotSkipsRemovedSongs() {
        var queue = PlayQueue()
        queue.set(Self.items(5), startAt: 2)
        var available = Dictionary(uniqueKeysWithValues: Self.items(5).map { ($0.id, $0) })
        available[1] = nil
        available[3] = nil   // the current song is gone: the next remaining one becomes current
        var restored = PlayQueue()
        restored.restore(queue.snapshot, items: available)
        #expect(restored.items.map(\.id) == [2, 4, 5])
        #expect(restored.current?.id == 4)

        restored.restore(queue.snapshot, items: [:])
        #expect(restored.items.isEmpty && restored.current == nil)
    }
}
