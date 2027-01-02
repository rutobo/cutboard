import CoreGraphics
import Foundation

/// Value-type snapshot of a canvas clip used for pure, testable subtitle resolution.
struct SubtitleClipSnapshot {
    let id: UUID
    let frame: CGRect
    let sourceStart: Double
    let duration: Double
    let isReady: Bool
    let isTimeline: Bool
    let isAudio: Bool
    let hasAudibleRange: Bool
    let audioGainDB: Double
    let subtitles: [TranscriptSegment]

    /// Subtitle text at `localTime` (seconds from the start of the clip),
    /// matching `CanvasItem.subtitleText(atClipTime:)`.
    func subtitleText(atClipTime localTime: Double) -> String? {
        guard !subtitles.isEmpty else { return nil }
        let t = sourceStart + localTime
        return subtitles.first(where: { t >= $0.start - 0.05 && t <= $0.end + 0.05 })?.text
    }
}

extension SubtitleClipSnapshot {
    @MainActor
    init(item: CanvasItem) {
        self.init(
            id: item.id,
            frame: item.frame,
            sourceStart: item.sourceStart,
            duration: item.duration,
            isReady: item.state == .ready,
            isTimeline: item.isTimeline,
            isAudio: item.isAudio,
            hasAudibleRange: item.audibleRange != nil,
            audioGainDB: item.audioGainDB,
            subtitles: item.subtitles
        )
    }
}

/// Resolves the active subtitle for a clip while enforcing strict vertical-stack isolation
/// and excluding muted fallback clips.
enum SubtitleResolver {
    /// Maximum vertical gap (in canvas world points) still considered flush/touching.
    static let verticalTouchTolerance: CGFloat = 0.5
    /// Clips at or below this gain (in dB) are treated as muted and excluded from subtitle fallback.
    static let muteThresholdDB: Double = -60.0

    static func resolve(
        activeID: UUID,
        localTime: Double,
        pool: [SubtitleClipSnapshot],
        secondWidth: CGFloat = Timeline.secondWidth
    ) -> String? {
        guard let active = pool.first(where: { $0.id == activeID }),
              active.isReady,
              !active.isTimeline else {
            return nil
        }

        let activeUnmuted = active.audioGainDB > muteThresholdDB
        let activeAudible = activeUnmuted && (active.hasAudibleRange || active.isAudio)

        if activeAudible, let own = active.subtitleText(atClipTime: localTime) {
            return own
        }

        let worldX = active.frame.minX + CGFloat(localTime) * secondWidth
        let coveringAtX = pool.filter { c in
            c.isReady && !c.isTimeline && c.duration > 0
                && c.frame.minX <= worldX + 0.01 && worldX <= c.frame.maxX + 0.01
        }

        // BFS from `active` over clips covering `worldX` to collect only the directly/transitively
        // vertically touching stack with no empty vertical gap exceeding `verticalTouchTolerance`.
        var visitedIDs: Set<UUID> = [active.id]
        var queue: [SubtitleClipSnapshot] = [active]
        var stack: [SubtitleClipSnapshot] = []
        var head = 0

        while head < queue.count {
            let current = queue[head]
            head += 1

            for candidate in coveringAtX where !visitedIDs.contains(candidate.id) {
                if areVerticallyConnected(current.frame, candidate.frame) {
                    visitedIDs.insert(candidate.id)
                    queue.append(candidate)
                    stack.append(candidate)
                }
            }
        }

        if activeUnmuted,
           !stack.contains(where: { !$0.subtitles.isEmpty && $0.audioGainDB > muteThresholdDB && ($0.hasAudibleRange || $0.isAudio) }),
           let own = active.subtitleText(atClipTime: localTime) {
            return own
        }

        let candidates = stack
            .filter { other in
                !other.subtitles.isEmpty && other.audioGainDB > muteThresholdDB
            }
            .sorted { a, b in
                let aAudible = a.hasAudibleRange || a.isAudio
                let bAudible = b.hasAudibleRange || b.isAudio
                if aAudible != bAudible { return aAudible }
                if a.frame.minY != b.frame.minY { return a.frame.minY < b.frame.minY }
                if a.frame.minX != b.frame.minX { return a.frame.minX < b.frame.minX }
                return a.id.uuidString < b.id.uuidString
            }

        for other in candidates {
            let otherLocal = Double((worldX - other.frame.minX) / secondWidth)
            if let found = other.subtitleText(atClipTime: otherLocal) {
                return found
            }
        }

        return nil
    }

    private static func areVerticallyConnected(_ a: CGRect, _ b: CGRect) -> Bool {
        a.minY <= b.maxY + verticalTouchTolerance && b.minY <= a.maxY + verticalTouchTolerance
    }
}
