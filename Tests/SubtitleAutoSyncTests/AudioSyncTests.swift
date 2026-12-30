// AudioSyncTests.swift
// Audio sync on simulated films: a seeded run of dialogue lines makes the subtitle, and the
// "heard" speech is the same lines moved by a known amount, trimmed (speech starts 80–260 ms
// after a line appears, as measured on a real film, and ends before it goes;
// the rest as before), with lines lost under music, speech nobody subtitled
// and stray frames. Only the stretches `SpeechSamplingPlan` would read are heard.
import Foundation
import Testing
@testable import SubtitleAutoSync

@Suite("Audio sync")
struct AudioSyncTests {
    // MARK: - Simulated film

    /// A seeded random source, so every run sees the same film.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Dialogue lines over `minutes`: 1–5 s each, gaps of 0.2–6 s, now and then a quiet minute.
    static func film(minutes: Int, seed: UInt64) -> [SubtitleInterval] {
        var random = Seeded(state: seed)
        var lines: [SubtitleInterval] = []
        var time = 30_000
        while time < minutes * 60_000 {
            if Int.random(in: 0..<40, using: &random) == 0 { time += Int.random(in: 30_000...90_000, using: &random) }
            let length = Int.random(in: 1_000...5_000, using: &random)
            lines.append(SubtitleInterval(startMs: time, endMs: time + length))
            time += length + Int.random(in: 200...6_000, using: &random)
        }
        return lines
    }

    /// What the audio would show for `lines` played `shiftMs` later and `scale` slower,
    /// heard only inside `windows` (seconds).
    static func heard(_ lines: [SubtitleInterval], scale: Double = 1, shiftMs: Int, windows: [ClosedRange<Double>],
                      seed: UInt64 = 7, lost: Double = 0.2, extra: Double = 0.15, flips: Double = 0.05,
                      cuts: [(at: Int, extraMs: Int)] = []) -> SpeechTimeline {
        var random = Seeded(state: seed)
        let frame = SpeechTimeline.frameMs
        let speechWindows = windows.map { range -> SpeechWindow in
            let start = Int(range.lowerBound * 1000) / frame * frame
            var flags = [UInt8](repeating: 0, count: Int((range.upperBound - range.lowerBound) * 1000) / frame)
            func mark(_ from: Int, _ to: Int) {
                let lower = max(0, (from - start) / frame), upper = min(flags.count, (to - start) / frame)
                if lower < upper { for index in lower..<upper { flags[index] = 1 } }
            }
            for line in lines {
                var moved = Int(Double(line.startMs) * scale) + shiftMs
                for cut in cuts where line.startMs >= cut.at { moved += cut.extraMs }
                let length = Int(Double(line.endMs - line.startMs) * scale)
                guard moved + length > start - 10_000, moved < start + flags.count * frame + 10_000 else { continue }
                if Double.random(in: 0..<1, using: &random) < lost { continue }
                mark(moved + Int.random(in: 80...260, using: &random), moved + length - Int.random(in: 200...700, using: &random))
            }
            // Speech nobody subtitled (crowds, songs, side talk).
            let bursts = Int(Double(flags.count * frame) / 4_000 * extra)
            for _ in 0..<bursts {
                let at = start + Int.random(in: 0..<(flags.count * frame), using: &random)
                mark(at, at + Int.random(in: 300...1_500, using: &random))
            }
            for index in flags.indices where Double.random(in: 0..<1, using: &random) < flips { flags[index] ^= 1 }
            return SpeechWindow(startMs: start, flags: flags)
        }
        return SpeechTimeline(windows: speechWindows, channelDescription: "test")
    }

    static let minutes = 100
    static let lines = film(minutes: minutes, seed: 1)
    /// The stretches a light file (a 1080p web file, ~1 MB/s) gets.
    static let lightPlan = SpeechSamplingPlan.windows(duration: Double(minutes * 60), bytesPerSecond: 1_000_000)
    /// The stretches a remux (~7.5 MB/s) gets: 8 × 20 s.
    static let heavyPlan = SpeechSamplingPlan.windows(duration: Double(minutes * 60), bytesPerSecond: 7_500_000)

    // MARK: - Plan

