import Foundation
import CoreGraphics

/// Cutboard project save format (`.cutboard`, JSON).
struct CutboardProjectFile: Codable {
    struct Rect: Codable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        init(_ r: CGRect) {
            x = Double(r.minX)
            y = Double(r.minY)
            width = Double(r.width)
            height = Double(r.height)
        }

        var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    struct Camera: Codable {
        var scale: Double
        var offsetX: Double
        var offsetY: Double
    }

    struct AudioLink: Codable {
        var urlPath: String
        var zero: Double
        var rangeStart: Double
        var rangeEnd: Double
    }

    struct Item: Codable {
        var id: UUID
        /// `"video"`, `"audio"`, or `"timeline"`.
        var kind: String
        var urlPath: String?
        var title: String?
        var frame: Rect
        var sourceStart: Double
        var duration: Double
        var audio: AudioLink?
        var subtitles: [TranscriptSegment]?
        var timelineBaseY: Double?
    }

    struct Group: Codable {
        var id: UUID
        var name: String
        var members: [UUID]
        var colorIndex: Int
    }

    var version: Int = 1
    var frameRateTitle: String
    var hideClipNames: Bool
    var showSubtitles: Bool?
    var camera: Camera
    var items: [Item]
    var groups: [Group]
}

extension TranscriptSegment: Equatable {
    static func == (lhs: TranscriptSegment, rhs: TranscriptSegment) -> Bool {
        lhs.start == rhs.start && lhs.end == rhs.end && lhs.text == rhs.text && lhs.words == rhs.words
    }
}
