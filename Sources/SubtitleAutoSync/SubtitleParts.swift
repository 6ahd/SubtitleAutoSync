// SubtitleParts.swift
// Sync in parts against the video's own subtitle: a subtitle made for another edit (an extra
// scene, ad breaks, another intro) is right up to a cut and off by a fixed amount after it, so
// no single shift fits. Here each part of the subtitle gets its own:
//   1. Candidates: shifts many lines agree on, from the whole file and from runs of lines along it.
//   2. Path: the cheapest walk through the lines, where a line off every reference line costs a
//      miss and changing shift costs as much as several misses (dynamic programming).
//   3. Cut: the change goes in the longest pause between the last line that fits the part before
//      and the first that fits the part after.
//   4. Safety: every part needs enough lines, most of them fitting, clearly more than any other
//      shift gives them; the parts together must fit clearly more lines than one shift does.
//      Anything less certain gives nil, and the subtitle is left to the other checks.
import Foundation

/// A subtitle moved part by part.
public struct SubtitlePartsFit: Equatable, Sendable {
    /// The speed ratio, the same for every part.
    public var scale: Double
    /// Each part's first line (the subtitle's own time) and shift, in order; at least two.
    public var steps: [AudioStep]
    /// Lines on a reference line, and all lines compared.
    public var hits: Int
    public var total: Int
    /// The furthest any part moves its lines.
    public var maxMoveMs: Int
    public var matched: Double { total == 0 ? 0 : Double(hits) / Double(total) }
}

public enum SubtitleParts {
    /// A line this close to a reference line fits it.
    static let toleranceMs = 250.0
    static let maxOffsetMs = 300_000
    static let binMs = 100
    /// Runs of lines that look for their own shift, and how far apart they start.
    static let runLines = 40
    static let runStride = 20
    /// Shifts closer than this are one shift; parts closer than this aren't worth a cut.
    static let minChangeMs = 600.0
    static let maxCandidates = 24
    /// A change of shift costs as much as this many misses.
    static let changeCost = 8
    static let maxParts = 8
    static let minPartLines = 20
    /// The share of a part's lines that must fit, and its lead over the best other shift.
    static let minPartShare = 0.55
    static let minPartLead = 0.2
    /// What the parts must add over one shift: lines, and share of all lines.
    static let minGainLines = 10
    static let minGainShare = 0.03

    /// The parts, or nil when one shift does as well or the evidence is thin.
    /// - Parameter whole: The best single fit (`SubtitleAligner.align`): its speed is tried too,
    ///   and the parts must beat it.
    public static func fit(reference refStarts: [Int], subtitle subStarts: [Int], whole: AlignmentResult) -> SubtitlePartsFit? {
        let ref = SubtitleAligner.dedupe(refStarts).map(Double.init)
        let sub = SubtitleAligner.dedupe(subStarts)
        guard ref.count >= 30, sub.count >= 2 * minPartLines else { return nil }
        var scales = SubtitleAligner.scales
        // A slow clock drift has a speed of its own; without it, parts would imitate the drift.
        if whole.hits > 0, scales.allSatisfy({ abs($0 - whole.scale) > 0.00002 }) { scales.append(whole.scale) }

        var best: Path?
        for scale in scales {
            if Task.isCancelled { return nil }
            let mapped = sub.map { Double($0) * scale }
            let shifts = candidates(ref, mapped)
            guard !shifts.isEmpty, let path = walk(ref, mapped, shifts: shifts, scale: scale) else { continue }
            if path.cost < (best?.cost ?? .infinity) { best = path }
        }
        guard let best, (2...maxParts).contains(best.parts.count) else { return nil }
        let mapped = sub.map { Double($0) * best.scale }

        // Each part's shift, centred on its own lines, and its evidence.
        var parts: [(range: Range<Int>, shift: Double)] = []
        var hits = 0
        for part in best.parts {
            let lines = Array(mapped[part.range])
            let near = lines.compactMap { distance(ref, $0 + part.shift) }
            let shift = part.shift + SubtitleAligner.median(near)
            let count = fitting(ref, lines, shift)
            let share = Double(count) / Double(lines.count)
            guard lines.count >= minPartLines, share >= minPartShare,
                  share - bestOtherShare(ref, lines, than: shift) >= minPartLead else { return nil }
            hits += count
            parts.append((part.range, shift))
        }
        guard zip(parts, parts.dropFirst()).allSatisfy({ abs($0.shift - $1.shift) >= minChangeMs }) else { return nil }
        let single = whole.hits == 0 ? 0 : fitting(ref, sub.map { Double($0) * whole.scale }, Double(whole.offsetMs))
        guard hits - single >= max(minGainLines, Int(Double(sub.count) * minGainShare)) else { return nil }

        var steps = [AudioStep(fromMs: sub[0], offsetMs: Int(parts[0].shift.rounded()))]
        for (before, after) in zip(parts, parts.dropFirst()) {
            steps.append(AudioStep(fromMs: cut(ref, sub, mapped, before: before, after: after),
                                   offsetMs: Int(after.shift.rounded())))
        }
        guard zip(steps, steps.dropFirst()).allSatisfy({ $0.fromMs < $1.fromMs }) else { return nil }
        let moves = parts.flatMap { part in
            [part.range.lowerBound, part.range.upperBound - 1].map { abs(mapped[$0] + part.shift - Double(sub[$0])) }
        }
        return SubtitlePartsFit(scale: best.scale, steps: steps, hits: hits, total: sub.count,
                                maxMoveMs: Int((moves.max() ?? 0).rounded()))
    }

