import CoreGraphics
import Foundation
import XCTest
@testable import Cutboard

final class SubtitleIsolationTests: XCTestCase {
    private let secondWidth: CGFloat = 40.0

    private func makeClip(
        id: UUID = UUID(),
        x: CGFloat = 0,
        y: CGFloat,
        duration: Double = 10.0,
        height: CGFloat = 60.0,
        sourceStart: Double = 0.0,
        isReady: Bool = true,
        isTimeline: Bool = false,
        isAudio: Bool = false,
        hasAudibleRange: Bool = true,
        audioGainDB: Double = 0.0,
        subtitles: [TranscriptSegment] = []
    ) -> SubtitleClipSnapshot {
        SubtitleClipSnapshot(
            id: id,
            frame: CGRect(x: x, y: y, width: CGFloat(duration) * secondWidth, height: height),
            sourceStart: sourceStart,
            duration: duration,
            isReady: isReady,
            isTimeline: isTimeline,
            isAudio: isAudio,
            hasAudibleRange: hasAudibleRange,
            audioGainDB: audioGainDB,
            subtitles: subtitles
        )
    }

    func testVerticallySeparatedTracksLargeGapDoNotBleed() {
        let upper = makeClip(
            y: 0,
            height: 60,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "Upper track speech")]
        )
        // 48pt vertical empty canvas gap between upper (maxY=60) and lower (minY=108).
        let lower = makeClip(
            y: 108,
            height: 60,
            subtitles: []
        )

        let resolved = SubtitleResolver.resolve(
            activeID: lower.id,
            localTime: 2.0,
            pool: [upper, lower],
            secondWidth: secondWidth
        )
        XCTAssertNil(resolved)
    }

    func testVerticallySeparatedTracksSmallGapDoNotBleed() {
        let upper = makeClip(
            y: 0,
            height: 60,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "Upper track speech")]
        )
        // 2pt vertical gap (> 0.5pt tolerance) between upper (maxY=60) and lower (minY=62).
        let lower = makeClip(
            y: 62,
            height: 60,
            subtitles: []
        )

        let resolved = SubtitleResolver.resolve(
            activeID: lower.id,
            localTime: 2.0,
            pool: [upper, lower],
            secondWidth: secondWidth
        )
        XCTAssertNil(resolved)
    }

    func testFlushBRollInheritsARollSubtitle() {
        // B-roll sits flush on top of A-roll: broll.maxY (60) == aroll.minY (60).
        let broll = makeClip(
            y: 0,
            height: 60,
            hasAudibleRange: false,
            subtitles: []
        )
        let aroll = makeClip(
            y: 60,
            height: 60,
            hasAudibleRange: true,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "A-roll narration")]
        )

        let resolved = SubtitleResolver.resolve(
            activeID: broll.id,
            localTime: 2.5,
            pool: [broll, aroll],
            secondWidth: secondWidth
        )
        XCTAssertEqual(resolved, "A-roll narration")
    }

    func testTransitiveFlushStackInheritsDetachedAudioSubtitle() {
        // B-roll (0..60) flush on silent video A-roll (60..120) flush on detached audio (120..150).
        let broll = makeClip(
            y: 0,
            height: 60,
            hasAudibleRange: false,
            subtitles: []
        )
        let silentVideo = makeClip(
            y: 60,
            height: 60,
            hasAudibleRange: false,
            subtitles: []
        )
        let detachedAudio = makeClip(
            y: 120,
            height: 30,
            isAudio: true,
            hasAudibleRange: true,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "Detached audio line")]
        )

        let resolved = SubtitleResolver.resolve(
            activeID: broll.id,
            localTime: 1.5,
            pool: [broll, silentVideo, detachedAudio],
            secondWidth: secondWidth
        )
        XCTAssertEqual(resolved, "Detached audio line")
    }

    func testMutedFallbackClipIsExcluded() {
        let broll = makeClip(
            y: 0,
            height: 60,
            hasAudibleRange: false,
            subtitles: []
        )
        let mutedAtThreshold = makeClip(
            y: 60,
            height: 60,
            hasAudibleRange: true,
            audioGainDB: -60.0,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "Muted at threshold")]
        )
        let mutedBelowThreshold = makeClip(
            y: 120,
            height: 60,
            hasAudibleRange: true,
            audioGainDB: -65.0,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "Muted below threshold")]
        )

        let resolvedAtThreshold = SubtitleResolver.resolve(
            activeID: broll.id,
            localTime: 2.0,
            pool: [broll, mutedAtThreshold],
            secondWidth: secondWidth
        )
        XCTAssertNil(resolvedAtThreshold)

        let resolvedBelowThreshold = SubtitleResolver.resolve(
            activeID: broll.id,
            localTime: 2.0,
            pool: [broll, mutedAtThreshold, mutedBelowThreshold],
            secondWidth: secondWidth
        )
        XCTAssertNil(resolvedBelowThreshold)
    }

    func testActiveClipOwnSubtitleTakesPrecedenceOverFlushClipBelow() {
        let top = makeClip(
            y: 0,
            height: 60,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "Own subtitle")]
        )
        let bottom = makeClip(
            y: 60,
            height: 60,
            subtitles: [TranscriptSegment(start: 0, end: 5, text: "Lower subtitle")]
        )

        let resolved = SubtitleResolver.resolve(
            activeID: top.id,
            localTime: 2.0,
            pool: [top, bottom],
            secondWidth: secondWidth
        )
        XCTAssertEqual(resolved, "Own subtitle")
    }
}
