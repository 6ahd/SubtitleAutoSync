// AutoSyncEngine+Audio.swift
// Audio sync's entry point: a subtitle file plus the speech heard in the video
// (`SpeechTimeline`) give the same outcomes as text matching (`AutoSyncOutcome`), so the player
// treats both alike. Only the timestamps are rewritten, as with text matching.
import Foundation

public extension SubtitleAutoSyncEngine {
    /// Re-times `subtitle` to the speech in `speech`. Runs off the caller's actor.
    nonisolated func synchronize(subtitle: Data, fileName: String, speech: SpeechTimeline,
                                 options: AudioAligner.Options = AudioAligner.Options()) async -> AutoSyncOutcome {
        if subtitle.isEmpty || subtitle.count > configuration.maxSubtitleBytes { return .invalidSubtitle }
        let minLines = configuration.minSubtitleLines
        return await Task.detached(priority: .utility) {
            Self.analyzeAudio(raw: [UInt8](subtitle), fileName: fileName, speech: speech,
                              minLines: minLines, options: options)
        }.value
    }

    /// The pure part (no state; any thread).
    static func analyzeAudio(raw: [UInt8], fileName: String, speech: SpeechTimeline, minLines: Int = 30,
                             options: AudioAligner.Options = AudioAligner.Options()) -> AutoSyncOutcome {
        let lines = SubtitleTiming.parseIntervals(raw, name: fileName)
        if lines.count < minLines { return .tooFewLines(lines.count) }
        // Songs, signs and sound notes aren't speech: they are left out of the comparison.
        let dialogue = SubtitleTiming.parseIntervals(raw, name: fileName, dialogueOnly: true)
        var alignment = AudioAligner.align(subtitle: dialogue, speech: speech, options: options)
        if alignment.decision == .unsure, dialogue.count < lines.count {
            alignment = AudioAligner.align(subtitle: lines, speech: speech, options: options)
        }
        switch alignment.decision {
        case .inSync:
            return .alreadyInSync(alignment.result)
        case .unsure:
            return .unsure(alignment.result)
        case .sync:
            guard alignment.segmentsAgree else {
                return .differentCut(alignment.result, SubtitleAligner.SegmentCheck(ok: false, segments: []))
            }
            let result = alignment.result
            let out = alignment.steps.isEmpty
                ? SubtitleTiming.applyTransform(raw, scale: result.scale, offsetMs: result.offsetMs, name: fileName)
                : SubtitleTiming.applySteps(raw, scale: result.scale, steps: alignment.steps, name: fileName)
            return .synced(SyncedSubtitle(data: Data(out), alignment: result, fromCache: false))
        }
    }
}