    // MARK: - Steps

    /// A walk through the lines: which shift each run of them takes.
    struct Path {
        var scale: Double
        var cost: Double
        var parts: [(range: Range<Int>, shift: Double)]
    }

    /// Shifts worth trying: the whole file's best ones, then each run's best two.
    static func candidates(_ ref: [Double], _ lines: [Double]) -> [Double] {
        var found: [(shift: Double, votes: Int)] = peaks(ref, lines, count: 4)
        var from = 0
        while from < lines.count {
            let to = min(lines.count, from + runLines)
            // The last run is a full one, so the film's end has its say.
            let start = max(0, to - runLines)
            found += peaks(ref, Array(lines[start..<to]), count: 2)
            if to == lines.count { break }
            from += runStride
        }
        var kept: [Double] = []
        // Shifts several runs agree on first.
        let support = found.map { item in found.filter { abs($0.shift - item.shift) <= 200 }.reduce(0) { $0 + $1.votes } }
        for index in found.indices.sorted(by: { support[$0] != support[$1] ? support[$0] > support[$1] : $0 < $1 }) {
            guard kept.count < maxCandidates else { break }
            if kept.allSatisfy({ abs($0 - found[index].shift) > 250 }) { kept.append(found[index].shift) }
        }
        return kept
    }

    /// The shifts most lines agree on (100 ms bins, the middle of three), best first.
    static func peaks(_ ref: [Double], _ lines: [Double], count: Int) -> [(shift: Double, votes: Int)] {
        let smooth = votes(ref, lines)
        let reach = maxOffsetMs / binMs
        var result: [(shift: Double, votes: Int)] = []
        while result.count < count {
            var top = -1
            for index in smooth.indices where smooth[index] > (top < 0 ? 0 : smooth[top]) {
                let shift = Double(index - reach) * Double(binMs)
                if result.allSatisfy({ abs($0.shift - shift) > 1_000 }) { top = index }
            }
            guard top >= 0 else { break }
            result.append((Double(top - reach) * Double(binMs), smooth[top]))
        }
        return result
    }

    /// How many lines each shift puts on a reference line, by 100 ms bin (three bins summed).
    static func votes(_ ref: [Double], _ lines: [Double]) -> [Int] {
        let reach = maxOffsetMs / binMs
        var bins = [Int](repeating: 0, count: 2 * reach + 3)
        for line in lines {
            var at = SubtitleAligner.bisectLeft(ref, line - Double(maxOffsetMs))
            while at < ref.count, ref[at] <= line + Double(maxOffsetMs) {
                bins[Int((ref[at] - line) / Double(binMs) + Double(reach) + 1.5)] += 1
                at += 1
            }
        }
        // Explicit types: Swift 6.0 on Linux times out type-checking this as one expression.
        return (1..<bins.count - 1).map { (i: Int) -> Int in
            let sides: Int = bins[i - 1] + bins[i + 1]
            return sides + bins[i]
        }
    }

