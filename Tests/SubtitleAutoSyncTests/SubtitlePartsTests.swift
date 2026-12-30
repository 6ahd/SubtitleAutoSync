// Sync in parts against the video's own subtitle, dialogue-only matching and the reference track
// check, on made-up films: a line every 1.5–8 s, each release's times 80 ms apart at most and a
// tenth of the lines missing.
import Foundation
import Testing
@testable import SubtitleAutoSync

struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        var x = state
        x = (x ^ (x >> 33)) &* 0xff51_afd7_ed55_8ccd
        return x ^ (x >> 33)
    }
}

/// A made-up film's line starts and subtitles of it.
struct MadeUpFilm {
    var random: SeededRandom
    let lines: [Int]

    init(seed: Int, count: Int = 900) {
        var random = SeededRandom(state: UInt64(seed) &* 7_919 &+ 13)
        var time = 30_000
        lines = (0..<count).map { _ in time += Int.random(in: 1_500...8_000, using: &random); return time }
        self.random = random
    }

    /// Another release's lines: (the film's time, the release's time before any change).
    mutating func release() -> [(film: Int, time: Int)] {
        lines.compactMap { line in
            Double.random(in: 0..<1, using: &random) < 0.1 ? nil : (line, line + Int.random(in: -80...80, using: &random))
        }
    }

    static func srt(_ starts: [Int], text: (Int) -> String = { "Line \($0)" }) -> [UInt8] {
        let stamp = { (ms: Int) in SubtitleTiming.format(ms, like: "00:00:00,000", kind: .pair) }
        return Array(starts.enumerated().map { "\($0.offset + 1)\n\(stamp($0.element)) --> \(stamp($0.element + 1_200))\n\(text($0.offset))\n" }
            .joined(separator: "\n").utf8)
    }
}

private func sync(_ raw: [UInt8], _ reference: [Int], name: String = "a.srt") -> AutoSyncOutcome {
    SubtitleAutoSyncEngine.analyze(raw: raw, starts: SubtitleTiming.parseStarts(raw, name: name), fileName: name, reference: reference)
}

@Suite("Sync in parts")
struct SubtitlePartsTests {
    /// Share of lines within 300 ms of where the film has them.
    private func right(_ data: Data, _ film: [Int]) -> Double {
        let moved = SubtitleTiming.parseStarts([UInt8](data), name: "a.srt")
        return Double(zip(moved, film).filter { abs($0 - $1) <= 300 }.count) / Double(film.count)
    }

    @Test("An extra stretch in the subtitle's edit is fixed on both sides of the cut",
          arguments: [0.1, 0.5, 0.8], [700, 3_000, 20_000, -3_000, -20_000])
    func oneCut(at share: Double, shift: Int) {
        for seed in 1...4 {
            var film = MadeUpFilm(seed: seed)
            let cut = film.lines[Int(share * 900)]
            let release = film.release()
            // A negative shift needs the pause a missing scene leaves.
            let gap = max(0, -shift)
            let reference = film.lines.map { $0 > cut ? $0 + gap : $0 }
            let truth = release.map { $0.film > cut ? $0.film + gap : $0.film }
            let raw = MadeUpFilm.srt(release.map { $0.film > cut ? $0.time + gap + shift : $0.time })
            guard case .synced(let synced) = sync(raw, reference) else {
                Issue.record("seed \(seed): not synced")
                continue
            }
            #expect(synced.alignment.reason == "steps")
            #expect(right(synced.data, truth) >= 0.98, "seed \(seed)")
        }
    }

    @Test func adBreaksGetAShiftEach() {
        for seed in 1...4 {
            var film = MadeUpFilm(seed: seed)
            let part = film.lines.last! / 5 + 1
            let release = film.release()
            guard case .synced(let synced) = sync(MadeUpFilm.srt(release.map { $0.time + 5_000 * ($0.film / part) }), film.lines) else {
                Issue.record("seed \(seed): not synced")
                continue
            }
            #expect(right(synced.data, release.map(\.film)) >= 0.97, "seed \(seed)")
        }
    }

