import AppKit
import AVFoundation
import UniformTypeIdentifiers

/// Exports a Cutboard Timeline block to FCPXML v1.10 compatible with
/// DaVinci Resolve, Final Cut Pro, and Cutboard's `FCPXMLImporter`.
@MainActor
enum FCPXMLExporter {
    struct ExportClip {
        let id: UUID
        let url: URL
        let name: String
        let kind: CanvasItem.Kind
        let timelineStart: Double
        let sourceStart: Double
        let duration: Double
        let fileDuration: Double
        let layer: Int
        let audioGainDB: Double
        let isMutedVideo: Bool
        let hasNativeAudio: Bool
        let markers: [ClipMarker]
    }

    struct ExportSummary {
        let outputPath: String
        let durationSeconds: Double
        let clipCount: Int
        let assetCount: Int
        let markerCount: Int
    }

    private struct PlacedClip {
        let clip: ExportClip
        let timelineStart: Double
        let sourceStart: Double
        let duration: Double
        let lane: Int
    }

    private enum SpineItem {
        case clip(PlacedClip)
        case gap(start: Double, duration: Double)

        var timelineStart: Double {
            switch self {
            case .clip(let p): return p.timelineStart
            case .gap(let start, _): return start
            }
        }

        var duration: Double {
            switch self {
            case .clip(let p): return p.duration
            case .gap(_, let dur): return dur
            }
        }

        var timelineEnd: Double { timelineStart + duration }

        var parentStart: Double {
            switch self {
            case .clip(let p): return p.sourceStart
            case .gap: return 0.0
            }
        }
    }

    private struct AssetResource {
        let id: String
        let name: String
        let url: URL
        let duration: Double
        let hasVideo: Bool
        let hasAudio: Bool
    }

    // MARK: - Interactive & Headless Entry Points

