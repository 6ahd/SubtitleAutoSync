// AudioAligner.swift
// Lines a subtitle up with the video's speech when the video has no subtitles of its own to
// compare with. The speech found in a few stretches of the film (`SpeechTimeline`) and the
// subtitle's on-screen times become two on/off patterns; the subtitle's is slid over the
// speech for every shift up to ±5 minutes and every frame-rate ratio (`SubtitleAligner.scales`)
// and the best overlap wins:
//   1. Coarse: 100 ms steps, all shifts, all ratios (Accelerate's correlation), on where speech
//      is likely at all (`SpeechWindow.presence`).
//   2. Fine: 10 ms steps around the winner, on the sharp speech frames (`SpeechWindow.flags`).
//   3. Drift: each stretch's own best shift nearby; a steady change from the first stretch
//      to the last becomes a small speed correction.
//   4. Onsets: lines appear as their words start, so the nearest speech starts fine-tune it.
//   5. Safety: applied only when the winner stands far above every other shift (its peak
//      strength) and clearly beats the next best one more than 2 s away; a third of the film
//      that prefers another shift means another cut, and the subtitle is left as it is.
//      A main fit too weak alone still counts when speech starts point to the same shift on their
//      own and clearly (`AudioOnsets`): two independent looks rarely agree by chance.
//   6. Steps: a subtitle for another edit (other ad breaks) whose stretches each clearly prefer
//      their own shift, a few seconds apart, is moved level by level (`AudioStepFit`).
#if canImport(Accelerate)
import Accelerate
#endif
import Foundation

/// What audio matching found.
public struct AudioAlignment: Equatable, Sendable {
    /// The time change (`scale`, `offsetMs`) and match shares, as text matching reports them:
    /// `matched` is the share of 10 ms frames where speech and the subtitle agree.
    public var result: AlignmentResult
    public var decision: AlignmentDecision
    /// How far the winning shift stands above the average shift, in standard deviations.
    public var peakStrength: Double
    /// The share of agreeing frames with the subtitle as it is (no change).
    public var identityMatch: Double
    /// False when a third of the film prefers another shift (another cut).
    public var segmentsAgree: Bool
    /// A step-wise retiming (another edit of the video), or empty when one shift is used.
    public var steps: [AudioStep] = []
    /// What the speech starts alone point to (nil with too few of them).
    var onset: OnsetPeak?
}

/// Audio-based alignment of a subtitle to the speech in the video.
public enum AudioAligner {
    /// Thresholds, tuned on simulated and real film speech (`AudioAlignerTests`).
    public struct Options: Sendable {
        /// The largest shift searched, either way.
        public var maxOffsetMs = 300_000
        /// The winner's peak strength must reach this (standard deviations above the mean).
        public var minPeakStrength = 4.5
        /// The winner must beat the best shift more than 2 s away by this share of frames.
        public var minMargin = 0.08
        /// Changes smaller than this anywhere in the film count as already in sync.
        public var noopMs = 250
        /// Less speech than this can't be told from chance.
        public var minSpeechSeconds = 12.0
        /// Fewer subtitle lines inside the stretches than this can't be matched.
        public var minLinesHeard = 10
        /// A weaker main fit (at least `minCorroboratedStrength` and `minCorroboratedMargin`) is
        /// used when the speech starts' own peak lies within `onsetAgreeMs` of it and beats their
        /// best shift more than 2 s away by `minOnsetRatio`.
        public var minOnsetRatio = 1.35
        public var onsetAgreeMs = 1_000.0
        public var minCorroboratedStrength = 2.0
        public var minCorroboratedMargin = 0.03

        public init() {}
    }

    static let coarseMs = 100
    /// How much better (share of agreeing frames ×2) another speed must score than 1.0.
    static let otherSpeedMargin: Float = 0.02
    static let fineMs = SpeechTimeline.frameMs
    /// A line appears a little before its voice is heard (and speech is marked a frame or two
    /// after it starts): measured on Tears of Steel, the film's own subtitle sat 0.17 s before
    /// the detected speech starts. The final shift leaves the lines this far ahead.
    static let leadMs = 150.0

