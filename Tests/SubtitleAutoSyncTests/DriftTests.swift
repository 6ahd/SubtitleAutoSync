import XCTest
@testable import SubtitleAutoSync

/// Subtitles that start in step and slowly drift away (a 25 fps file on
/// a 23.976 fps video, or a small clock difference) are fixed by a time scale as well as an
/// offset, over the whole film.
final class DriftTests: XCTestCase {
    /// The reference's line starts: an English track's (the coordinator tests' fixture).
    private var reference: [Int] { CoordinatorTests.starts }

    /// The subtitle's starts when the reference's `ms` maps to `ms / scale - offset` in the file.
    private func drifted(scale: Double, offsetMs: Int) -> [Int] {
        reference.map { Int((Double($0) - Double(offsetMs)) / scale) }
    }

    func testFrameRateDriftIsFittedAsAScale() {
        // A 25 fps subtitle on a 23.976 fps video: in step at the start, minutes off by the end.
        let scale = 25.0 / 23.976
        let subtitle = drifted(scale: scale, offsetMs: 0)
        XCTAssertGreaterThan(abs(reference.last! - subtitle.last!), 60_000)
        let result = SubtitleAligner.align(reference: reference, subtitle: subtitle)
        XCTAssertEqual(result.scale, scale, accuracy: 0.0005)
        XCTAssertEqual(SubtitleAligner.decide(result), .sync)
        // Every line lands within a fraction of a second of its reference line.
        for (ref, sub) in zip(reference, subtitle) {
            XCTAssertEqual(result.map(Double(sub)), Double(ref), accuracy: 400)
        }
    }

    func testDriftWithAnOffsetIsFittedTogether() {
        let scale = 23.976 / 25.0
        let subtitle = drifted(scale: scale, offsetMs: 2_500)
        let result = SubtitleAligner.align(reference: reference, subtitle: subtitle)
        XCTAssertEqual(result.scale, scale, accuracy: 0.0005)
        XCTAssertEqual(Double(result.offsetMs), 2_500, accuracy: 300)
        XCTAssertEqual(SubtitleAligner.decide(result), .sync)
    }

    func testSmallClockDriftIsRefinedBeyondTheFixedRatios() {
        // 0.1 % slow: no frame-rate pair, about 7 s off after two hours; least squares finds it.
        let scale = 1.001
        let subtitle = drifted(scale: scale, offsetMs: 0)
        let result = SubtitleAligner.align(reference: reference, subtitle: subtitle)
        let lastError = abs(result.map(Double(subtitle.last!)) - Double(reference.last!))
        XCTAssertLessThan(lastError, 400)
    }
}
