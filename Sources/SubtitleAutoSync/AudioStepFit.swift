// AudioStepFit.swift
// Step-wise timing: a subtitle made for another edit of the same video (other ad breaks, a
// longer recap) is early or late by an amount that changes at each cut, a second or a few
// each time. One shift fits none of it, and a speed change (a frame-rate ratio) only roughly.
// Here every stretch of speech finds its own best shift near the overall one, at normal speed
// (an edit doesn't change speed); stretches in a row that agree form a level, and each level's lines are
// moved by that level's shift. The change between two levels goes in the longest pause between
// their lines (a cut has no dialogue). It is used only when every level rests on at least two
// clear stretches and the levels together match the speech clearly better than one shift.
import Foundation

/// One level of a step-wise retiming: lines starting at or after `fromMs` (in the subtitle's
/// own time) move by `offsetMs`, until the next step's `fromMs`.
public struct AudioStep: Equatable, Sendable {
    public var fromMs: Int
    public var offsetMs: Int
}

extension AudioAligner {
    /// How far either side of the overall shift each stretch looks for its own.
    static let stepReachMs = 20_000
    /// A stretch counts when its own best shift beats every shift more than 1 s away by this
    /// share of its frames (a 50 s stretch of the right subtitle: 0.10–0.18).
    static let stepMinLead: Float = 0.07
    /// Shifts this close to their level's median belong to it (a 50 s stretch's own shift
    /// strays ±350 ms).
    static let stepLevelMs = 500.0
    /// Levels closer than this are one level (an ad break moves the subtitle a second or more).
    static let stepMinChangeMs = 700.0
    /// Clear stretches needed before steps are tried.
    static let stepMinWindows = 6
    /// The levels must raise the share of agreeing frames by this much over one shift.
    static let stepMinGain = 0.03
    /// … and by this much over a steady drift (simulated ad breaks: +0.015; real drifts: −0.005
    /// or less).
    static let stepMinLineGain = 0.008

    /// Stretch-by-stretch shifts grouped into levels; nil when one shift explains the speech or
    /// the evidence is too thin.
    /// - Parameters:
    ///   - mask: The subtitle's on/off pattern at `scale` on the 10 ms grid.
    ///   - around: The overall shift (ms) the levels are searched around.
    static func stepFit(lines: [SubtitleInterval], mask: [Float], speech: [[Float]], windows: [SpeechWindow],
                        grid: Grid, scale: Double, around: Double) -> [AudioStep]? {
        let reach = stepReachMs / fineMs
        let centre = Int((around / Double(fineMs)).rounded())
        struct Stretch { let index: Int; let shiftMs: Double; let curve: [Float]; let frames: Int }
        var clear: [Stretch] = []
        var unclear: [Stretch] = []
        for (index, (values, window)) in zip(speech, windows).enumerated() where window.speechShare >= 0.05 {
            // Lag n ↔ shift (centre + reach − n) frames.
            let curve = correlate(mask, from: grid.frame(of: window) - centre - reach, filter: values, lags: 2 * reach + 1)
            guard let top = curve.indices.max(by: { curve[$0] < curve[$1] }) else { continue }
            let lead = (curve[top] - rival(curve, around: top, excluding: 1_000 / fineMs)) / Float(values.count) / 2
            let stretch = Stretch(index: index, shiftMs: Double((centre + reach - top) * fineMs), curve: curve, frames: values.count)
            if lead >= stepMinLead { clear.append(stretch) } else { unclear.append(stretch) }
        }
        guard clear.count >= stepMinWindows else { return nil }

        let levels = Self.levels(clear.map(\.shiftMs)).map { level in level.map { clear[$0] } }
        let kept = levels.reduce(0) { $0 + $1.count }
        guard (2...6).contains(levels.count), Double(kept) >= Double(clear.count) * 0.75 else { return nil }
        // Each level's shift: the peak of its stretches' summed curves (sharper than the median
        // of their own peaks, which stray ±350 ms each).
        let shifts = levels.map { level -> Double in
            let summed = sum(level.map(\.curve))
            let top = summed.indices.max { summed[$0] < summed[$1] } ?? reach
            return Double((centre + reach - top) * fineMs)
        }
        guard zip(shifts, shifts.dropFirst()).allSatisfy({ abs($0 - $1) >= stepMinChangeMs }) else { return nil }
        let used = levels.flatMap { $0 }

        // The levels must match the speech clearly better than the best single shift, and than
        // a steady drift (a slightly different speed, which makes levels of a sort too): the
        // straight line through the stretches' own shifts.
        func value(_ stretch: Stretch, at shiftMs: Double) -> Float {
            let lag = centre + reach - Int((shiftMs / Double(fineMs)).rounded())
            return stretch.curve.indices.contains(lag) ? stretch.curve[lag] : -Float(stretch.frames)
        }
        let frames = Float(used.reduce(0) { $0 + $1.frames })
        var stepped: Float = 0
        for (level, shift) in zip(levels, shifts) { for stretch in level { stepped += value(stretch, at: shift) } }
        var single = -Float.infinity
        for lag in 0...(2 * reach) {
            single = max(single, used.reduce(0) { $0 + $1.curve[lag] })
        }
        let times = used.map { Double(windows[$0.index].startMs + windows[$0.index].endMs) / 2 }
        let line = lineFit(times: times, shifts: used.map(\.shiftMs))
        let drifting = zip(used, times).reduce(Float(0)) { $0 + value($1.0, at: line.at($1.1)) }
        guard Double(stepped - single) / Double(frames) / 2 >= stepMinGain,
              Double(stepped - drifting) / Double(frames) / 2 >= stepMinLineGain else { return nil }

        // Fine-tuning by speech starts, level by level; a level whose starts don't cluster (under
        // 40 % in the densest 300 ms) takes the correction of all levels together (the lines sit the same way against
        // their voices throughout).
        let levelWindows = levels.map { level in level.map { windows[$0.index] } }
        // A level's shift may be 0.5 s out (few stretches): its starts are looked for further away.
        let own = zip(levelWindows, shifts).map { onsetDistances(lines, windows: $0, scale: scale, offset: $1, reachMs: 900) }
        let pooled = densestMedian(own.flatMap { $0 }).map { $0 - leadMs } ?? 0
        let offsets = zip(shifts, own).map { shift, distances in
            shift + (densestMedian(distances, minShare: 0.4).map { $0 - leadMs } ?? pooled)
        }
        let starts = lines.map { Double($0.startMs) }
        var steps = [AudioStep(fromMs: lines.first?.startMs ?? 0, offsetMs: Int(offsets[0].rounded()))]
        for index in 1..<levels.count {
            // In the subtitle's own time: after the last stretch of the level before, before the
            // first of this one.
            // Stretches between the two levels that weren't clear enough to join one still lean
            // to one side: the split between them that agrees best narrows where the change is.
            let lastBefore = levels[index - 1].last!.index, firstAfter = levels[index].first!.index
            let between = (clear + unclear).filter { $0.index > lastBefore && $0.index < firstAfter }.sorted { $0.index < $1.index }
            var split = 0
            var bestFit = -Float.infinity
            for cut in 0...between.count {
                let fit = between[..<cut].reduce(Float(0)) { $0 + value($1, at: shifts[index - 1]) }
                    + between[cut...].reduce(Float(0)) { $0 + value($1, at: shifts[index]) }
                if fit > bestFit { bestFit = fit; split = cut }
            }
            let lowWindow = split > 0 ? windows[between[split - 1].index] : levelWindows[index - 1].last!
            let highWindow = split < between.count ? windows[between[split].index] : levelWindows[index].first!
            let low = (Double(lowWindow.endMs) - offsets[index - 1]) / scale
            let high = (Double(highWindow.startMs) - offsets[index]) / scale
            var from: Double?
            var widest = -1.0
            var at = SubtitleAligner.bisectLeft(starts, low)
            while at + 1 < starts.count, starts[at + 1] <= high {
                let gap = starts[at + 1] - starts[at]
                if gap > widest { widest = gap; from = starts[at + 1] }
                at += 1
            }
            let change = Int((from ?? (low + high) / 2).rounded())
            guard change > steps[steps.count - 1].fromMs else { return nil }
            steps.append(AudioStep(fromMs: change, offsetMs: Int(offsets[index].rounded())))
        }
        return steps
    }