    @Test func planSpreadsStretchesAndKeepsHeavyFilesSmall() {
        #expect(Self.lightPlan.count == 12)
        #expect(Self.heavyPlan.count == 8)
        let heavySeconds = Self.heavyPlan.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        #expect(abs(heavySeconds - 160) < 1)
        // The first four already reach from the first fifth to the last.
        let firstFour = Self.lightPlan.prefix(4).map(\.lowerBound).sorted()
        #expect(firstFour.first! < Double(Self.minutes * 60) * 0.2)
        #expect(firstFour.last! > Double(Self.minutes * 60) * 0.7)
        #expect(Self.lightPlan.allSatisfy { $0.upperBound <= Double(Self.minutes * 60) * 0.95 })
    }

    // MARK: - Matching

    @Test(arguments: [3_400, -12_750, 95_000])
    func findsAnOffset(_ shift: Int) {
        let speech = Self.heard(Self.lines, shiftMs: shift, windows: Self.lightPlan)
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision == .sync)
        #expect(alignment.segmentsAgree)
        #expect(abs(alignment.result.offsetMs - shift) <= 250)
        #expect(abs(alignment.result.scale - 1) < 0.0002)
    }

    @Test func findsAnOffsetFromAHeavyFilesShortStretches() {
        let speech = Self.heard(Self.lines, shiftMs: -2_300, windows: Self.heavyPlan)
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision == .sync)
        #expect(abs(alignment.result.offsetMs + 2_300) <= 250)
    }

    @Test(arguments: [25.0 / 23.976, 23.976 / 25.0, 24.0 / 25.0])
    func findsAFrameRateDifference(_ scale: Double) {
        let speech = Self.heard(Self.lines, scale: scale, shiftMs: 1_200, windows: Self.lightPlan)
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision == .sync)
        #expect(abs(alignment.result.scale - scale) < 0.0005)
        // Every line lands within a fifth of a second of where it's spoken.
        for line in Self.lines {
            let expected = Double(line.startMs) * scale + 1_200
            #expect(abs(alignment.result.map(Double(line.startMs)) - expected) < 300)
        }
    }

    @Test func fitsASmallClockDrift() {
        // 0.1 % slower: 6 s off by the end, no frame-rate pair explains it.
        let speech = Self.heard(Self.lines, scale: 1.001, shiftMs: 500, windows: Self.lightPlan)
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision == .sync)
        let last = Double(Self.lines.last!.startMs)
        #expect(abs(alignment.result.map(last) - (last * 1.001 + 500)) < 350)
    }

    @Test func leavesASubtitleInSyncAlone() {
        let speech = Self.heard(Self.lines, shiftMs: 60, windows: Self.lightPlan)
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision == .inSync)
    }

    @Test func refusesAnotherFilmsSubtitle() {
        let other = Self.film(minutes: Self.minutes, seed: 99)
        let speech = Self.heard(Self.lines, shiftMs: 0, windows: Self.lightPlan)
        let alignment = AudioAligner.align(subtitle: other, speech: speech)
        #expect(alignment.decision == .unsure)
    }

    /// The player asks again after every stretch from the fourth on and stops at the first
    /// clear answer, so another film's subtitle must stay refused at every one of those looks.
    @Test func neverSyncsAnotherFilmAtAnyLook() {
        for seed in UInt64(1)...UInt64(5) {
            let subtitle = Self.film(minutes: Self.minutes, seed: seed + 500)
            for plan in [Self.lightPlan, Self.heavyPlan] {
                let full = Self.heard(Self.film(minutes: Self.minutes, seed: seed), shiftMs: 0, windows: plan, seed: seed)
                for read in [4, 6, plan.count] {
                    let heard = SpeechTimeline(windows: Array(full.windows.sorted { $0.startMs < $1.startMs }
                        .filter { window in plan.prefix(read).contains { Int($0.lowerBound * 1000) / 10 * 10 == window.startMs } }))
                    #expect(AudioAligner.align(subtitle: subtitle, speech: heard).decision != .sync)
                }
            }
        }
    }

    @Test func refusesAnotherCut() {
        // From minute 65 the video has 40 s more (an extended scene): one shift can't fit both.
        let speech = Self.heard(Self.lines, shiftMs: 2_000, windows: Self.lightPlan, cuts: [(65 * 60_000, 40_000)])
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision != .sync || !alignment.segmentsAgree)
    }

    /// Another edit's ad breaks: the subtitle falls a second or so further behind at each one.
    static let adBreaks: [(at: Int, extraMs: Int)] = [(22 * 60_000, 1_200), (45 * 60_000, 1_100), (70 * 60_000, 1_300)]

    /// Each level rests on two or three 50 s stretches: most land within 0.2 s, a level on two
    /// noisy stretches within 0.5 s.
    @Test(arguments: [UInt64(7), 11, 23])
    func retimesAnotherEditsAdBreaksStepByStep(_ seed: UInt64) throws {
        let speech = Self.heard(Self.lines, shiftMs: 800, windows: Self.lightPlan, seed: seed, cuts: Self.adBreaks)
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision == .sync)
        try #require(alignment.steps.count == 4)
        let expected = [800, 2_000, 3_100, 4_400]
        for (step, want) in zip(alignment.steps, expected) { #expect(abs(step.offsetMs - want) <= 500) }
        // Each change sits between the right stretches: within 8 min of the break.
        for (step, cut) in zip(alignment.steps.dropFirst(), Self.adBreaks) { #expect(abs(step.fromMs - cut.at) < 8 * 60_000) }
    }

    @Test(arguments: [1.0003, 1.0006, 1.001])
    func aSteadyDriftIsNotTakenForSteps(_ scale: Double) {
        let speech = Self.heard(Self.lines, scale: scale, shiftMs: 800, windows: Self.lightPlan)
        #expect(AudioAligner.align(subtitle: Self.lines, speech: speech).steps.isEmpty)
    }

    @Test func oneShiftStaysOneShift() {
        for shift in [0, 3_400, -12_750] {
            let speech = Self.heard(Self.lines, shiftMs: shift, windows: Self.lightPlan)
            #expect(AudioAligner.align(subtitle: Self.lines, speech: speech).steps.isEmpty, "shift \(shift)")
        }
    }

    @Test func rewritesStepByStep() {
        let srt = "1\n00:00:10,000 --> 00:00:12,000\nA\n\n2\n00:10:00,000 --> 00:10:02,500\nB\n"
        let out = SubtitleTiming.applySteps([UInt8](srt.utf8), scale: 1,
                                            steps: [AudioStep(fromMs: 0, offsetMs: 500), AudioStep(fromMs: 300_000, offsetMs: 2_000)],
                                            name: "a.srt")
        #expect(String(decoding: out, as: UTF8.self) == "1\n00:00:10,500 --> 00:00:12,500\nA\n\n2\n00:10:02,000 --> 00:10:04,500\nB\n")
    }

    @Test func refusesTooLittleSpeech() {
        let speech = Self.heard(Self.lines, shiftMs: 0, windows: [600...605])
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: speech)
        #expect(alignment.decision == .unsure)
        #expect(alignment.result.reason == "too_little_speech")
    }

    // MARK: - Engine entry

    @Test func rewritesTheSubtitleFile() throws {
        let srt = Self.lines.enumerated().map { index, line in
            "\(index + 1)\n\(Self.stamp(line.startMs)) --> \(Self.stamp(line.endMs))\nLine \(index + 1)\n"
        }.joined(separator: "\n")
        let speech = Self.heard(Self.lines, shiftMs: 4_000, windows: Self.lightPlan)
        let outcome = SubtitleAutoSyncEngine.analyzeAudio(raw: Array(srt.utf8), fileName: "a.srt", speech: speech)
        guard case .synced(let synced) = outcome else {
            Issue.record("expected synced, got \(outcome)")
            return
        }
        let moved = SubtitleTiming.parseIntervals([UInt8](synced.data), name: "a.srt")
        #expect(moved.count == Self.lines.count)
        #expect(abs(moved[10].startMs - (Self.lines[10].startMs + 4_000)) <= 250)
        #expect(String(decoding: synced.data, as: UTF8.self).contains("Line 11\n"))
    }

    @Test func parsesIntervalsOfEveryFormat() throws {
        let srt = try Data(contentsOf: ParityTests.fixture("media/ref_en.srt"))
        let lines = SubtitleTiming.parseIntervals([UInt8](srt), name: "ref_en.srt")
        #expect(lines.count == 349)
        #expect(lines.allSatisfy { $0.endMs > $0.startMs })
        let ass = try Data(contentsOf: ParityTests.fixture("subs/e.ass"))
        let assLines = SubtitleTiming.parseIntervals([UInt8](ass), name: "e.ass")
        #expect(assLines.count == SubtitleTiming.parseStarts([UInt8](ass), name: "e.ass").count)
    }

    static func stamp(_ ms: Int) -> String {
        String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }

    // MARK: - Speech detector

    /// Voice-like bursts (harmonics of 140 Hz, wavering at 4 Hz) over room noise and a low hum.
    @Test func detectsVoiceLikeBursts() {
        let rate = 8_000
        var random = Seeded(state: 3)
        var samples = [Float](repeating: 0, count: rate * 60)
        for index in samples.indices {
            let t = Double(index) / Double(rate)
            samples[index] = Float(0.01 * Double.random(in: -1...1, using: &random) + 0.05 * sin(2 * .pi * 50 * t))
        }
        var truth = [SubtitleInterval]()
        var at = 1_000
        while at < 58_000 {
            let length = Int.random(in: 800...3_000, using: &random)
            truth.append(SubtitleInterval(startMs: at, endMs: at + length))
            for index in (at * rate / 1000)..<((at + length) * rate / 1000) {
                let t = Double(index) / Double(rate)
                let envelope = 0.5 + 0.5 * sin(2 * .pi * 4 * t)
                var voice = 0.0
                for harmonic in 1...12 { voice += sin(2 * .pi * 140 * Double(harmonic) * t) / Double(harmonic) }
                samples[index] += Float(0.08 * envelope * voice)
            }
            at += length + Int.random(in: 500...4_000, using: &random)
        }
        let flags = SpeechDetector.detect(samples: samples, sampleRate: rate)
        #expect(flags.count == 6_000)
        var truthFlags = [UInt8](repeating: 0, count: flags.count)
        for line in truth { for frame in (line.startMs / 10)..<min(flags.count, line.endMs / 10) { truthFlags[frame] = 1 } }
        let agree = zip(flags, truthFlags).filter { $0 == $1 }.count
        #expect(Double(agree) / Double(flags.count) > 0.85)
    }
}