    public static func align(subtitle: [SubtitleInterval], speech: SpeechTimeline,
                             options: Options = Options()) -> AudioAlignment {
        var result = AlignmentResult()
        result.total = subtitle.count
        let windows = normalized(speech.windows)
        let heard = linesHeard(subtitle, windows: windows, maxOffsetMs: options.maxOffsetMs)
        guard speech.speechSeconds >= options.minSpeechSeconds, heard >= options.minLinesHeard,
              let first = subtitle.first, let last = subtitle.max(by: { $0.endMs < $1.endMs }) else {
            result.reason = speech.speechSeconds < options.minSpeechSeconds ? "too_little_speech" : "too_few_lines_heard"
            return AudioAlignment(result: result, decision: .unsure, peakStrength: 0, identityMatch: 0, segmentsAgree: true)
        }
        let grid = Grid(windows: windows, maxOffsetMs: options.maxOffsetMs)
        let coarseSpeech = windows.map { coarse(signs(of: $0.presence)) }
        let frameCount = Float(coarseSpeech.reduce(0) { $0 + $1.count })

        // 1. Coarse, every ratio.
        var best = (scale: 1.0, lag: grid.zeroLag, score: -Float.infinity)
        var bestCurve: [Float] = []
        var identity: Float = 0
        for scale in SubtitleAligner.scales {
            let mask = coarse(grid.mask(subtitle, scale: scale))
            let curve = sum(perWindowCorrelation(mask: mask, speech: coarseSpeech, grid: grid)).map { $0 / frameCount }
            if scale == 1.0 { identity = curve[grid.zeroLag] }
            // Another speed must win clearly: over a short stretch 1.000 and 1.001 score alike,
            // and the plain timing is the likelier one (a small real drift is fitted in step 3).
            let needed = scale == 1.0 ? best.score : best.score + (best.scale == 1.0 ? Self.otherSpeedMargin : 1e-6)
            if let top = curve.indices.max(by: { curve[$0] < curve[$1] }), curve[top] > needed {
                best = (scale, top, curve[top])
                bestCurve = curve
            }
        }
        let strength = peakStrength(bestCurve, at: best.lag)
        let rivalScore = rival(bestCurve, around: best.lag, excluding: 2_000 / coarseMs)
        var offset = Double(grid.offsetMs(ofLag: best.lag))

        // 2. Fine, 10 ms steps within ±200 ms.
        let fineMask = grid.mask(subtitle, scale: best.scale)
        let fineSpeech = windows.map { signs(of: $0.flags) }
        let fine = fineCorrelation(mask: fineMask, speech: fineSpeech, windows: windows, grid: grid,
                                   around: offset, reachMs: 200)
        offset = fine.offsetMs
        let fitted = offset

        // 3. Drift: each window's own best shift within ±2 s of the fine one.
        var scale = best.scale
        let local = localShifts(mask: fineMask, speech: fineSpeech, windows: windows, grid: grid, around: offset)
        if let drift = driftFit(local) {
            scale *= 1 + drift.slope
            offset = offset * (1 + drift.slope) + drift.intercept
        }

        // 4. Onsets: a line appears when its words start, but it stays up after they end, so the
        // overlap peak sits a little early; the nearest speech starts set the final shift.
        offset += onsetNudge(subtitle, windows: windows, scale: scale, offset: offset)

        // 5. Thirds of the film that prefer another shift: another cut.
        let agree = segmentsAgree(mask: coarse(grid.mask(subtitle, scale: best.scale)), speech: coarseSpeech,
                                  windows: windows, grid: grid, globalLag: best.lag)

        result.scale = scale
        result.offsetMs = Int(offset.rounded())
        result.matched = Double(best.score + 1) / 2
        result.rival = Double(rivalScore + 1) / 2
        result.hits = heard
        let moveAtStart = abs(Double(first.startMs) * (scale - 1) + offset)
        let moveAtEnd = abs(Double(last.endMs) * (scale - 1) + offset)
        result.maxMoveMs = Int(max(moveAtStart, moveAtEnd).rounded())
        result.peakStrength = strength

        let margin = Double(best.score - rivalScore) / 2
        let strong = strength >= options.minPeakStrength && margin >= options.minMargin
        let onset = onsetPeak(subtitle, windows: windows, scale: best.scale, maxOffsetMs: options.maxOffsetMs)
        let corroborated = !strong && strength >= options.minCorroboratedStrength
            && margin >= options.minCorroboratedMargin
            && onset.map { abs(Double($0.offsetMs) - fitted) <= options.onsetAgreeMs && $0.ratio >= options.minOnsetRatio } == true
        // 6. Steps: stretches that each clearly prefer their own shift, level by level, at
        // normal speed (a speed ratio can mimic a staircase), around where the fit found so far
        // puts the middle of the stretches.
        let plainMask = best.scale == 1 ? fineMask : grid.mask(subtitle, scale: 1)
        let middle = Double((windows.first?.startMs ?? 0) + (windows.last?.endMs ?? 0)) / 2
        let plainAround = offset + middle * (scale - 1)
        if let steps = stepFit(lines: subtitle, mask: plainMask, speech: fineSpeech, windows: windows, grid: grid,
                               scale: 1, around: plainAround) {
            result.scale = 1
            result.offsetMs = steps[0].offsetMs
            result.maxMoveMs = steps.map { abs($0.offsetMs) }.max() ?? 0
            result.reason = "steps"
            return AudioAlignment(result: result, decision: .sync, peakStrength: strength,
                                  identityMatch: Double(identity + 1) / 2, segmentsAgree: true, steps: steps,
                                  onset: onset)
        }
        let decision: AlignmentDecision
        if corroborated, let onset {
            // The main fit was too weak to place the lines finely; the speech starts place them.
            let placed = onset.medianMs - Self.leadMs
            result.offsetMs = Int(placed.rounded())
            let atStart = abs(Double(first.startMs) * (result.scale - 1) + placed)
            let atEnd = abs(Double(last.endMs) * (result.scale - 1) + placed)
            result.maxMoveMs = Int(max(atStart, atEnd).rounded())
            result.reason = "onsets"
        }
        if !strong && !corroborated {
            result.reason = "weak_peak"
            decision = .unsure
        } else if result.maxMoveMs < options.noopMs {
            decision = .inSync
        } else {
            decision = .sync
        }
        return AudioAlignment(result: result, decision: decision, peakStrength: strength,
                              identityMatch: Double(identity + 1) / 2, segmentsAgree: agree, onset: onset)
    }

