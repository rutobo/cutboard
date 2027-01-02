import Foundation
import CoreGraphics

/// A named, color-coded marker anchored to a clip in source-file seconds.
struct ClipMarker: Codable, Equatable {
    var id: UUID
    /// Source-file seconds (stays in sync across splits and trims).
    var time: Double
    var label: String
    var note: String?
    /// Lowercase palette name: gray, red, orange, yellow, green, teal, blue, purple, pink.
    var color: String

    init(id: UUID = UUID(), time: Double, label: String, note: String? = nil, color: String = "yellow") {
        self.id = id
        self.time = time
        self.label = label
        self.note = note
        self.color = color
    }
}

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
        var markers: [ClipMarker]?
        var note: String?
        var audioGainDB: Double?
        var audioFadeInSeconds: Double?
        var audioFadeOutSeconds: Double?
        var trackLayer: Int?
    }

    struct Group: Codable {
        var id: UUID
        var name: String
        var members: [UUID]
        var colorIndex: Int
        var note: String?
    }

    var version: Int = 1
    var frameRateTitle: String
    var hideClipNames: Bool
    var showSubtitles: Bool?
    var audioCrossfadeFrames: Int?
    var camera: Camera
    var items: [Item]
    var groups: [Group]
}

extension TranscriptSegment: Equatable {
    static func == (lhs: TranscriptSegment, rhs: TranscriptSegment) -> Bool {
        lhs.start == rhs.start && lhs.end == rhs.end && lhs.text == rhs.text && lhs.words == rhs.words
    }
}
