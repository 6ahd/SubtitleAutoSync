// SpeechDetector.swift
// Marks which 10 ms frames of a mono audio stretch hold speech. Kept simple and deterministic:
// the speech band (250–3500 Hz) is filtered out, each frame's loudness is compared with the
// quiet level of the seconds around it (so a loud scene doesn't count as all speech), and
// short gaps and blips are smoothed away. It doesn't have to be exact: `AudioAligner` slides
// the whole pattern against the subtitle, so stray frames average out. Listening to the
// centre channel of a 5.1 or 7.1 track (the engine does that) leaves out most music and effects.
import Foundation

/// Speech frames in decoded audio.
public enum SpeechDetector {
    /// Tuning; the defaults suit film dialogue.
    public struct Options: Sendable {
        /// How far above the local quiet level a frame must be, at least, in dB.
        public var minRiseDB: Float = 6
        /// The share of the local loud-quiet range a frame must reach.
        public var riseShare: Float = 0.4
        /// Seconds either side used for the local levels.
        public var contextSeconds: Int = 5
        /// Gaps up to this many frames inside speech are filled (pauses between words).
        public var fillGapFrames: Int = 20
        /// Runs shorter than this many frames are dropped (clicks, door slams).
        public var minRunFrames: Int = 10

        public init() {}
    }

    /// Speech in a stretch of audio, both ways `SpeechWindow` keeps it. With the system's sound
    /// classifier (`SpeechClassifier`): `presence` where it hears speech at all, `flags` the loud
    /// frames inside that (loudness alone counts music and effects as speech too). Without it,
    /// both are the loudness flags.
    public static func analyze(samples: [Float], sampleRate: Int, startMs: Int) -> SpeechWindow {
        let loud = detect(samples: samples, sampleRate: sampleRate)
        guard let confidence = SpeechClassifier.confidence(samples: samples, sampleRate: sampleRate) else {
            return SpeechWindow(startMs: startMs, flags: loud)
        }
        let heard: (Int) -> Bool = { $0 < confidence.count && confidence[$0] >= classifierGate }
        let presence = loud.indices.map { heard($0) ? UInt8(1) : 0 }
        var flags = loud.indices.map { loud[$0] == 1 && heard($0) ? UInt8(1) : 0 }
        smooth(&flags, fillGap: 30, minRun: 10)
        return SpeechWindow(startMs: startMs, flags: flags, presence: presence)
    }

    /// The classifier's confidence from which a moment counts as speech. Low on purpose: film
    /// dialogue under music scores low, and a wrong frame here costs little (measured on a film
    /// with its own subtitles: 0.1 found the place most clearly).
    static let classifierGate: Float = 0.1

    /// One flag per 10 ms frame of `samples` (mono, `sampleRate` Hz): 1 for speech, by loudness.
    public static func detect(samples: [Float], sampleRate: Int, options: Options = Options()) -> [UInt8] {
        let hop = sampleRate * SpeechTimeline.frameMs / 1000
        guard hop > 0, samples.count >= hop else { return [] }
        let band = bandPass(samples, sampleRate: sampleRate)
        let levels = frameLevels(band, hop: hop)
        var flags = threshold(levels, options: options)
        smooth(&flags, fillGap: options.fillGapFrames, minRun: options.minRunFrames)
        return flags
    }

    // MARK: - Steps

    /// The speech band: a high-pass at 250 Hz (hum, rumble, bass) and, where the rate allows,
    /// a low-pass at 3500 Hz (hiss, cymbals).
    static func bandPass(_ samples: [Float], sampleRate: Int) -> [Float] {
        var out = Biquad.highPass(frequency: 250, sampleRate: Double(sampleRate)).run(samples)
        if sampleRate > 8_000 {
            out = Biquad.lowPass(frequency: 3_500, sampleRate: Double(sampleRate)).run(out)
        }
        return out
    }