    // MARK: - Signals

    /// The time axis shared by the speech and the subtitle: from `maxOffsetMs` before the first
    /// window to `maxOffsetMs` after the last, in 10 ms frames.
    struct Grid {
        let originMs: Int
        let frames: Int
        let maxOffsetMs: Int
        /// Each window's first coarse (100 ms) frame on the grid.
        let coarseStarts: [Int]

        init(windows: [SpeechWindow], maxOffsetMs: Int) {
            let start = (windows.map(\.startMs).min() ?? 0) - maxOffsetMs - 1_000
            originMs = start - ((start % coarseMs) + coarseMs) % coarseMs
            let end = (windows.map(\.endMs).max() ?? 0) + maxOffsetMs + 1_000
            frames = (end - originMs) / fineMs + 1
            self.maxOffsetMs = maxOffsetMs
            let origin = originMs
            coarseStarts = windows.map { ($0.startMs - origin) / coarseMs }
        }

        /// Coarse lags run from +maxOffset (lag 0) down to −maxOffset.
        var maxLag: Int { maxOffsetMs / coarseMs }
        var zeroLag: Int { maxLag }
        func offsetMs(ofLag lag: Int) -> Int { (maxLag - lag) * coarseMs }

        /// +1 where a subtitle line shows (after scaling its times), −1 elsewhere.
        func mask(_ lines: [SubtitleInterval], scale: Double) -> [Float] {
            var mask = [Float](repeating: -1, count: frames)
            for line in lines {
                let from = (Int((Double(line.startMs) * scale).rounded()) - originMs) / fineMs
                let to = (Int((Double(line.endMs) * scale).rounded()) - originMs) / fineMs
                let lower = max(0, from), upper = min(frames, to)
                if lower < upper { for frame in lower..<upper { mask[frame] = 1 } }
            }
            return mask
        }

