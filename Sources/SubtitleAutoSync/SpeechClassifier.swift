// SpeechClassifier.swift
// Apple's built-in sound classifier (SoundAnalysis, public API) says how sure it is that each
// moment holds speech, which loudness alone can't tell from music and effects. Its answers
// come about every 0.2 s over 1 s of audio; `SpeechDetector` uses them to keep only the loud
// frames that are speech.
import Foundation
#if canImport(SoundAnalysis)
import AVFoundation
import SoundAnalysis
#endif

/// Speech confidence over time from the system classifier.
public enum SpeechClassifier {
    /// One answer per 10 ms frame (0–1); nil where the classifier isn't available.
    public static func confidence(samples: [Float], sampleRate: Int) -> [Float]? {
        #if canImport(SoundAnalysis)
        let hop = sampleRate * SpeechTimeline.frameMs / 1000
        guard hop > 0, samples.count > sampleRate,
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        request.windowDuration = CMTime(value: 1, timescale: 1)
        request.overlapFactor = 0.8
        let observer = Observer()
        let analyzer = SNAudioStreamAnalyzer(format: format)
        guard (try? analyzer.add(request, withObserver: observer)) != nil else { return nil }
        let chunk = 16_384
        var position = 0
        while position < samples.count {
            let count = min(chunk, samples.count - position)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return nil }
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { source in
                buffer.floatChannelData![0].update(from: source.baseAddress! + position, count: count)
            }
            analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(position))
            position += count
        }
        analyzer.completeAnalysis()
        let frames = samples.count / hop
        var total = [Float](repeating: 0, count: frames)
        var weight = [Float](repeating: 0, count: frames)
        for answer in observer.answers {
            let from = max(0, Int(answer.start * 100)), to = min(frames, Int((answer.start + answer.length) * 100))
            guard from < to else { continue }
            for frame in from..<to {
                total[frame] += answer.speech
                weight[frame] += 1
            }
        }
        return zip(total, weight).map { $1 > 0 ? $0 / $1 : 0 }
        #else
        return nil
        #endif
    }

    #if canImport(SoundAnalysis)
    /// Collects the classifier's answers (delivered on its own queue).
    private final class Observer: NSObject, SNResultsObserving, @unchecked Sendable {
        struct Answer { let start: Double; let length: Double; let speech: Float }
        private let lock = NSLock()
        private var collected: [Answer] = []
        var answers: [Answer] { lock.withLock { collected } }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            let speech = Float(result.classification(forIdentifier: "speech")?.confidence ?? 0)
            let answer = Answer(start: result.timeRange.start.seconds, length: result.timeRange.duration.seconds, speech: speech)
            lock.withLock { collected.append(answer) }
        }
    }
    #endif
}