    /// Splits shifts (in film order) into levels: runs of at least two that stay within
    /// `stepLevelMs` of their median. The split with the least spread inside the levels wins,
    /// each extra level costing as much as a 400 ms miss on two stretches (so noise doesn't make
    /// levels); a shift that fits no level may be left out, at the cost of a 500 ms miss twice.
    /// Returns the kept indices per level.
    static func levels(_ shifts: [Double]) -> [[Int]] {
        let n = shifts.count
        let levelCost = 2 * 400.0 * 400.0
        let skipCost = 2 * 500.0 * 500.0
        func spread(_ range: Range<Int>) -> Double? {
            let values = Array(shifts[range])
            let middle = SubtitleAligner.median(values)
            guard values.allSatisfy({ abs($0 - middle) <= stepLevelMs }) else { return nil }
            let mean = values.reduce(0, +) / Double(values.count)
            return values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
        }
        // best[i]: the cheapest split of the first i shifts; from[i] how it ends.
        var best = [Double](repeating: .infinity, count: n + 1)
        var from = [(start: Int, isLevel: Bool)](repeating: (0, false), count: n + 1)
        best[0] = 0
        for end in 1...max(1, n) where n > 0 {
            if best[end - 1] + skipCost < best[end] { best[end] = best[end - 1] + skipCost; from[end] = (end - 1, false) }
            for start in stride(from: end - 2, through: 0, by: -1) {
                guard best[start].isFinite, let cost = spread(start..<end) else { continue }
                if best[start] + cost + levelCost < best[end] { best[end] = best[start] + cost + levelCost; from[end] = (start, true) }
            }
        }
        var result: [[Int]] = []
        var at = n
        while at > 0 {
            let step = from[at]
            if step.isLevel { result.insert(Array(step.start..<at), at: 0) }
            at = step.start
        }
        return result
    }

    /// The least-squares straight line through (time, shift) points.
    static func lineFit(times: [Double], shifts: [Double]) -> (slope: Double, intercept: Double, at: (Double) -> Double) {
        let n = Double(max(1, times.count))
        let mx = times.reduce(0, +) / n, my = shifts.reduce(0, +) / n
        let sxx = times.reduce(0) { $0 + ($1 - mx) * ($1 - mx) }
        let slope = sxx > 0 ? zip(times, shifts).reduce(0) { $0 + ($1.0 - mx) * ($1.1 - my) } / sxx : 0
        let intercept = my - slope * mx
        return (slope, intercept, { intercept + slope * $0 })
    }
}