        /// A window's first frame on the grid.
        func frame(of window: SpeechWindow) -> Int { (window.startMs - originMs) / fineMs }
    }

    /// Windows on 100 ms boundaries, so coarse frames of speech and subtitle line up.
    static func normalized(_ windows: [SpeechWindow]) -> [SpeechWindow] {
        windows.compactMap { window in
            let start = (window.startMs + fineMs / 2) / fineMs * fineMs
            let skip = ((coarseMs - start % coarseMs) % coarseMs) / fineMs
            let usable = (window.flags.count - skip) / (coarseMs / fineMs) * (coarseMs / fineMs)
            guard usable > 0 else { return nil }
            return SpeechWindow(startMs: start + skip * fineMs, flags: Array(window.flags[skip..<(skip + usable)]),
                                presence: Array(window.presence[skip..<(skip + usable)]))
        }
    }

    static func signs(of flags: [UInt8]) -> [Float] { flags.map { $0 == 1 ? 1 : -1 } }

    /// 10 ms values averaged into 100 ms ones.
    static func coarse(_ fine: [Float]) -> [Float] {
        let factor = coarseMs / fineMs
        return (0..<(fine.count / factor)).map { index in
            var total: Float = 0
            for value in fine[(index * factor)..<((index + 1) * factor)] { total += value }
            return total / Float(factor)
        }
    }

    // MARK: - Correlation

    /// For each window, the overlap with the subtitle at every coarse lag.
    static func perWindowCorrelation(mask: [Float], speech: [[Float]], grid: Grid) -> [[Float]] {
        let lags = 2 * grid.maxLag + 1
        return zip(speech, grid.coarseStarts).map { values, start in
            correlate(mask, from: start - grid.maxLag, filter: values, lags: lags)
        }
    }

    /// Σ_k signal[from + n + k] · filter[k] for n in 0..<lags; out-of-range signal counts as −1.
    static func correlate(_ signal: [Float], from: Int, filter: [Float], lags: Int) -> [Float] {
        let length = lags + filter.count - 1
        var segment = [Float](repeating: -1, count: length)
        let lower = max(0, from), upper = min(signal.count, from + length)
        if lower < upper {
            segment.replaceSubrange((lower - from)..<(upper - from), with: signal[lower..<upper])
        }
        var out = [Float](repeating: 0, count: lags)
        segment.withUnsafeBufferPointer { a in
            filter.withUnsafeBufferPointer { f in
                out.withUnsafeMutableBufferPointer { c in
                    #if canImport(Accelerate)
                    vDSP_conv(a.baseAddress!, 1, f.baseAddress!, 1, c.baseAddress!, 1,
                              vDSP_Length(lags), vDSP_Length(filter.count))
                    #else
                    // The same sum without Accelerate (Linux), eight terms at a time.
                    let signal = a.baseAddress!, weights = f.baseAddress!
                    let whole = filter.count & ~7
                    var lag = 0
                    while lag < lags {
                        var sums = SIMD8<Float>(repeating: 0)
                        var k = 0
                        while k < whole {
                            let x = UnsafeRawPointer(signal + lag + k).loadUnaligned(as: SIMD8<Float>.self)
                            let y = UnsafeRawPointer(weights + k).loadUnaligned(as: SIMD8<Float>.self)
                            sums += x * y
                            k += 8
                        }
                        var total = sums.sum()
                        while k < filter.count {
                            total += signal[lag + k] * weights[k]
                            k += 1
                        }
                        c[lag] = total
                        lag += 1
                    }
                    #endif
                }
            }
        }
        return out
    }

    static func sum(_ curves: [[Float]]) -> [Float] {
        guard var total = curves.first else { return [] }
        for curve in curves.dropFirst() {
            for index in total.indices { total[index] += curve[index] }
        }
        return total
    }