    /// The cheapest walk: 0 for a line on a reference line (up to 0.5 for one nearly off it, so the
    /// closer of two shifts wins), 1 for a miss, `changeCost` for a change of shift.
    static func walk(_ ref: [Double], _ lines: [Double], shifts: [Double], scale: Double) -> Path? {
        let n = lines.count, k = shifts.count
        func cost(_ line: Int, _ shift: Int) -> Double {
            guard let off = distance(ref, lines[line] + shifts[shift]) else { return 1 }
            return 0.5 * abs(off) / toleranceMs
        }
        var total = (0..<k).map { cost(0, $0) }
        var from = [Int32](repeating: -1, count: n * k)
        for line in 1..<n {
            let cheapest = total.indices.min { total[$0] < total[$1] }!
            let jump = total[cheapest] + Double(changeCost)
            for shift in 0..<k {
                if jump < total[shift] {
                    total[shift] = jump
                    from[line * k + shift] = Int32(cheapest)
                } else {
                    from[line * k + shift] = Int32(shift)
                }
                total[shift] += cost(line, shift)
            }
        }
        guard var at = total.indices.min(by: { total[$0] < total[$1] }) else { return nil }
        let best = total[at]
        var parts: [(range: Range<Int>, shift: Double)] = []
        var end = n
        for line in stride(from: n - 1, through: 1, by: -1) {
            let previous = Int(from[line * k + at])
            if previous != at {
                parts.append((line..<end, shifts[at]))
                end = line
                at = previous
            }
        }
        parts.append((0..<end, shifts[at]))
        return Path(scale: scale, cost: best, parts: parts.reversed())
    }

    /// Where the change between two parts goes, in the subtitle's own time.
    static func cut(_ ref: [Double], _ sub: [Int], _ mapped: [Double], before: (range: Range<Int>, shift: Double),
                    after: (range: Range<Int>, shift: Double)) -> Int {
        let last = before.range.last { distance(ref, mapped[$0] + before.shift) != nil } ?? before.range.upperBound - 1
        let first = after.range.first { distance(ref, mapped[$0] + after.shift) != nil } ?? after.range.lowerBound
        // Moved earlier: the lines between belong to footage this video doesn't have. They stay
        // with the part before, where the rewrite hides those that would run into the next part.
        if after.shift < before.shift { return sub[first] }
        var from = sub[first]
        var widest = -1
        for line in last..<first where sub[line + 1] - sub[line] > widest {
            widest = sub[line + 1] - sub[line]
            from = sub[line + 1]
        }
        return from
    }

    // MARK: - Measures

    /// The distance to the nearest reference line, or nil when it's further than the tolerance.
    static func distance(_ ref: [Double], _ time: Double) -> Double? {
        let next = SubtitleAligner.bisectLeft(ref, time)
        var best: Double?
        for index in [next - 1, next] where ref.indices.contains(index) {
            let off = ref[index] - time
            if abs(off) <= toleranceMs, abs(off) < abs(best ?? .infinity) { best = off }
        }
        return best
    }

    static func fitting(_ ref: [Double], _ lines: [Double], _ shift: Double) -> Int {
        lines.reduce(0) { $0 + (distance(ref, $1 + shift) == nil ? 0 : 1) }
    }

    /// The best share any shift more than a second away gives these lines.
    static func bestOtherShare(_ ref: [Double], _ lines: [Double], than shift: Double) -> Double {
        let smooth = votes(ref, lines)
        let reach = maxOffsetMs / binMs
        let ranked = smooth.indices.filter { abs(Double($0 - reach) * Double(binMs) - shift) > 1_000 }
            .sorted { smooth[$0] > smooth[$1] }
        let best = ranked.prefix(20).map { fitting(ref, lines, Double($0 - reach) * Double(binMs)) }.max() ?? 0
        return Double(best) / Double(lines.count)
    }
}

extension SubtitleTiming {
    /// Re-times a subtitle part by part. Lines that would start after the next part has begun
    /// belong to footage the video doesn't have: they shrink to a millisecond at the cut, so they
    /// never cover the lines that are spoken there. Only timestamps change.
    public static func applyParts(_ raw: [UInt8], fit: SubtitlePartsFit, name: String = "") -> [UInt8] {
        let steps = fit.steps
        func move(_ time: Int, _ offset: Int) -> Int { max(0, Int((Double(time) * fit.scale + Double(offset)).rounded())) }
        return rewrite(raw, name: name) { start, end in
            let part = steps.lastIndex { $0.fromMs <= start } ?? 0
            let from = move(start, steps[part].offsetMs), to = move(end, steps[part].offsetMs)
            guard part + 1 < steps.count else { return (from, to) }
            let next = move(steps[part + 1].fromMs, steps[part + 1].offsetMs)
            if from >= next { return (max(0, next - 1), next) }
            return (from, min(to, next))
        }
    }
}