    /// Loudness of each 10 ms frame, in dB, measured over 20 ms (the frame and the next).
    static func frameLevels(_ samples: [Float], hop: Int) -> [Float] {
        let count = samples.count / hop
        var energies = [Float](repeating: 0, count: count)
        samples.withUnsafeBufferPointer { buffer in
            for frame in 0..<count {
                var sum: Float = 0
                for sample in buffer[(frame * hop)..<((frame + 1) * hop)] { sum += sample * sample }
                energies[frame] = sum / Float(hop)
            }
        }
        return (0..<count).map { frame in
            let next = frame + 1 < count ? energies[frame + 1] : energies[frame]
            return 10 * log10((energies[frame] + next) / 2 + 1e-10)
        }
    }

    /// Speech where a frame rises clearly above the quiet level of the seconds around it.
    /// Levels are taken once per second over the surrounding context.
    static func threshold(_ levels: [Float], options: Options) -> [UInt8] {
        let perSecond = 1000 / SpeechTimeline.frameMs
        let context = options.contextSeconds * perSecond
        var flags = [UInt8](repeating: 0, count: levels.count)
        var block = 0
        while block * perSecond < levels.count {
            let from = block * perSecond
            let to = min(levels.count, from + perSecond)
            let around = Array(levels[max(0, from - context)..<min(levels.count, to + context)]).sorted()
            let quiet = percentile(around, 0.15)
            let loud = percentile(around, 0.95)
            // A near-flat stretch (silence, a steady hum) has no speech in it.
            if loud - quiet >= options.minRiseDB {
                let cut = quiet + max(options.minRiseDB, (loud - quiet) * options.riseShare)
                for frame in from..<to where levels[frame] >= cut { flags[frame] = 1 }
            }
            block += 1
        }
        return flags
    }

    /// Fills short pauses inside speech, then drops runs too short to be words.
    static func smooth(_ flags: inout [UInt8], fillGap: Int, minRun: Int) {
        var index = 0
        var lastSpeechEnd: Int?
        while index < flags.count {
            if flags[index] == 1 {
                if let end = lastSpeechEnd, index - end <= fillGap {
                    for gap in end..<index { flags[gap] = 1 }
                }
                while index < flags.count, flags[index] == 1 { index += 1 }
                lastSpeechEnd = index
            } else {
                index += 1
            }
        }
        index = 0
        while index < flags.count {
            guard flags[index] == 1 else { index += 1; continue }
            let start = index
            while index < flags.count, flags[index] == 1 { index += 1 }
            if index - start < minRun {
                for frame in start..<index { flags[frame] = 0 }
            }
        }
    }

    /// The value at `share` (0–1) of a sorted array.
    static func percentile(_ sorted: [Float], _ share: Double) -> Float {
        guard !sorted.isEmpty else { return 0 }
        let position = Int((Double(sorted.count - 1) * share).rounded())
        return sorted[min(max(0, position), sorted.count - 1)]
    }
}

/// A second-order filter (the Audio EQ Cookbook's high- and low-pass), run over a buffer.
struct Biquad {
    let b0, b1, b2, a1, a2: Float

    static func highPass(frequency: Double, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * 0.7071)
        let a0 = 1 + alpha
        return Biquad(b0: Float((1 + cos(w)) / 2 / a0), b1: Float(-(1 + cos(w)) / a0), b2: Float((1 + cos(w)) / 2 / a0),
                      a1: Float(-2 * cos(w) / a0), a2: Float((1 - alpha) / a0))
    }

    static func lowPass(frequency: Double, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * 0.7071)
        let a0 = 1 + alpha
        return Biquad(b0: Float((1 - cos(w)) / 2 / a0), b1: Float((1 - cos(w)) / a0), b2: Float((1 - cos(w)) / 2 / a0),
                      a1: Float(-2 * cos(w) / a0), a2: Float((1 - alpha) / a0))
    }

    func run(_ input: [Float]) -> [Float] {
        var output = [Float](repeating: 0, count: input.count)
        var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        for index in input.indices {
            let x = input[index]
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            output[index] = y
            x2 = x1; x1 = x
            y2 = y1; y1 = y
        }
        return output
    }
}
