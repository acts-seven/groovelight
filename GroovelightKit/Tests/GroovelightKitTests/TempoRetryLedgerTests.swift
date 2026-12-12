import Foundation
import Testing
@testable import LibraryKit

struct TempoRetryLedgerTests {
    private static let date = Date(timeIntervalSinceReferenceDate: 1_000_000)

    @Test func failuresCountUpToDead() {
        var ledger = TempoRetryLedger()
        #expect(ledger.recordFailure(7, reason: "cannot read", at: Self.date) == 1)
        #expect(!ledger.isDead(7))
        #expect(ledger.recordFailure(7, reason: "cannot read", at: Self.date) == 2)
        #expect(!ledger.isDead(7))
        #expect(ledger.recordFailure(7, reason: "cannot read", at: Self.date) == 3)
        #expect(ledger.isDead(7))
        #expect(ledger.deadIds == [7])
        // Other songs are unaffected.
        #expect(!ledger.isDead(8))
    }

    @Test func successForgetsTheFailures() {
        var ledger = TempoRetryLedger()
        _ = ledger.recordFailure(1, reason: "boom", at: Self.date)
        _ = ledger.recordFailure(1, reason: "boom", at: Self.date)
        ledger.recordSuccess(1)
        #expect(ledger.attempts(for: 1) == 0)
        #expect(!ledger.isDead(1))
        #expect(ledger.isEmpty)
    }

    @Test func survivesJSON() throws {
        var ledger = TempoRetryLedger()
        _ = ledger.recordFailure(2, reason: "truncated", at: Self.date)
        _ = ledger.recordFailure(9, reason: nil, at: Self.date)
        _ = ledger.recordFailure(9, reason: nil, at: Self.date)
        let data = try JSONEncoder().encode(ledger)
        let back = try JSONDecoder().decode(TempoRetryLedger.self, from: data)
        #expect(back == ledger)
        #expect(back.attempts(for: 9) == 2)
    }

    @Test func savesAndLoadsBesideTheLibrary() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let url = folder.appendingPathComponent("TempoRetries.json")
        defer { try? FileManager.default.removeItem(at: folder) }
        var ledger = TempoRetryLedger()
        _ = ledger.recordFailure(3, reason: "no decoder", at: Self.date)
        ledger.save(to: url)
        #expect(TempoRetryLedger.load(from: url) == ledger)
        // No file: an empty ledger, not a crash.
        #expect(TempoRetryLedger.load(from: folder.appendingPathComponent("missing.json")).isEmpty)
    }
}