    @Test("One shift, a frame rate or a slow drift stays one fit", arguments: [1, 25 / 23.976, 23.976 / 24, 1.0008])
    func oneFitStaysOne(scale: Double) {
        for seed in 1...4 {
            var film = MadeUpFilm(seed: seed)
            let release = film.release()
            let raw = MadeUpFilm.srt(release.map { Int(Double($0.time) / scale) + 6_000 })
            guard case .synced(let synced) = sync(raw, film.lines) else {
                Issue.record("seed \(seed): not synced")
                continue
            }
            #expect(synced.alignment.reason == nil)
            #expect(right(synced.data, release.map(\.film)) >= 0.97)
        }
    }

    @Test func aSubtitleInSyncStaysAsItIs() {
        for seed in 1...6 {
            var film = MadeUpFilm(seed: seed)
            guard case .alreadyInSync = sync(MadeUpFilm.srt(film.release().map(\.time)), film.lines) else {
                Issue.record("seed \(seed): changed")
                continue
            }
        }
    }

    @Test("Another film is never synced", arguments: [8_000, 4_000, 3_000])
    func anotherFilm(longestGap: Int) {
        for seed in 1...15 {
            let film = MadeUpFilm(seed: seed)
            var random = SeededRandom(state: UInt64(seed + 500))
            var time = 10_000
            let other = (0..<850).map { _ in time += Int.random(in: 1_200...longestGap, using: &random); return time }
            switch sync(MadeUpFilm.srt(other), film.lines) {
            case .unsure, .differentCut: break
            default: Issue.record("seed \(seed): accepted another film")
            }
        }
    }

    @Test func linesOfAMissingSceneNeverCoverTheNextPart() {
        // The subtitle has 20 s of footage the video lacks, with lines in it.
        var film = MadeUpFilm(seed: 3)
        let cut = film.lines[450] + 1
        let release = film.release()
        let before = release.filter { $0.film < cut }.map(\.time), after = release.filter { $0.film > cut }.map { $0.time + 20_000 }
        let extra = stride(from: cut + 1_500, to: cut + 20_000, by: 2_500)
        guard case .synced(let synced) = sync(MadeUpFilm.srt(before + extra + after), film.lines) else {
            Issue.record("not synced")
            return
        }
        let lines = SubtitleTiming.parseIntervals([UInt8](synced.data), name: "a.srt")
        let next = film.lines.first { $0 > cut }!
        let covering = lines.filter { $0.endMs - $0.startMs > 10 && $0.startMs < next - 300 && $0.endMs > next + 100 }
        #expect(covering.isEmpty)
        #expect(lines.count == before.count + Array(extra).count + after.count)
    }
}

@Suite("Dialogue lines")
struct DialogueLinesTests {
    @Test("Sound notes and songs", arguments: [
        ("[door slams]", false), ("(sighs)", false), ("♪ La la la ♪", false), ("♪ La la\nla la ♪", false), ("# Happy birthday #", false),
        ("<i>[music]</i>", false), ("- [gasps]\n- (laughs)", false), ("(whispering) Come here.", true), ("(sighs) Well. (laughs)", true),
        ("Hello", true), ("- [gasps]\n- What?", true), ("[موسيقى]", false), ("مرحبا", true),
    ])
    func text(_ text: String, isDialogue: Bool) {
        #expect(DialogueLines.isDialogue(text: text) == isDialogue)
    }

    @Test("ASS styles and tags", arguments: [
        ("Default,,0,0,0,,Hello", true), ("Sign - Shop,,0,0,0,,Bakery", false), ("OP_Romaji,,0,0,0,,la la", false),
        ("Default,,0,0,0,,{\\pos(10,20)}Bakery", false), ("Default,,0,0,0,Banner;20,News", false), ("Top,,0,0,0,,{\\i1}Yes, sir{\\i0}", true),
    ])
    func ass(_ fields: String, isDialogue: Bool) {
        #expect(DialogueLines.isDialogue(assFields: fields) == isDialogue)
    }

