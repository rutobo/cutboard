import Foundation

/// Parsed FCPXML project (exported from DaVinci Resolve / Final Cut Pro).
struct FCPXMLProject {
    let name: String
    let frameRate: FrameRate?
    let totalDuration: Double
    let clips: [FCPXMLClip]
}

struct FCPXMLClip {
    let url: URL
    let name: String
    /// Clip start offset on the timeline (from 0), in seconds.
    let offset: Double
    /// Offset within the source file (`clip.start - asset.start`), in seconds.
    let sourceStart: Double
    /// Clip duration on the timeline, in seconds.
    let duration: Double
    /// Track lane: 0 = primary spine, >0 = above spine, <0 = below spine (audio/connected clips).
    let lane: Int
    let isAudioOnly: Bool
}

enum FCPXMLImporter {
    static func parse(url: URL) throws -> FCPXMLProject {
        let xmlURL: URL
        if url.pathExtension.lowercased() == "fcpxmld" {
            xmlURL = url.appendingPathComponent("Info.fcpxml")
        } else {
            xmlURL = url
        }
        let data = try Data(contentsOf: xmlURL)
        return try parse(data: data, fallbackName: url.deletingPathExtension().lastPathComponent)
    }

    static func parse(data: Data, fallbackName: String = "Timeline") throws -> FCPXMLProject {
        let delegate = ParserDelegate(fallbackName: fallbackName)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? NSError(
                domain: "Cutboard.FCPXML",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to parse FCPXML."]
            )
        }
        return delegate.buildProject()
    }

    /// Parses FCPXML rational time values: `"0s"`, `"1001/24000s"`, `"12.5s"`.
    static func parseTime(_ raw: String?) -> Double? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasSuffix("s") { s.removeLast() }
        if let slash = s.firstIndex(of: "/") {
            let numStr = String(s[..<slash])
            let denStr = String(s[s.index(after: slash)...])
            guard let num = Double(numStr), let den = Double(denStr), den != 0 else { return nil }
            return num / den
        }
        return Double(s)
    }

    private static func closestFrameRate(frameDuration: Double) -> FrameRate? {
        guard frameDuration > 0 else { return nil }
        let fps = 1.0 / frameDuration
        return FrameRate.all.min(by: { abs($0.fps - fps) < abs($1.fps - fps) })
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        struct AssetInfo {
            let id: String
            let name: String
            let start: Double
            let duration: Double
            let hasVideo: Bool
            let hasAudio: Bool
            var url: URL?
        }

        struct StackEntry {
            let element: String
            let timelineStart: Double
            let parentStart: Double
            let lane: Int
        }

        private let fallbackName: String
        private var formats: [String: Double] = [:] // format id -> frameDuration (sec)
        private var assets: [String: AssetInfo] = [:]
        private var currentAssetID: String?
        private var projectName: String?
        private var eventName: String?
        private var sequenceFrameDuration: Double?
        private var sequenceDuration: Double = 0
        private var sequenceTCStart: Double = 0
        private var inSpine = false
        private var spineDepth = 0
        private var spineCursor: Double = 0
        private var stack: [StackEntry] = []
        private var clips: [FCPXMLClip] = []

        init(fallbackName: String) {
            self.fallbackName = fallbackName
        }

        func buildProject() -> FCPXMLProject {
            let name = projectName ?? eventName ?? fallbackName
            let rate = sequenceFrameDuration.flatMap { FCPXMLImporter.closestFrameRate(frameDuration: $0) }
            let computedTotal = clips.map { $0.offset + $0.duration }.max() ?? 0
            let total = sequenceDuration > 0 ? sequenceDuration : computedTotal
            return FCPXMLProject(name: name, frameRate: rate, totalDuration: total, clips: clips)
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attr: [String: String]) {
            switch elementName {
            case "format":
                if let id = attr["id"], let fd = FCPXMLImporter.parseTime(attr["frameDuration"]) {
                    formats[id] = fd
                }

            case "asset":
                guard let id = attr["id"] else { return }
                let srcURL = attr["src"].flatMap { URL(string: $0)?.standardizedFileURL }
                let info = AssetInfo(
                    id: id,
                    name: attr["name"] ?? id,
                    start: FCPXMLImporter.parseTime(attr["start"]) ?? 0,
                    duration: FCPXMLImporter.parseTime(attr["duration"]) ?? 0,
                    hasVideo: attr["hasVideo"] == "1",
                    hasAudio: attr["hasAudio"] == "1",
                    url: srcURL
                )
                assets[id] = info
                currentAssetID = id

            case "media-rep":
                if let assetID = currentAssetID,
                   var info = assets[assetID],
                   let src = attr["src"],
                   let url = URL(string: src)?.standardizedFileURL {
                    // Prefer original-media, falling back to any representation if none is set yet.
                    if attr["kind"] == "original-media" || info.url == nil {
                        info.url = url
                        assets[assetID] = info
                    }
                }

            case "event":
                if eventName == nil, let n = attr["name"], !n.isEmpty { eventName = n }

            case "project":
                if projectName == nil, let n = attr["name"], !n.isEmpty { projectName = n }

            case "sequence":
                if let fmtID = attr["format"], let fd = formats[fmtID] {
                    sequenceFrameDuration = fd
                }
                if let dur = FCPXMLImporter.parseTime(attr["duration"]) {
                    sequenceDuration = dur
                }
                sequenceTCStart = FCPXMLImporter.parseTime(attr["tcStart"]) ?? 0

            case "spine":
                inSpine = true
                spineDepth += 1
                spineCursor = 0

            case "asset-clip", "video", "audio", "clip":
                guard inSpine else { return }
                let lane = Int(attr["lane"] ?? "0") ?? 0
                let duration = FCPXMLImporter.parseTime(attr["duration"]) ?? 0
                let explicitOffset = FCPXMLImporter.parseTime(attr["offset"])
                let clipStart = FCPXMLImporter.parseTime(attr["start"]) ?? 0

                let timelineStart: Double
                if let parent = stack.last {
                    // Connected clip (nested inside another clip or gap).
                    let rel = (explicitOffset ?? parent.parentStart) - parent.parentStart
                    timelineStart = max(0, parent.timelineStart + rel)
                } else {
                    // Clip on the primary storyline (spine).
                    if let off = explicitOffset {
                        timelineStart = max(0, off - sequenceTCStart)
                        spineCursor = timelineStart + duration
                    } else {
                        timelineStart = max(0, spineCursor)
                        spineCursor += duration
                    }
                }

                if let ref = attr["ref"], let asset = assets[ref], let url = asset.url, duration > 1e-4 {
                    let sourceStart = max(0, clipStart - asset.start)
                    let isAudioOnly = elementName == "audio" || (!asset.hasVideo && asset.hasAudio)
                    clips.append(FCPXMLClip(
                        url: url,
                        name: attr["name"] ?? asset.name,
                        offset: timelineStart,
                        sourceStart: sourceStart,
                        duration: duration,
                        lane: lane,
                        isAudioOnly: isAudioOnly
                    ))
                }
                stack.append(StackEntry(
                    element: elementName,
                    timelineStart: timelineStart,
                    parentStart: clipStart,
                    lane: lane
                ))

            case "gap":
                guard inSpine else { return }
                let duration = FCPXMLImporter.parseTime(attr["duration"]) ?? 0
                let explicitOffset = FCPXMLImporter.parseTime(attr["offset"])
                let gapStart = FCPXMLImporter.parseTime(attr["start"]) ?? 0
                let timelineStart: Double
                if let off = explicitOffset, stack.isEmpty {
                    timelineStart = max(0, off - sequenceTCStart)
                    spineCursor = timelineStart + duration
                } else if stack.isEmpty {
                    timelineStart = spineCursor
                    spineCursor += duration
                } else {
                    timelineStart = stack.last!.timelineStart
                }
                stack.append(StackEntry(
                    element: elementName,
                    timelineStart: timelineStart,
                    parentStart: gapStart,
                    lane: 0
                ))

            default:
                break
            }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            switch elementName {
            case "asset":
                currentAssetID = nil
            case "spine":
                spineDepth = max(0, spineDepth - 1)
                if spineDepth == 0 { inSpine = false }
            case "asset-clip", "video", "audio", "clip", "gap":
                if let last = stack.last, last.element == elementName {
                    stack.removeLast()
                }
            default:
                break
            }
        }
    }
}