    /// Prompt for a destination `.fcpxml` path, write FCPXML v1.10, and reveal in Finder.
    static func run(timelineName: String, clips: [ExportClip], frameRate: FrameRate, in window: NSWindow) {
        let panel = NSSavePanel()
        let fcpxmlType = UTType(filenameExtension: "fcpxml") ?? .xml
        panel.allowedContentTypes = [fcpxmlType]
        let safe = timelineName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safe.isEmpty ? "Timeline" : safe).fcpxml"
        panel.canCreateDirectories = true
        panel.title = "Export FCPXML"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                _ = Task { @MainActor in
                    switch await exportHeadless(timelineName: timelineName, clips: clips, frameRate: frameRate, to: url) {
                    case .success:
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    case .failure(let err):
                        TimelineExporter.fail(err.message, in: window)
                    }
                }
            }
        }
    }

    /// Headless export (for MCP and UI): generates FCPXML v1.10 and writes it atomically to `url`.
    static func exportHeadless(
        timelineName: String,
        clips: [ExportClip],
        frameRate: FrameRate,
        to url: URL
    ) async -> Result<ExportSummary, MCPError> {
        // 1. Trim any clips starting before timeline 0 and drop empty clips.
        var trimmed: [PlacedClip] = []
        trimmed.reserveCapacity(clips.count)
        for c in clips {
            var tlStart = c.timelineStart
            var srcStart = c.sourceStart
            var dur = c.duration
            if tlStart < 0 {
                let head = -tlStart
                srcStart += head
                dur -= head
                tlStart = 0
            }
            guard dur > 1e-4 else { continue }
            trimmed.append(PlacedClip(clip: c, timelineStart: tlStart, sourceStart: srcStart, duration: dur, lane: c.layer))
        }
        guard !trimmed.isEmpty else {
            return .failure(.init(message: "No valid clips to export."))
        }

        // 2. Resolve render resolution from the first video clip's oriented natural size.
        let (width, height) = await resolveRenderResolution(from: trimmed)

        // 3. Deduplicate media assets by standardized path and inspect tracks/durations.
        var assetByPath: [String: AssetResource] = [:]
        var orderedAssets: [AssetResource] = []
        var nextAssetIndex = 2 // r1 is reserved for <format>

        for placed in trimmed {
            let c = placed.clip
            let stdURL = c.url.standardizedFileURL
            let pathKey = stdURL.path
            if assetByPath[pathKey] != nil { continue }

            let avAsset = AVURLAsset(url: stdURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let videoTracks = (try? await avAsset.loadTracks(withMediaType: .video)) ?? []
            let audioTracks = (try? await avAsset.loadTracks(withMediaType: .audio)) ?? []
            let loadedDuration = (try? await avAsset.load(.duration)).map(CMTimeGetSeconds) ?? 0

            let hasVideo: Bool
            let hasAudio: Bool
            if !videoTracks.isEmpty || !audioTracks.isEmpty {
                hasVideo = !videoTracks.isEmpty
                hasAudio = !audioTracks.isEmpty
            } else {
                hasVideo = c.kind == .video
                hasAudio = c.kind == .audio || c.hasNativeAudio
            }
            let assetDuration = max(
                loadedDuration.isFinite && loadedDuration > 0 ? loadedDuration : 0,
                c.fileDuration,
                placed.sourceStart + placed.duration
            )

            let resID = "r\(nextAssetIndex)"
            nextAssetIndex += 1
            let resource = AssetResource(
                id: resID,
                name: stdURL.deletingPathExtension().lastPathComponent,
                url: stdURL,
                duration: assetDuration,
                hasVideo: hasVideo,
                hasAudio: hasAudio
            )
            assetByPath[pathKey] = resource
            orderedAssets.append(resource)
        }

        // 4. Separate primary storyline (layer == 0, non-overlapping) from connected clips.
        let primaryCandidates = trimmed
            .filter { $0.lane == 0 }
            .sorted { a, b in
                if abs(a.timelineStart - b.timelineStart) > 1e-6 { return a.timelineStart < b.timelineStart }
                let ka = a.clip.kind == .video ? 0 : 1
                let kb = b.clip.kind == .video ? 0 : 1
                if ka != kb { return ka < kb }
                return a.clip.id.uuidString < b.clip.id.uuidString
            }

        var primaryClips: [PlacedClip] = []
        var connectedClips: [PlacedClip] = []
        var spineEnd: Double = 0.0

        for candidate in primaryCandidates {
            if candidate.timelineStart >= spineEnd - 0.005 {
                let snappedStart = max(spineEnd, candidate.timelineStart)
                let placed = PlacedClip(
                    clip: candidate.clip,
                    timelineStart: snappedStart,
                    sourceStart: candidate.sourceStart,
                    duration: candidate.duration,
                    lane: 0
                )
                primaryClips.append(placed)
                spineEnd = snappedStart + candidate.duration
            } else {
                let promotedLane = candidate.clip.kind == .audio ? -1 : 1
                connectedClips.append(PlacedClip(
                    clip: candidate.clip,
                    timelineStart: candidate.timelineStart,
                    sourceStart: candidate.sourceStart,
                    duration: candidate.duration,
                    lane: promotedLane
                ))
            }
        }

        for other in trimmed where other.lane != 0 {
            connectedClips.append(other)
        }

        connectedClips.sort { a, b in
            if abs(a.timelineStart - b.timelineStart) > 1e-6 { return a.timelineStart < b.timelineStart }
            if a.lane != b.lane { return a.lane < b.lane }
            return a.clip.id.uuidString < b.clip.id.uuidString
        }

        let maxPrimaryEnd = primaryClips.map { $0.timelineStart + $0.duration }.max() ?? 0.0
        let maxConnectedEnd = connectedClips.map { $0.timelineStart + $0.duration }.max() ?? 0.0
        let totalDuration = max(maxPrimaryEnd, maxConnectedEnd)

        // 5. Build contiguous spine items covering [0, totalDuration].
        var spineItems: [SpineItem] = []
        var cursor: Double = 0.0
        for p in primaryClips {
            if p.timelineStart - cursor > 1e-4 {
                spineItems.append(.gap(start: cursor, duration: p.timelineStart - cursor))
            }
            spineItems.append(.clip(p))
            cursor = p.timelineStart + p.duration
        }
        if totalDuration - cursor > 1e-4 || spineItems.isEmpty {
            let tailDur = max(totalDuration - cursor, 0.0)
            if tailDur > 1e-4 {
                spineItems.append(.gap(start: cursor, duration: tailDur))
            }
        }

        // 6. Attach each connected clip to its covering spine item.
        var childrenBySpineIndex: [Int: [PlacedClip]] = [:]
        for c in connectedClips {
            let parentIdx: Int
            if let exact = spineItems.firstIndex(where: {
                $0.timelineStart <= c.timelineStart + 0.005 && c.timelineStart < $0.timelineEnd - 1e-4
            }) {
                parentIdx = exact
            } else if let prev = spineItems.lastIndex(where: { $0.timelineStart <= c.timelineStart + 0.005 }) {
                parentIdx = prev
            } else {
                parentIdx = max(0, spineItems.count - 1)
            }
            childrenBySpineIndex[parentIdx, default: []].append(c)
        }

        // 7. Serialize FCPXML v1.10 document.
        let (frameNum, frameDen) = frameFraction(for: frameRate)
        let frameDurStr = fcpxmlFrameDuration(frameNum: frameNum, frameDen: frameDen)
        let cleanTitle = timelineName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Timeline" : timelineName
        let formatName = "FFVideoFormat\(height)p\(frameRate.title.replacingOccurrences(of: ".", with: ""))"

        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>")
        lines.append("<!DOCTYPE fcpxml>")
        lines.append("<fcpxml version=\"1.10\">")
        lines.append("    <resources>")
        lines.append("        <format id=\"r1\" name=\"\(xmlEscape(formatName))\" frameDuration=\"\(frameDurStr)\" width=\"\(width)\" height=\"\(height)\"/>")

        for asset in orderedAssets {
            let durStr = fcpxmlTime(asset.duration, frameNum: frameNum, frameDen: frameDen)
            let formatAttr = asset.hasVideo ? " format=\"r1\"" : ""
            lines.append(
                "        <asset id=\"\(asset.id)\" name=\"\(xmlEscape(asset.name))\" start=\"0s\" duration=\"\(durStr)\" hasVideo=\"\(asset.hasVideo ? "1" : "0")\" hasAudio=\"\(asset.hasAudio ? "1" : "0")\"\(formatAttr)>"
            )
            lines.append("            <media-rep kind=\"original-media\" src=\"\(xmlEscape(asset.url.absoluteString))\"/>")
            lines.append("        </asset>")
        }

        lines.append("    </resources>")
        lines.append("    <library>")
        lines.append("        <event name=\"\(xmlEscape(cleanTitle))\">")
        lines.append("            <project name=\"\(xmlEscape(cleanTitle))\">")
        let seqDurStr = fcpxmlTime(totalDuration, frameNum: frameNum, frameDen: frameDen)
        lines.append("                <sequence format=\"r1\" duration=\"\(seqDurStr)\" tcStart=\"0s\" tcFormat=\"NDF\" audioLayout=\"stereo\" audioRate=\"48k\">")
        lines.append("                    <spine>")

        var totalMarkerCount = 0

        func emitClipElement(
            _ placed: PlacedClip,
            offsetSeconds: Double,
            lane: Int?,
            nestedChildren: [PlacedClip],
            indent: String
        ) {
            let c = placed.clip
            let pathKey = c.url.standardizedFileURL.path
            guard let asset = assetByPath[pathKey] else { return }
            let tag = c.kind == .audio ? "audio" : "asset-clip"
            let laneAttr = lane.map { " lane=\"\($0)\"" } ?? ""
            let offStr = fcpxmlTime(offsetSeconds, frameNum: frameNum, frameDen: frameDen)
            let startStr = fcpxmlTime(placed.sourceStart, frameNum: frameNum, frameDen: frameDen)
            let durStr = fcpxmlTime(placed.duration, frameNum: frameNum, frameDen: frameDen)

            var innerLines: [String] = []
            let childIndent = indent + "    "

            if c.isMutedVideo {
                innerLines.append("\(childIndent)<adjust-volume amount=\"-96dB\"/>")
            } else if abs(c.audioGainDB) > 0.05 {
                let dbStr = String(format: "%.1f", c.audioGainDB)
                innerLines.append("\(childIndent)<adjust-volume amount=\"\(dbStr)dB\"/>")
            }

            let activeMarkers = c.markers
                .filter { $0.time >= placed.sourceStart - 0.005 && $0.time <= placed.sourceStart + placed.duration + 0.005 }
                .sorted { $0.time < $1.time }

            let opening = "\(indent)<\(tag) ref=\"\(asset.id)\"\(laneAttr) offset=\"\(offStr)\" name=\"\(xmlEscape(c.name))\" start=\"\(startStr)\" duration=\"\(durStr)\""

            if innerLines.isEmpty && nestedChildren.isEmpty && activeMarkers.isEmpty {
                lines.append("\(opening)/>")
                return
            }

            lines.append("\(opening)>")
            lines.append(contentsOf: innerLines)

            for child in nestedChildren {
                let childOffset = placed.sourceStart + (child.timelineStart - placed.timelineStart)
                emitClipElement(child, offsetSeconds: childOffset, lane: child.lane, nestedChildren: [], indent: childIndent)
            }

            for m in activeMarkers {
                let mStart = fcpxmlTime(m.time, frameNum: frameNum, frameDen: frameDen)
                let noteAttr = (m.note?.isEmpty == false) ? " note=\"\(xmlEscape(m.note!))\"" : ""
                lines.append("\(childIndent)<marker start=\"\(mStart)\" duration=\"\(frameDurStr)\" value=\"\(xmlEscape(m.label))\"\(noteAttr)/>")
                totalMarkerCount += 1
            }

            lines.append("\(indent)</\(tag)>")
        }

        for (idx, item) in spineItems.enumerated() {
            let children = childrenBySpineIndex[idx] ?? []
            switch item {
            case .clip(let placed):
                emitClipElement(placed, offsetSeconds: placed.timelineStart, lane: nil, nestedChildren: children, indent: "                        ")
            case .gap(let start, let duration):
                let offStr = fcpxmlTime(start, frameNum: frameNum, frameDen: frameDen)
                let durStr = fcpxmlTime(duration, frameNum: frameNum, frameDen: frameDen)
                if children.isEmpty {
                    lines.append("                        <gap name=\"Gap\" offset=\"\(offStr)\" start=\"0s\" duration=\"\(durStr)\"/>")
                } else {
                    lines.append("                        <gap name=\"Gap\" offset=\"\(offStr)\" start=\"0s\" duration=\"\(durStr)\">")
                    for child in children {
                        let childOffset = child.timelineStart - start
                        emitClipElement(child, offsetSeconds: childOffset, lane: child.lane, nestedChildren: [], indent: "                            ")
                    }
                    lines.append("                        </gap>")
                }
            }
        }

        lines.append("                    </spine>")
        lines.append("                </sequence>")
        lines.append("            </project>")
        lines.append("        </event>")
        lines.append("    </library>")
        lines.append("</fcpxml>")
        lines.append("")

        let xmlString = lines.joined(separator: "\n")
        guard let data = xmlString.data(using: .utf8) else {
            return .failure(.init(message: "Failed to encode FCPXML as UTF-8."))
        }

        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return .failure(.init(message: "Failed to write FCPXML file: \(error.localizedDescription)"))
        }

        return .success(ExportSummary(
            outputPath: url.path,
            durationSeconds: totalDuration,
            clipCount: trimmed.count,
            assetCount: orderedAssets.count,
            markerCount: totalMarkerCount
        ))
    }

    // MARK: - Helpers

    private static func resolveRenderResolution(from clips: [PlacedClip]) async -> (Int, Int) {
        for placed in clips where placed.clip.kind == .video {
            let avAsset = AVURLAsset(url: placed.clip.url.standardizedFileURL)
            if let track = try? await avAsset.loadTracks(withMediaType: .video).first,
               let (natural, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let oriented = CGRect(origin: .zero, size: natural).applying(transform)
                let w = Int(abs(oriented.width).rounded())
                let h = Int(abs(oriented.height).rounded())
                if w > 0 && h > 0 {
                    return (w, h)
                }
            }
        }
        return (1920, 1080)
    }

    static func frameFraction(for frameRate: FrameRate) -> (num: Int, den: Int) {
        switch frameRate.title {
        case "23.976": return (1001, 24000)
        case "24": return (1, 24)
        case "25": return (1, 25)
        case "29.97": return (1001, 30000)
        case "30": return (1, 30)
        case "50": return (1, 50)
        case "59.94": return (1001, 60000)
        case "60": return (1, 60)
        default: return (1, max(1, frameRate.nominal))
        }
    }

    private static func fcpxmlFrameDuration(frameNum: Int, frameDen: Int) -> String {
        let g = gcd(frameNum, frameDen)
        let rNum = frameNum / g
        let rDen = frameDen / g
        return rDen == 1 ? "\(rNum)s" : "\(rNum)/\(rDen)s"
    }

    static func fcpxmlTime(_ seconds: Double, frameNum: Int, frameDen: Int) -> String {
        let frames = max(0, Int((seconds * Double(frameDen) / Double(frameNum)).rounded()))
        if frames == 0 { return "0s" }
        let num = frames * frameNum
        let g = gcd(num, frameDen)
        let rNum = num / g
        let rDen = frameDen / g
        return rDen == 1 ? "\(rNum)s" : "\(rNum)/\(rDen)s"
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = abs(a), y = abs(b)
        while y != 0 {
            let t = x % y
            x = y
            y = t
        }
        return max(1, x)
    }

    private static func xmlEscape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&apos;")
            default: out.append(ch)
            }
        }
        return out
    }
}