    @Test func notesInUTF8AndUTF16FilesAreSeen() {
        let starts = (0..<60).map { $0 * 3_000 }
        let raw = MadeUpFilm.srt(starts) { $0 % 2 == 0 ? "♪ la ♪" : "Line" }
        #expect(SubtitleTiming.parseDialogueStarts(raw).count == 30)
        var wide: [UInt8] = [0xFF, 0xFE]
        for unit in String(decoding: raw, as: UTF8.self).utf16 { wide += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        #expect(SubtitleTiming.parseDialogueStarts(wide).count == 30)
        #expect(SubtitleTiming.parseStarts(raw).count == 60)
    }

    @Test func aSubtitleFullOfSoundNotesStillSyncsAndKeepsThem() {
        var film = MadeUpFilm(seed: 5)
        let release = film.release()
        var random = SeededRandom(state: 99)
        let notes = (0..<1_300).map { _ in Int.random(in: 30_000...film.lines.last!, using: &random) }
        let all = (release.map { ($0.time, true) } + notes.map { ($0, false) }).sorted { $0.0 < $1.0 }
        let raw = MadeUpFilm.srt(all.map { $0.0 + 4_000 }) { all[$0].1 ? "Line" : "[noise]" }
        guard case .synced(let synced) = sync(raw, film.lines) else {
            Issue.record("not synced")
            return
        }
        #expect(abs(synced.alignment.offsetMs + 4_000) < 100)
        #expect(SubtitleTiming.parseStarts([UInt8](synced.data)).count == all.count)
    }
}

@Suite("Reference track check")
struct ReferenceTrackCheckTests {
    private func track(_ starts: [Int], image: Bool = false) -> ReferenceTrackCheck.Candidate { .init(starts: starts, isImage: image) }

    @Test func theMistimedTrackIsOut() {
        var film = MadeUpFilm(seed: 1)
        let a = film.release().map(\.time), b = film.release().map(\.time), late = film.release().map { $0.time + 4_000 }
        #expect(ReferenceTrackCheck.trusted([track(late), track(a), track(b)]) == [false, true, true])
    }

    @Test func copiesOfAMistimedTrackDontOutvoteTheOthers() {
        var film = MadeUpFilm(seed: 2)
        let a = film.release().map(\.time), b = film.release().map(\.time), late = film.release().map { $0.time + 4_000 }
        #expect(ReferenceTrackCheck.trusted([track(late), track(late), track(late), track(a), track(b)]) == [false, false, false, true, true])
    }

    @Test func ofTwoThatDisagreeThePicturesStay() {
        var film = MadeUpFilm(seed: 3)
        let a = film.release().map(\.time), late = film.release().map { $0.time + 4_000 }
        #expect(ReferenceTrackCheck.trusted([track(late), track(a, image: true)]) == [false, true])
        #expect(ReferenceTrackCheck.trusted([track(late), track(a)]) == [true, true])
        // A few picture signs say nothing about a full text track.
        var random = SeededRandom(state: 5)
        let signs = (0..<40).map { _ in Int.random(in: 0...film.lines.last!, using: &random) }.sorted()
        #expect(ReferenceTrackCheck.trusted([track(a), track(signs, image: true)]) == [true, true])
    }

    @Test func anotherTracksPickIsUsedInstead() {
        var film = MadeUpFilm(seed: 4)
        func mkv(_ number: Int, _ lang: String, _ starts: [Int]) -> MatroskaCues.Track {
            .init(number: number, codec: "S_TEXT/UTF8", name: "", language: lang, bcp47: "", isDefault: false, forced: false,
                  hearingImpaired: false, commentary: false, lang: lang, isImage: false,
                  cues: starts.map { .init(start: $0, end: $0 + 1_000) }, estimated: 0)
        }
        let late = film.release().map { $0.time + 4_000 }
        let tracks = [mkv(1, "eng", late), mkv(2, "fra", film.release().map(\.time)), mkv(3, "spa", film.release().map(\.time))]
        #expect(MatroskaCues.pickReference(tracks)?.number != 1)
        #expect(MatroskaCues.pickReference([tracks[0]])?.number == 1)
    }
}
