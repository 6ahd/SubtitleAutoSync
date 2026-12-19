// SpeechTimeline.swift
// What audio sync knows about the video: for a few stretches of the film, which 10 ms frames
// have someone speaking. Built on the device from decoded audio (`SpeechDetector`) and matched
// against a subtitle's on-screen times by `AudioAligner`. Also the plan of which stretches to
// read (`SpeechSamplingPlan`), so a high-bitrate file isn't downloaded at length.
import Foundation

/// One subtitle line's time on screen, in milliseconds.
public struct SubtitleInterval: Equatable, Sendable {
    public var startMs: Int
    public var endMs: Int

    public init(startMs: Int, endMs: Int) {
        self.startMs = startMs
        self.endMs = endMs
    }
}

/// Speech found in one stretch of the film's audio.
public struct SpeechWindow: Equatable, Sendable {
    /// Where the stretch starts in the video, in milliseconds.
    public var startMs: Int
    /// One flag per `SpeechTimeline.frameMs`: 1 when someone speaks, with sharp edges (used to
    /// place the subtitle to the tenth of a second).
    public var flags: [UInt8]
    /// The same frames, 1 wherever speech is likely, with soft edges (used to find the place at
    /// all: fewer misses, so the right shift stands out more).
    public var presence: [UInt8]

    public init(startMs: Int, flags: [UInt8], presence: [UInt8]? = nil) {
        self.startMs = startMs
        self.flags = flags
        self.presence = presence ?? flags
    }

    /// Where the stretch ends, in milliseconds.
    public var endMs: Int { startMs + flags.count * SpeechTimeline.frameMs }

    /// The share of frames with speech.
    public var speechShare: Double {
        flags.isEmpty ? 0 : Double(flags.reduce(0) { $0 + Int($1) }) / Double(flags.count)
    }
}

/// The speech found in every stretch read, in time order.
public struct SpeechTimeline: Equatable, Sendable {
    /// Frame length of `SpeechWindow.flags`.
    public static let frameMs = 10

    public var windows: [SpeechWindow]
    /// Which channel was listened to, for logs ("centre", "downmix").
    public var channelDescription: String

    public init(windows: [SpeechWindow], channelDescription: String = "") {
        self.windows = windows.sorted { $0.startMs < $1.startMs }
        self.channelDescription = channelDescription
    }

    /// Seconds of audio listened to.
    public var listenedSeconds: Double {
        Double(windows.reduce(0) { $0 + $1.flags.count } * Self.frameMs) / 1000
    }

    /// Seconds of speech found.
    public var speechSeconds: Double {
        Double(windows.reduce(0) { $0 + $1.flags.reduce(0) { $0 + Int($1) } } * Self.frameMs) / 1000
    }
}

/// Which stretches of a film to read for audio sync, in the order to read them.
public enum SpeechSamplingPlan {
    /// About what eight stretches may download together (the video comes along with the audio).
    public static let defaultBudgetBytes: Double = 400 * 1_048_576
    /// Stretches read before an early answer is trusted.
    public static let minimumBeforeStopping = 4
    /// Reading order over twelve evenly spread slots: each new stretch lands between the ones
    /// read, so any first few cover the whole film.
    static let order = [0, 6, 3, 9, 1, 7, 4, 10, 2, 8, 5, 11]

    /// Stretches spread over the film (skipping the opening and the end credits), in reading
    /// order. The reader may stop after `minimumBeforeStopping` once the answer is clear. Each is
    /// 20–60 s: eight together take about `budgetBytes`. A heavy file (over 5 MB/s, a remux) gets
    /// at most eight.
    /// - Parameters:
    ///   - duration: The film's length in seconds.
    ///   - bytesPerSecond: The file's average rate (size / duration); nil when unknown.
    public static func windows(duration: Double, bytesPerSecond: Double?,
                               budgetBytes: Double = defaultBudgetBytes) -> [ClosedRange<Double>] {
        guard duration > 180 else { return duration > 20 ? [0...duration] : [] }
        let rate = max(bytesPerSecond ?? 1_000_000, 50_000)
        let slots = order.count
        let length = min(min(max(budgetBytes / rate / 8, 20), 60), duration * 0.9 / Double(slots))
        let count = rate > 5_000_000 ? 8 : slots
        // The middle 90 %: opening logos and end credits carry little speech.
        let from = duration * 0.03
        let span = duration * 0.90
        return order.prefix(count).map { slot in
            let centre = from + span * (Double(slot) + 0.5) / Double(slots)
            let start = max(0, centre - length / 2)
            return start...min(duration, start + length)
        }
    }
}
