// ReferenceTrackCheck.swift
// Whether the video's own subtitle tracks agree with each other. All are timed to the same video,
// so independent ones line up with no shift. A track that no other backs, while two others back
// each other, is itself mistimed (a file muxed in from another release) and must not be what other
// subtitles are timed by. Tracks with nearly the same times (one source in two languages or
// formats) count once, so copies can't outvote an independent one.
import Foundation

public enum ReferenceTrackCheck {
    /// Line starts this close are the same line, and this share of them makes one source.
    static let sameLineMs = 80
    static let sameSourceShare = 0.85
    /// Tracks this close are timed to the same video.
    static let sameVideoMs = 500
    /// The most sources compared.
    static let maxSources = 6

    /// One track's line starts, and whether it's made of pictures (the disc's own subtitles).
    public struct Candidate: Sendable {
        public var starts: [Int]
        public var isImage: Bool
        public init(starts: [Int], isImage: Bool = false) {
            self.starts = starts
            self.isImage = isImage
        }
    }

    /// For each track, whether it may be the reference. With two sources that disagree there is
    /// no majority: when the text one clearly belongs at another shift, the disc's own (pictures)
    /// is kept; else both stay.
    public static func trusted(_ tracks: [Candidate]) -> [Bool] {
        var sources: [[Int]] = []
        for index in tracks.indices where tracks[index].starts.count >= 30 {
            if let same = sources.firstIndex(where: { isSameSource(tracks[$0[0]].starts, tracks[index].starts) }) {
                sources[same].append(index)
            } else if sources.count < maxSources {
                sources.append([index])
            }
        }
        var result = [Bool](repeating: true, count: tracks.count)
        guard sources.count >= 2 else { return result }
        var agrees = [[Bool]](repeating: [Bool](repeating: false, count: sources.count), count: sources.count)
        var isContradicted = false
        for a in sources.indices {
            for b in sources.indices where b > a {
                let relation = compare(tracks[sources[a][0]].starts, tracks[sources[b][0]].starts)
                let same = relation == .sameVideo
                if relation == .anotherTiming { isContradicted = true }
                agrees[a][b] = same
                agrees[b][a] = same
            }
        }
        for source in sources.indices where !agrees[source].contains(true) {
            let isOut: Bool
            if sources.count == 2 {
                let isImage = { (source: Int) in sources[source].contains { tracks[$0].isImage } }
                isOut = isContradicted && !isImage(source) && isImage(1 - source)
            } else {
                // No one backs it; out when any two others back each other.
                isOut = agrees.contains { $0.contains(true) }
            }
            if isOut { for index in sources[source] { result[index] = false } }
        }
        return result
    }

    static func isSameSource(_ a: [Int], _ b: [Int]) -> Bool {
        shared(a, b) >= sameSourceShare && shared(b, a) >= sameSourceShare
    }

    /// The share of `a`'s lines `b` starts too.
    private static func shared(_ a: [Int], _ b: [Int]) -> Double {
        var at = 0
        var count = 0
        for start in a {
            while at < b.count, b[at] < start - sameLineMs { at += 1 }
            if at < b.count, b[at] <= start + sameLineMs { count += 1 }
        }
        return Double(count) / Double(max(1, a.count))
    }

    private enum Relation { case sameVideo, anotherTiming, unclear }

    /// Whether two tracks line up with no shift and at the same speed, clearly at another one, or
    /// can't be told (a signs-only track against a full one).
    private static func compare(_ a: [Int], _ b: [Int]) -> Relation {
        // The shorter one's lines are looked for in the longer.
        let (ref, sub) = a.count >= b.count ? (a, b) : (b, a)
        let result = SubtitleAligner.align(reference: ref, subtitle: sub)
        guard SubtitleAligner.decide(result, minMatch: 0.45) != .unsure else { return .unclear }
        return result.maxMoveMs <= sameVideoMs ? .sameVideo : .anotherTiming
    }
}