    /// How many standard deviations the curve's value at `lag` stands above its mean.
    static func peakStrength(_ curve: [Float], at lag: Int) -> Double {
        guard curve.count > 1 else { return 0 }
        let mean = curve.reduce(0, +) / Float(curve.count)
        let variance = curve.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(curve.count)
        guard variance > 0 else { return 0 }
        return Double((curve[lag] - mean) / variance.squareRoot())
    }

    /// The best value more than `excluding` lags from `lag`.
    static func rival(_ curve: [Float], around lag: Int, excluding: Int) -> Float {
        var best = -Float.infinity
        for index in curve.indices where abs(index - lag) > excluding { best = max(best, curve[index]) }
        return best.isFinite ? best : -1
    }

    /// The best offset within `reachMs` of `around`, in 10 ms steps, over all windows.
    static func fineCorrelation(mask: [Float], speech: [[Float]], windows: [SpeechWindow], grid: Grid,
                                around: Double, reachMs: Int) -> (offsetMs: Double, score: Float) {
        let steps = reachMs / fineMs
        let centre = Int((around / Double(fineMs)).rounded())
        var total = [Float](repeating: 0, count: 2 * steps + 1)
        for (values, window) in zip(speech, windows) {
            // Lag n ↔ offset (centre + steps − n) frames.
            let curve = correlate(mask, from: grid.frame(of: window) - centre - steps, filter: values, lags: 2 * steps + 1)
            for index in total.indices { total[index] += curve[index] }
        }
        let top = total.indices.max { total[$0] < total[$1] } ?? steps
        return (Double((centre + steps - top) * fineMs), total[top])
    }

    /// Each window's own best offset within ±2 s of `around`, with how clearly it stands out.
    static func localShifts(mask: [Float], speech: [[Float]], windows: [SpeechWindow], grid: Grid,
                            around: Double) -> [(timeMs: Double, shiftMs: Double, strength: Double)] {
        let steps = 2_000 / fineMs
        let centre = Int((around / Double(fineMs)).rounded())
        return zip(speech, windows).compactMap { values, window in
            guard window.speechShare >= 0.05 else { return nil }
            let curve = correlate(mask, from: grid.frame(of: window) - centre - steps, filter: values, lags: 2 * steps + 1)
            guard let top = curve.indices.max(by: { curve[$0] < curve[$1] }) else { return nil }
            let shift = Double((steps - top) * fineMs)
            let time = Double(window.startMs + window.endMs) / 2
            return (time, shift, peakStrength(curve, at: top))
        }
    }

    /// A straight line through the windows' own shifts: a steady speed difference left after the
    /// ratio search. Only when at least three clear windows spread over the film agree with it.
    static func driftFit(_ shifts: [(timeMs: Double, shiftMs: Double, strength: Double)])
        -> (slope: Double, intercept: Double)? {
        let clear = shifts.filter { $0.strength >= 4 }
        guard clear.count >= 3, let early = clear.map(\.timeMs).min(), let late = clear.map(\.timeMs).max(),
              late - early >= 20 * 60_000 else { return nil }
        let n = Double(clear.count)
        let mx = clear.reduce(0) { $0 + $1.timeMs } / n
        let my = clear.reduce(0) { $0 + $1.shiftMs } / n
        let sxx = clear.reduce(0) { $0 + ($1.timeMs - mx) * ($1.timeMs - mx) }
        let sxy = clear.reduce(0) { $0 + ($1.timeMs - mx) * ($1.shiftMs - my) }
        guard sxx > 0 else { return nil }
        let slope = sxy / sxx
        let intercept = my - slope * mx
        let residual = (clear.reduce(0) { $0 + pow($1.shiftMs - (intercept + slope * $1.timeMs), 2) } / n).squareRoot()
        // A real drift is small (under 0.2 %) and fits every window closely.
        guard abs(slope) < 0.002, residual < 120 else { return nil }
        // Too small to matter: keep the plain shift.
        if abs(slope) * (late - early) < 80, abs(intercept) < 40 { return nil }
        return (slope, intercept)
    }

