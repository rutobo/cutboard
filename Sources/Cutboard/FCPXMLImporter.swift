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
    var audioGainDB: Double = 0
    var isMuted: Bool = false
    var markers: [ClipMarker] = []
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

    /// Parses FCPXML media `src` strings: `file://` URLs, unencoded `file://` URLs with spaces/Unicode,
    /// or raw POSIX paths starting with `/`.
    static func parseMediaURL(_ src: String) -> URL? {
        let trimmed = src.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).standardizedFileURL
        }
        if let url = URL(string: trimmed), url.isFileURL {
            return url.standardizedFileURL
        }
        let allowed = CharacterSet.urlPathAllowed.union(CharacterSet(charactersIn: ":%"))
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: allowed),
           let url = URL(string: encoded), url.isFileURL {
            return url.standardizedFileURL
        }
        if trimmed.lowercased().hasPrefix("file://localhost/") {
            let path = String(trimmed.dropFirst("file://localhost".count))
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        if trimmed.lowercased().hasPrefix("file:///") {
            let path = String(trimmed.dropFirst("file://".count))
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        return nil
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
            let clipIndex: Int?
            let assetStart: Double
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
                let srcURL = attr["src"].flatMap { FCPXMLImporter.parseMediaURL($0) }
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
                   let url = FCPXMLImporter.parseMediaURL(src) {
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

                var appendedClipIndex: Int? = nil
                var assetStart: Double = 0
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
                    appendedClipIndex = clips.count - 1
                    assetStart = asset.start
                }
                stack.append(StackEntry(
                    element: elementName,
                    timelineStart: timelineStart,
                    parentStart: clipStart,
                    lane: lane,
                    clipIndex: appendedClipIndex,
                    assetStart: assetStart
                ))

            case "adjust-volume":
                guard inSpine,
                      let clipIdx = stack.last?.clipIndex,
                      var amountStr = attr["amount"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !amountStr.isEmpty else { return }
                if amountStr.lowercased().hasSuffix("db") {
                    amountStr = String(amountStr.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                guard let db = Double(amountStr), db.isFinite else { return }
                if db <= -60.0 {
                    clips[clipIdx].audioGainDB = -60.0
                    if !clips[clipIdx].isAudioOnly {
                        clips[clipIdx].isMuted = true
                    }
                } else {
                    clips[clipIdx].audioGainDB = min(max(db, -60.0), 24.0)
                }

            case "marker", "chapter-marker":
                guard inSpine,
                      let top = stack.last,
                      let clipIdx = top.clipIndex,
                      let rawStart = FCPXMLImporter.parseTime(attr["start"]) else { return }
                let sourceTime = max(0, rawStart - top.assetStart)
                let rawValue = (attr["value"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let label = rawValue.isEmpty ? "Marker" : rawValue
                let rawNote = attr["note"]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let note = (rawNote?.isEmpty == false) ? rawNote : nil
                clips[clipIdx].markers.append(ClipMarker(
                    time: sourceTime,
                    label: label,
                    note: note,
                    color: "yellow"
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
                    lane: 0,
                    clipIndex: nil,
                    assetStart: 0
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