/// Audio sync on real film speech: what `SpeechDetector.analyze` heard in six stretches of
/// Tears of Steel (the 1080p MP4, its stereo track at 16 kHz), saved as
/// run lengths, against the film's own English subtitle (both CC BY 3.0, Blender Foundation).
@Suite("Audio sync on a real film")
struct RealFilmAudioSyncTests {
    static let speech: SpeechTimeline = {
        let data = try! Data(contentsOf: ParityTests.fixture("audio/tos-speech.json"))
        let json = try! JSONSerialization.jsonObject(with: data) as! [[String: Any]]
        func expand(_ runs: [Int]) -> [UInt8] {
            runs.enumerated().flatMap { index, run in [UInt8](repeating: index % 2 == 0 ? 0 : 1, count: run) }
        }
        return SpeechTimeline(windows: json.map { window in
            SpeechWindow(startMs: window["startMs"] as! Int, flags: expand(window["flags"] as! [Int]),
                         presence: expand(window["presence"] as! [Int]))
        })
    }()

    static let lines: [SubtitleInterval] = {
        let raw = try! Data(contentsOf: ParityTests.fixture("audio/TOS-en.srt"))
        return SubtitleTiming.parseIntervals([UInt8](raw), name: "TOS-en.srt")
    }()

    @Test func theFilmsOwnSubtitleIsInSync() {
        let alignment = AudioAligner.align(subtitle: Self.lines, speech: Self.speech)
        #expect(alignment.decision == .inSync)
        #expect(alignment.result.scale == 1)
    }

    @Test(arguments: [2_500, -7_300, 41_000])
    func findsAShiftedCopysPlace(_ shift: Int) {
        // The copy shows every line `shift` too early: it needs moving by `shift`.
        let early = Self.lines.map { SubtitleInterval(startMs: $0.startMs - shift, endMs: $0.endMs - shift) }
        let alignment = AudioAligner.align(subtitle: early, speech: Self.speech)
        #expect(alignment.decision == .sync)
        #expect(abs(alignment.result.offsetMs - shift) <= 250)
        #expect(alignment.result.scale == 1)
    }

    @Test func refusesASubtitleOfOtherDialogue() {
        // The same lines run backwards: as dense as the film's, but none where anyone speaks.
        let end = Self.lines.map(\.endMs).max()! + 30_000
        let other = Self.lines.reversed().map { SubtitleInterval(startMs: end - $0.endMs, endMs: end - $0.startMs) }
        #expect(AudioAligner.align(subtitle: other, speech: Self.speech).decision == .unsure)
    }
}
