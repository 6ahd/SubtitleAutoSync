// AudioOnsetTests.swift
// The speech-start check (`AudioOnsets`): where speech starts, the shift line starts agree on,
// that another film's lines agree on none, and that it lets a weak main fit through only when
// both point to the same shift.
import Foundation
import Testing
@testable import SubtitleAutoSync

@Suite("Audio sync: speech starts")
struct AudioOnsetTests {
    typealias Film = AudioSyncTests

    @Test func startsCountOnlyAfterQuiet() {
        // On from the first frame (not a start: what came before wasn't heard), 100 ms off (too
        // short a pause), a 20 ms click after 200 ms off (not a word), then a word after 200 ms
        // more of quiet (a start).
        // Built run by run: Swift 6.0 on Linux times out type-checking one long sum.
        let runs: [(flag: UInt8, count: Int)] = [(1, 3), (0, 10), (1, 2), (0, 20), (1, 2), (0, 20), (1, 12)]
        let flags: [UInt8] = runs.flatMap { [UInt8](repeating: $0.flag, count: $0.count) }
        let window = SpeechWindow(startMs: 5_000, flags: flags)
        #expect(AudioAligner.speechOnsets([window]) == [5_000 + 57 * 10])
    }

    @Test(arguments: [-2_300, 4_000, 61_500])
    func speechStartsFindTheShift(_ shift: Int) throws {
        let speech = Film.heard(Film.lines, shiftMs: shift, windows: Film.heavyPlan)
        let peak = try #require(AudioAligner.onsetPeak(Film.lines, windows: speech.windows, scale: 1, maxOffsetMs: 300_000))
        // Simulated words start 80–260 ms after their line.
        #expect(abs(peak.offsetMs - shift - 170) <= 200)
        #expect(peak.ratio >= AudioAligner.Options().minOnsetRatio)
    }

    @Test func anotherFilmsLinesAgreeOnNoShift() throws {
        for seed in UInt64(1)...UInt64(5) {
            let speech = Film.heard(Film.film(minutes: Film.minutes, seed: seed), shiftMs: 0, windows: Film.heavyPlan, seed: seed)
            let other = Film.film(minutes: Film.minutes, seed: seed + 500)
            let peak = try #require(AudioAligner.onsetPeak(other, windows: speech.windows, scale: 1, maxOffsetMs: 300_000))
            #expect(peak.ratio < AudioAligner.Options().minOnsetRatio)
        }
    }

    @Test func aWeakFitConfirmedByTheStartsIsUsedAndPlacedByThem() {
        // A quiet film: most lines unheard, some unsubtitled speech. The main fit alone is too
        // weak; the speech starts agree with it, and they place the lines.
        let speech = Film.heard(Film.lines, shiftMs: 4_000, windows: Film.heavyPlan, lost: 0.6, extra: 0.4, flips: 0.08)
        var strict = AudioAligner.Options()
        strict.minOnsetRatio = .infinity
        let alone = AudioAligner.align(subtitle: Film.lines, speech: speech, options: strict)
        let confirmed = AudioAligner.align(subtitle: Film.lines, speech: speech)
        #expect(alone.decision == .unsure)
        #expect(confirmed.decision == .sync)
        #expect(confirmed.result.reason == "onsets")
        #expect(abs(confirmed.result.offsetMs - 4_000) <= 100)
    }

    @Test func startsAloneNeverSync() {
        // Noisier still: the main fit lands elsewhere while the starts find the shift. Two looks
        // that disagree leave the subtitle as it is.
        let speech = Film.heard(Film.lines, shiftMs: 4_000, windows: Film.heavyPlan, lost: 0.5, extra: 0.6, flips: 0.12)
        let alignment = AudioAligner.align(subtitle: Film.lines, speech: speech)
        #expect(alignment.decision == .unsure)
    }
}

private func * (values: [UInt8], count: Int) -> [UInt8] {
    Array(repeating: values, count: count).flatMap { $0 }
}