    /// The median of the densest 300 ms of distances from each line's start (as mapped) to the
    /// nearest speech start within 0.5 s, less `leadMs`; zero with fewer than eight there.
    static func onsetNudge(_ lines: [SubtitleInterval], windows: [SpeechWindow], scale: Double, offset: Double) -> Double {
        densestMedian(onsetDistances(lines, windows: windows, scale: scale, offset: offset)).map { $0 - leadMs } ?? 0
    }

    /// For each line starting well inside a window (as mapped by `scale` and `offset`), the
    /// distance to the nearest speech start within `reachMs`.
    static func onsetDistances(_ lines: [SubtitleInterval], windows: [SpeechWindow], scale: Double, offset: Double,
                               reachMs: Double = 500) -> [Double] {
        var onsets: [Double] = []
        for window in windows {
            // Stray frames would read as speech starts: only runs that hold count.
            var flags = window.flags
            SpeechDetector.smooth(&flags, fillGap: 20, minRun: 15)
            for index in flags.indices.dropFirst() where flags[index] == 1 && flags[index - 1] == 0 {
                onsets.append(Double(window.startMs + index * fineMs))
            }
        }
        onsets.sort()
        guard !onsets.isEmpty else { return [] }
        var distances: [Double] = []
        for line in lines {
            let mapped = Double(line.startMs) * scale + offset
            guard windows.contains(where: { mapped >= Double($0.startMs + 700) && mapped <= Double($0.endMs - 700) }) else { continue }
            let at = SubtitleAligner.bisectLeft(onsets, mapped)
            let near = [at - 1, at].filter { onsets.indices.contains($0) }.map { onsets[$0] - mapped }
            if let closest = near.min(by: { abs($0) < abs($1) }), abs(closest) <= reachMs { distances.append(closest) }
        }
        return distances
    }

    /// The median of the densest 300 ms of `distances`, or nil with fewer than eight there (or
    /// less than `minShare` of them).
    /// Stray speech starts (side talk, noise) spread evenly and would pull a plain median toward
    /// no change; the densest stretch is where the lines' own voices are.
    static func densestMedian(_ distances: [Double], minShare: Double = 0) -> Double? {
        let sorted = distances.sorted()
        var densest = 0..<0
        var low = 0
        for high in sorted.indices {
            while sorted[high] - sorted[low] > 300 { low += 1 }
            if high + 1 - low > densest.count { densest = low..<(high + 1) }
        }
        guard densest.count >= 8, Double(densest.count) >= Double(sorted.count) * minShare else { return nil }
        return SubtitleAligner.median(Array(sorted[densest]))
    }

    /// Whether every third of the stretches (front, middle, back) prefers the global shift: a
    /// third whose own clear best lies more than 1.5 s away and beats the global shift there by
    /// 8 % of its frames belongs to another cut.
    static func segmentsAgree(mask: [Float], speech: [[Float]], windows: [SpeechWindow], grid: Grid,
                              globalLag: Int) -> Bool {
        guard windows.count >= 3 else { return true }
        let curves = perWindowCorrelation(mask: mask, speech: speech, grid: grid)
        let thirds = (0..<3).map { part in
            Array(curves.indices.filter { $0 * 3 / curves.count == part })
        }
        for group in thirds where !group.isEmpty {
            let frames = Float(group.reduce(0) { $0 + speech[$1].count })
            let curve = sum(group.map { curves[$0] }).map { $0 / frames }
            guard let top = curve.indices.max(by: { curve[$0] < curve[$1] }) else { continue }
            let far = abs(top - globalLag) > 1_500 / coarseMs
            let better = (curve[top] - curve[globalLag]) / 2 >= 0.08
            if far, better, peakStrength(curve, at: top) >= 6 { return false }
        }
        return true
    }

    /// Lines whose time (moved by any searched shift) can fall inside a window: an estimate
    /// of how many lines the speech can confirm.
    static func linesHeard(_ lines: [SubtitleInterval], windows: [SpeechWindow], maxOffsetMs: Int) -> Int {
        lines.filter { line in
            windows.contains { line.startMs >= $0.startMs - maxOffsetMs / 10 && line.startMs < $0.endMs + maxOffsetMs / 10 }
        }.count
    }
}

