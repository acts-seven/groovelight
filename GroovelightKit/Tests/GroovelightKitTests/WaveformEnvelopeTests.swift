import Testing
@testable import PlayerCore

struct WaveformEnvelopeTests {
    @Test func envelopeKeepsThePeakOfEachColumn() {
        let samples = (0..<100).map { (level: Float($0), seconds: Float(0.01)) }
        let envelope = WaveformEnvelope(samples: samples, columns: 50)
        #expect(envelope.peaks.count == 50)
        #expect(envelope.peaks.last == 99)
        #expect(abs(envelope.totalSeconds - 1.0) < 1e-5)
    }

    @Test func envelopeHandlesShortAndEmptyHistory() {
        let empty = WaveformEnvelope(samples: [], columns: 10)
        #expect(empty.peaks == [Float](repeating: 0, count: 10))
        #expect(empty.totalSeconds == 0)

        let one = WaveformEnvelope(samples: [(level: 0.5, seconds: 0.01)], columns: 10)
        #expect(one.peaks.count == 10)
        #expect(one.peaks[9] == 0.5)
        #expect(one.peaks.dropLast().allSatisfy { $0 == 0 })
        #expect(abs(one.totalSeconds - 0.01) < 1e-6)
    }
}
