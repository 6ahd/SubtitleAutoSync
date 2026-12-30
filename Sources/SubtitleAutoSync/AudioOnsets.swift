// AudioOnsets.swift
// A second, independent look at audio sync: where speech starts against where lines start.
// The main fit slides on/off blocks (speech heard, line on screen) over each other, and in a
// quiet film with music and long pauses its peak can be broad. A line appears as its words
// begin, so the moments speech starts after a pause are sharp marks: every difference between
// a speech start and a line start (within the search range) is counted in 100 ms bins, and the
// true shift collects far more of them than any other. Used to confirm a weak main fit, never
// alone: both must point to the same shift.
import Foundation

/// The speech-start match: its shift and how clearly it beats every other shift.
struct OnsetPeak: Equatable, Sendable {
    /// The shift (milliseconds, as in `AlignmentResult.offsetMs`) most speech starts agree on.
    var offsetMs: Int
    /// The peak's count over the best count more than 2 s away (1 = no better than chance).
    var ratio: Double
    /// Speech starts heard.
    var onsets: Int
    /// The median of the start differences within `onsetRefineMs` of the peak: the shift that
    /// puts lines exactly where their voices start, to 10 ms.
    var medianMs: Double
}

extension AudioAligner {
    /// Quiet needed before speech for its start to count.
    static let onsetQuietMs = 150
    /// Bins on each side of a bin added to it (one bin: ±100 ms).
    static let onsetBlurBins = 1
    /// How far from the peak a rival must be (bins of 100 ms).
    static let onsetRivalBins = 20
    /// A start must be followed by speech in this many of the next `onsetHoldFrames` frames (a
    /// word, not a click).
    static let onsetHoldFrames = 10
    static let onsetHeldFrames = 8
    /// Start differences this close to the peak set its exact place.
    static let onsetRefineMs = 250.0
    /// Fewer speech starts than this say nothing.
    static let minOnsets = 10

    /// Where speech starts after at least `onsetQuietMs` of quiet and holds (`onsetHeldFrames` of the
    /// next `onsetHoldFrames`), in milliseconds; a window's first frame never counts (what came
    /// before it wasn't heard).
    static func speechOnsets(_ windows: [SpeechWindow]) -> [Int] {
        var onsets: [Int] = []
        for window in windows {
            var quietMs = 0
            for (index, flag) in window.flags.enumerated() {
                if flag == 0 {
                    quietMs += SpeechTimeline.frameMs
                    continue
                }
                if quietMs >= onsetQuietMs, index > 0, holds(window.flags, from: index) {
                    onsets.append(window.startMs + index * SpeechTimeline.frameMs)
                    quietMs = 0
                } else if quietMs < onsetQuietMs || holds(window.flags, from: index) {
                    quietMs = 0
                }
            }
        }
        return onsets
    }

    /// Whether speech holds for `onsetHeldFrames` of the `onsetHoldFrames` from `index` on.
    private static func holds(_ flags: [UInt8], from index: Int) -> Bool {
        let end = min(flags.count, index + onsetHoldFrames)
        guard end - index == onsetHoldFrames else { return false }
        return flags[index..<end].reduce(0) { $0 + Int($1) } >= onsetHeldFrames
    }

    /// The shift most speech starts agree on, with the subtitle's times scaled by `scale`; nil
    /// with too few speech starts.
    static func onsetPeak(_ lines: [SubtitleInterval], windows: [SpeechWindow], scale: Double,
                          maxOffsetMs: Int) -> OnsetPeak? {
        let onsets = speechOnsets(windows)
        guard onsets.count >= minOnsets, !lines.isEmpty else { return nil }
        let binMs = coarseMs
        let reach = maxOffsetMs / binMs
        var counts = [Double](repeating: 0, count: 2 * reach + 1)
        var differences: [Double] = []
        let starts = lines.map { Double($0.startMs) * scale }
        for onset in onsets {
            for start in starts {
                let difference = Double(onset) - start
                let bin = Int((difference / Double(binMs)).rounded())
                if abs(bin) <= reach {
                    counts[bin + reach] += 1
                    differences.append(difference)
                }
            }
        }
        var blurred = counts
        for index in counts.indices {
            var total = 0.0
            for near in max(0, index - onsetBlurBins)...min(counts.count - 1, index + onsetBlurBins) {
                total += counts[near]
            }
            blurred[index] = total
        }
        guard let top = blurred.indices.max(by: { blurred[$0] < blurred[$1] }), blurred[top] > 0 else { return nil }
        var rival = 0.0
        for index in blurred.indices where abs(index - top) > onsetRivalBins { rival = max(rival, blurred[index]) }
        let offsetMs = (top - reach) * binMs
        let near = differences.filter { abs($0 - Double(offsetMs)) <= onsetRefineMs }.sorted()
        let median = near.isEmpty ? Double(offsetMs) : near[near.count / 2]
        return OnsetPeak(offsetMs: offsetMs, ratio: blurred[top] / max(1, rival), onsets: onsets.count, medianMs: median)
    }
}
