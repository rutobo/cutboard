import Foundation
import Darwin

// MARK: - Shared socket path & framing

enum MCPSocket {
    static var path: String {
        if let custom = ProcessInfo.processInfo.environment["CUTBOARD_MCP_SOCKET"], !custom.isEmpty {
            return custom
        }
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cutboard", isDirectory: true)
        let preferred = appSupport.appendingPathComponent("mcp.sock").path
        // sockaddr_un.sun_path on macOS is 104 bytes including the null terminator.
        if preferred.utf8.count < 103 {
            return preferred
        }
        return "/tmp/cutboard-\(getuid()).sock"
    }

    static func prepareDirectory(for socketPath: String) {
        let dir = (socketPath as NSString).deletingLastPathComponent
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir) {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        }
    }

    static func makeAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (i, byte) in utf8.enumerated() {
                raw[i] = byte
            }
        }
        return addr
    }

    enum ReadLineResult {
        case data(Data)
        case eof
        case timedOut
        case error(Int32)
    }

    static func setTimeouts(fd: Int32, readSeconds: Double?, writeSeconds: Double?) {
        if let r = readSeconds, r > 0 {
            let secs = Int(r.rounded(.down))
            let usecs = __darwin_suseconds_t(((r - Double(secs)) * 1_000_000).rounded())
            var tv = timeval(tv_sec: secs, tv_usec: usecs)
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        if let w = writeSeconds, w > 0 {
            let secs = Int(w.rounded(.down))
            let usecs = __darwin_suseconds_t(((w - Double(secs)) * 1_000_000).rounded())
            var tv = timeval(tv_sec: secs, tv_usec: usecs)
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    static func timeoutSeconds(for toolName: String, arguments: [String: Any]? = nil) -> Double {
        if toolName == "batch" {
            let ops = (arguments?["operations"] as? [[String: Any]]) ?? (arguments?["steps"] as? [[String: Any]])
            if let ops, !ops.isEmpty {
                let total = ops.reduce(0.0) { acc, op in
                    let childTool = (op["tool"] as? String) ?? ""
                    return acc + baseTimeoutSeconds(for: childTool)
                }
                return min(600, max(120, total))
            }
            return 120
        }
        return baseTimeoutSeconds(for: toolName)
    }

    private static func baseTimeoutSeconds(for toolName: String) -> Double {
        switch toolName {
        case "transcribe_clip", "download_whisper_model", "export_timeline",
             "import_fcpxml", "analyze_audio", "detect_scenes":
            return 600
        case "open_project", "import_media", "render_contact_sheet",
             "render_timeline_sheet", "inspect_cuts", "assemble_timeline", "batch":
            return 60
        default:
            return 30
        }
    }

    static func readLineDetailed(fd: Int32) -> ReadLineResult {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return .timedOut
                }
                return data.isEmpty ? .error(err) : .data(data)
            }
            if n == 0 {
                return data.isEmpty ? .eof : .data(data)
            }
            if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                data.append(contentsOf: buf[0..<nl])
                return .data(data)
            }
            data.append(contentsOf: buf[0..<n])
        }
    }

    static func readLine(fd: Int32) -> Data? {
        if case .data(let d) = readLineDetailed(fd: fd) {
            return d
        }
        return nil
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                sent += n
            }
            return true
        }
    }

    static func sendRequest(_ payload: [String: Any]) -> Result<[String: Any], MCPError> {
        let sockPath = path
        guard var addr = makeAddress(sockPath) else {
            return .failure(.init(message: "Socket path is too long: \(sockPath)"))
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(.init(message: "Failed to create Unix domain socket."))
        }
        defer { Darwin.close(fd) }

        var nosig: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        let toolName = payload["name"] as? String ?? ""
        let toolArgs = payload["arguments"] as? [String: Any]
        let toolTimeout = timeoutSeconds(for: toolName, arguments: toolArgs)
        setTimeouts(fd: fd, readSeconds: toolTimeout + 5, writeSeconds: 10)

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return .failure(.init(
                message: "Cutboard.app is not running or its IPC socket is unavailable (\(sockPath)). Launch Cutboard and try again."
            ))
        }

        guard var reqData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return .failure(.init(message: "Failed to serialize request."))
        }
        reqData.append(0x0A)
        guard writeAll(fd: fd, data: reqData) else {
            return .failure(.init(message: "Failed to send request to Cutboard.app."))
        }

        switch readLineDetailed(fd: fd) {
        case .data(let respData):
            guard let resp = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] else {
                return .failure(.init(message: "Empty or invalid response from Cutboard.app."))
            }
            return .success(resp)
        case .timedOut:
            let label = toolName.isEmpty ? "request" : "'\(toolName)'"
            return .failure(.init(
                message: "Timed out after \(Int(toolTimeout + 5))s waiting for Cutboard.app to respond to \(label)."
            ))
        case .eof, .error:
            return .failure(.init(message: "Empty or invalid response from Cutboard.app."))
        }
    }
}

struct MCPError: Error {
    let message: String
}

// MARK: - Tool schemas

enum MCPTools {
    static let all: [[String: Any]] = [
        [
            "name": "get_state",
            "description": "Get the full state of the open Cutboard canvas: project settings (fps, hide_clip_names), camera, all items (videos, audio clips, timeline blocks) with world coordinates and durations in seconds, groups, selection, playhead, and attached clips per timeline.",
            "inputSchema": [
                "type": "object",
                "properties": [:],
            ],
        ],
        [
            "name": "import_media",
            "description": "Import one or more local video or audio files onto the canvas and wait until their metadata finishes loading. 1 second = 16 world units (Timeline.secondWidth). Supports semantic placement onto a timeline layer or relative to an existing item (chaining multiple files end-to-end).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "paths": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Absolute file paths to video or audio files.",
                    ],
                    "x": ["type": "number", "description": "Optional world X coordinate for the left edge."],
                    "y": ["type": "number", "description": "Optional world Y coordinate for the vertical center."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID to place clips on."],
                    "layer": ["type": "integer", "description": "Optional semantic track layer when placing on a timeline (0 = primary, +1/+2 = above, -1/-2 = below; default: 0)."],
                    "at_seconds": ["type": "number", "description": "Optional start time in seconds from the timeline origin (defaults to appending after the last clip on the layer)."],
                    "after_item_id": ["type": "string", "description": "Optional existing item UUID to place clips immediately after on the same track."],
                    "before_item_id": ["type": "string", "description": "Optional existing item UUID to place clips immediately before on the same track."],
                    "above_item_id": ["type": "string", "description": "Optional existing item UUID to place clips flush above (B-roll / overlay)."],
                    "below_item_id": ["type": "string", "description": "Optional existing item UUID to place clips flush below (audio bed / lower track)."],
                    "gap_seconds": ["type": "number", "description": "Optional gap in seconds between chained clips or relative to after/before anchor (default: 0)."],
                    "offset_seconds": ["type": "number", "description": "Optional horizontal offset in seconds relative to above/below anchor's start (default: 0)."],
                    "quantize_to_frames": ["type": "boolean", "description": "Quantize placement offsets to the project frame rate (default: true)."],
                ],
                "required": ["paths"],
            ],
        ],
        [
            "name": "import_fcpxml",
            "description": "Import a DaVinci Resolve / Final Cut Pro FCPXML (.fcpxml or .fcpxmld) project file. Creates a Timeline block with the project name, optionally applies the sequence frame rate, places all clips at their timeline offsets with sourceStart/duration trims, and reports any missing media files.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Absolute path to the .fcpxml or .fcpxmld file."],
                    "x": ["type": "number", "description": "Optional world X coordinate for the Timeline block center."],
                    "y": ["type": "number", "description": "Optional world Y coordinate for the Timeline block center."],
                    "apply_frame_rate": ["type": "boolean", "description": "Apply the sequence frame rate to project settings (default: true)."],
                ],
                "required": ["path"],
            ],
        ],
        [
            "name": "add_timeline",
            "description": "Create a new Timeline block on the canvas. Clips placed starting at its right edge (frame.maxX) become part of this timeline for preview and export.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "title": ["type": "string", "description": "Optional title for the Timeline block."],
                    "x": ["type": "number", "description": "Optional world X coordinate for the block center."],
                    "y": ["type": "number", "description": "Optional world Y coordinate for the block center."],
                ],
            ],
        ],
        [
            "name": "rename_timeline",
            "description": "Rename an existing Timeline block.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of the Timeline block."],
                    "title": ["type": "string", "description": "New title."],
                ],
                "required": ["id", "title"],
            ],
        ],
        [
            "name": "move_items",
            "description": "Move one or more items by a delta (dx, dy in world units), to an absolute (x, y) world position, or using semantic placement relative to a timeline or another item. 1 second = 16 world units.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "UUIDs of items to move.",
                    ],
                    "dx": ["type": "number", "description": "Horizontal delta in world units."],
                    "dy": ["type": "number", "description": "Vertical delta in world units."],
                    "x": ["type": "number", "description": "Absolute world X coordinate (for the first item; other items preserve relative offsets)."],
                    "y": ["type": "number", "description": "Absolute world Y coordinate (for the first item; other items preserve relative offsets)."],
                    "snap_to_grid": ["type": "boolean", "description": "Snap resulting positions to the 1-second grid (default: false)."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID to place the first item onto (other items follow by the same delta)."],
                    "layer": ["type": "integer", "description": "Optional semantic track layer on the target timeline (0 = primary, +1/+2 = above, -1/-2 = below; default: 0)."],
                    "at_seconds": ["type": "number", "description": "Optional start time in seconds on the target timeline."],
                    "after_item_id": ["type": "string", "description": "Optional item UUID to place the first item after."],
                    "before_item_id": ["type": "string", "description": "Optional item UUID to place the first item before."],
                    "above_item_id": ["type": "string", "description": "Optional item UUID to place the first item flush above."],
                    "below_item_id": ["type": "string", "description": "Optional item UUID to place the first item flush below."],
                    "gap_seconds": ["type": "number", "description": "Optional gap in seconds for after_item_id/before_item_id (default: 0)."],
                    "offset_seconds": ["type": "number", "description": "Optional horizontal offset in seconds for above_item_id/below_item_id (default: 0)."],
                    "quantize_to_frames": ["type": "boolean", "description": "Quantize semantic placement offsets to the project frame rate (default: true)."],
                ],
                "required": ["ids"],
            ],
        ],
        [
            "name": "split_clip",
            "description": "Razor cut a video or audio clip into two pieces at a time offset within the clip (quantized to the project frame rate).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of the clip to split."],
                    "at_seconds": ["type": "number", "description": "Split point in seconds relative to the start of the clip."],
                ],
                "required": ["id", "at_seconds"],
            ],
        ],
        [
            "name": "trim_clip",
            "description": "Trim a clip's source_start and/or duration (in seconds), optionally moving its left edge (x in world units). Clamped to [0, file_duration].",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of the clip to trim."],
                    "source_start": ["type": "number", "description": "New start time within the source file, in seconds."],
                    "duration": ["type": "number", "description": "New clip duration, in seconds."],
                    "x": ["type": "number", "description": "Optional new world X coordinate for the clip's left edge."],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "delete_items",
            "description": "Delete items (clips or timeline blocks) from the canvas by UUID. Undoable.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "UUIDs of items to delete.",
                    ],
                ],
                "required": ["ids"],
            ],
        ],
        [
            "name": "select_items",
            "description": "Replace the current canvas selection with the specified item UUIDs (pass an empty array to clear selection).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "UUIDs of items to select.",
                    ],
                ],
                "required": ["ids"],
            ],
        ],
        [
            "name": "detach_audio",
            "description": "Detach the audio track of a video clip into a separate audio clip positioned directly below it.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of the video clip."],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "merge_audio",
            "description": "Merge a muted video clip and an audio clip back into a single video clip with linked audio.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "video_id": ["type": "string", "description": "UUID of the video clip (must currently have no audible track)."],
                    "audio_id": ["type": "string", "description": "UUID of the audio clip."],
                ],
                "required": ["video_id", "audio_id"],
            ],
        ],
        [
            "name": "group_items",
            "description": "Group items together on the canvas (Timeline blocks are skipped).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "UUIDs of items to group.",
                    ],
                    "name": ["type": "string", "description": "Optional group name."],
                ],
                "required": ["ids"],
            ],
        ],
        [
            "name": "ungroup_items",
            "description": "Ungroup any group that contains at least one of the specified item UUIDs or group UUIDs.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Item or group UUIDs.",
                    ],
                ],
                "required": ["ids"],
            ],
        ],
        [
            "name": "set_project_settings",
            "description": "Update project settings: frame rate and/or whether clip names are hidden.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "frame_rate": [
                        "type": "string",
                        "enum": ["23.976", "24", "25", "29.97", "30", "50", "59.94", "60"],
                        "description": "Project frame rate title.",
                    ],
                    "hide_clip_names": [
                        "type": "boolean",
                        "description": "Hide filenames under clips.",
                    ],
                    "show_subtitles": [
                        "type": "boolean",
                        "description": "Show transcribed subtitles overlay on the video viewport.",
                    ],
                    "audio_crossfade_frames": [
                        "type": "integer",
                        "description": "Automatic cut-hygiene audio crossfade duration in frames (0 disables, default: 2, range 0..12).",
                    ],
                ],
            ],
        ],
        [
            "name": "export_timeline",
            "description": "Export all clips attached to a Timeline block directly to an MP4 file (H.264/AAC) without showing a save dialog.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "output_path": ["type": "string", "description": "Absolute destination path ending in .mp4."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID (defaults to selected block or the only block)."],
                ],
                "required": ["output_path"],
            ],
        ],
        [
            "name": "undo",
            "description": "Undo the last canvas action.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
        [
            "name": "redo",
            "description": "Redo the previously undone canvas action.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
        [
            "name": "list_whisper_models",
            "description": "List available built-in speech recognition models across both engines ('whisperkit' CoreML models and 'tinyasr' fast CPU language packs with 'tinyasr:*' IDs), which ones are downloaded locally, and which engine/model is currently selected.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
        [
            "name": "download_whisper_model",
            "description": "Download a built-in speech recognition model into Application Support (not bundled in the app). Supports both WhisperKit CoreML model IDs and TinyASR pack IDs ('tinyasr:<pack>', e.g. 'tinyasr:en-ru-uk'). Users can also choose and download models in Cutboard Settings (⌘,).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "model_id": [
                        "type": "string",
                        "description": "Optional model or pack ID from list_whisper_models (WhisperKit ID or 'tinyasr:<pack>', defaults to currently selected model).",
                    ],
                    "select": [
                        "type": "boolean",
                        "description": "Set as active model (and matching engine) after downloading (default: true).",
                    ],
                ],
            ],
        ],
        [
            "name": "transcribe_clip",
            "description": "Transcribe speech with segment- and word-level timestamps using the built-in speech engine ('whisperkit' CoreML for maximum multilingual precision or 'tinyasr' INT4 Zipformer CPU for ~150x real-time speed). Pass either a canvas clip 'id' (transcribes its trimmed range) or a local file 'path'. Transcripts (including word timestamps) are cached on the clip and persisted in .cutboard project files.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a clip on the canvas."],
                    "path": ["type": "string", "description": "Absolute path to a local video/audio file (used if 'id' is omitted)."],
                    "engine": ["type": "string", "enum": ["whisperkit", "tinyasr"], "description": "Optional speech engine override ('whisperkit' or 'tinyasr'). Defaults to the engine inferred from model_id or the currently selected engine."],
                    "language": ["type": "string", "description": "Optional ISO language code (e.g. 'ru', 'en'). Omit or pass 'auto' for auto-detection."],
                    "model_id": ["type": "string", "description": "Optional model or pack ID (WhisperKit ID or 'tinyasr:<pack>', e.g. 'tinyasr:en-ru-uk'). Defaults to the selected model for the active engine."],
                    "context": ["type": "string", "description": "Optional biasing context (proper nouns, names, or technical terms) used by TinyASR to improve recognition accuracy."],
                    "auto_download": ["type": "boolean", "description": "Automatically download the model/pack if missing (default: false)."],
                    "word_timestamps": ["type": "boolean", "description": "Include per-word timestamps (default: true)."],
                ],
            ],
        ],
        [
            "name": "get_transcript",
            "description": "Read cached transcripts (with optional word-level timestamps and timeline coordinates) without re-running Whisper. Pass a clip 'id', a 'timeline_id' for an ordered timeline transcript, or omit both to get a canvas-wide transcript index.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a clip on the canvas."],
                    "timeline_id": ["type": "string", "description": "UUID of a Timeline block to read the assembled transcript across its attached clips."],
                    "include_words": ["type": "boolean", "description": "Include word-level timestamps in returned segments (default: true)."],
                    "include_trimmed": ["type": "boolean", "description": "When using clip 'id', include segments outside the clip's active trimmed range (default: false)."],
                ],
            ],
        ],
        [
            "name": "search_transcript",
            "description": "Search cached transcripts across the canvas, a single clip, or a timeline. Returns matching segments with word-level match spans and timeline coordinates when available.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Text or regular expression to search for (required, non-empty)."],
                    "id": ["type": "string", "description": "Optional UUID of a single clip to search."],
                    "timeline_id": ["type": "string", "description": "Optional UUID of a Timeline block to limit search to its attached clips."],
                    "regex": ["type": "boolean", "description": "Treat 'query' as a regular expression (default: false)."],
                    "case_sensitive": ["type": "boolean", "description": "Perform case-sensitive matching (default: false)."],
                    "include_trimmed": ["type": "boolean", "description": "Include matches outside each clip's active trimmed range (default: false)."],
                    "max_results": ["type": "integer", "description": "Maximum number of matches to return (default: 50, range: 1..500)."],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "analyze_audio",
            "description": "Analyze audio loudness, speech/silence intervals, noise floor, and optionally musical beats/peaks and loudness envelope using native AVFoundation + Accelerate (vDSP). Pass either a canvas clip 'id' (uses its linked audio track and active range, adding timeline coordinates when attached to a timeline) or a local file 'path'.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a video or audio clip on the canvas."],
                    "path": ["type": "string", "description": "Absolute path to a local video or audio file (used if 'id' is omitted)."],
                    "start": ["type": "number", "description": "Optional start time in source audio file seconds (defaults to clip's active audio start or 0)."],
                    "duration": ["type": "number", "description": "Optional duration in seconds to analyze (defaults to clip's active audio duration or full file)."],
                    "silence_threshold_db": ["type": "number", "description": "RMS threshold in dBFS below which windows are classified as silence (default: -38.0, range: -90..-3)."],
                    "min_silence_duration": ["type": "number", "description": "Minimum silent gap duration in seconds between speech intervals before splitting (default: 0.35, range: 0.05..30)."],
                    "min_speech_duration": ["type": "number", "description": "Minimum speech segment duration in seconds; shorter blips are absorbed into silence (default: 0.15, range: 0.02..30)."],
                    "window_ms": ["type": "number", "description": "Analysis window length in milliseconds (default: 50, range: 10..500)."],
                    "detect_beats": ["type": "boolean", "description": "Detect onset/beat timestamps, estimated BPM, and top loudness peaks (default: false)."],
                    "include_envelope": ["type": "boolean", "description": "Include a downsampled (<=400 points) RMS/peak dBFS loudness envelope (default: false)."],
                ],
            ],
        ],
        [
            "name": "detect_scenes",
            "description": "Detect shot boundaries (hard cuts) and visual defects (black frames, blurry segments, shaky camera segments) in a single native AVFoundation + Accelerate pass. Pass either a canvas video clip 'id' (defaults to its active trimmed range, adding timeline coordinates when attached to a timeline) or a local video file 'path'.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a video clip on the canvas."],
                    "path": ["type": "string", "description": "Absolute path to a local video file (used if 'id' is omitted)."],
                    "start": ["type": "number", "description": "Optional start time in source file seconds (defaults to clip's source_start or 0)."],
                    "duration": ["type": "number", "description": "Optional duration in seconds to analyze (defaults to clip's duration or full file)."],
                    "sample_fps": ["type": "number", "description": "Sampling rate in frames per second for analysis (default: 4.0, range: 1..15)."],
                    "threshold": ["type": "number", "description": "Cut detection sensitivity threshold in 0..1 (default: 0.35, range: 0.05..0.95; lower = more sensitive)."],
                    "min_scene_duration": ["type": "number", "description": "Minimum duration in seconds between consecutive cuts (default: 0.5, range: 0.1..30)."],
                    "detect_defects": ["type": "boolean", "description": "Also detect black frames, blurry segments, and shaky camera segments (default: true)."],
                    "black_luma_threshold": ["type": "number", "description": "Normalized mean luma threshold for black frame detection (default: 0.06, range: 0.01..0.25)."],
                    "blur_threshold": ["type": "number", "description": "Laplacian variance sharpness threshold below which frames are flagged as blurry (default: 15.0, range: 1..200)."],
                    "shake_threshold": ["type": "number", "description": "Normalized inter-frame acceleration threshold above which camera motion is flagged as shaky (default: 0.35, range: 0.05..2.0)."],
                ],
            ],
        ],
        [
            "name": "render_contact_sheet",
            "description": "Render a native JPEG contact sheet (grid of frames with burned-in timestamps) for a canvas video clip ('id') or local video file ('path'). Supports zooming into a time window ('start'/'duration') or extracting exact frames at explicit 'timestamps' for frame-accurate cut inspection.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a video clip on the canvas."],
                    "path": ["type": "string", "description": "Absolute path to a local video file (used if 'id' is omitted)."],
                    "start": ["type": "number", "description": "Start time in seconds (source-file seconds by default, or clip-relative if time_space is 'clip')."],
                    "duration": ["type": "number", "description": "Window duration in seconds to zoom into (windows <= 10s use frame-exact seeking and hundredths-second labels)."],
                    "timestamps": [
                        "type": "array",
                        "items": ["type": "number"],
                        "description": "Explicit list of timestamps in seconds (up to 24) to extract frame-accurately instead of a uniform grid.",
                    ],
                    "time_space": [
                        "type": "string",
                        "enum": ["source", "clip"],
                        "description": "Coordinate space for start/timestamps when using clip 'id': 'source' (file seconds, default) or 'clip' (offset from clip start).",
                    ],
                    "frame_count": ["type": "integer", "description": "Number of frames to sample (default: 6, max: 24)."],
                    "tile_width": ["type": "integer", "description": "Width of each frame tile in pixels (default: 320)."],
                    "columns": ["type": "integer", "description": "Number of columns in the grid (default: 3)."],
                    "output_path": ["type": "string", "description": "Optional destination JPEG path."],
                ],
            ],
        ],
        [
            "name": "zoom_to_fit",
            "description": "Adjust the Cutboard viewport camera so all items fit on screen.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
        [
            "name": "begin_transaction",
            "description": "Start a transactional undo scope. Subsequent edits are grouped into a single Undo step upon commit_transaction, or completely reverted on rollback_transaction or inactivity timeout.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Undo action name (default: 'AI Edit')."],
                    "timeout_seconds": ["type": "number", "description": "Inactivity timeout in seconds before automatic rollback (default: 120, clamped to 5..3600)."],
                ],
            ],
        ],
        [
            "name": "commit_transaction",
            "description": "Commit the active transaction, registering a single Undo step if the canvas changed.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Optional override for the Undo action name."],
                ],
            ],
        ],
        [
            "name": "rollback_transaction",
            "description": "Roll back the active transaction and restore the canvas to its state before begin_transaction.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
        [
            "name": "batch",
            "description": "Execute multiple MCP tool calls sequentially inside a single Undo step. Atomic by default (rolls back all changes if any operation fails).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "operations": [
                        "type": "array",
                        "description": "Ordered list of tool calls to execute.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "tool": ["type": "string", "description": "MCP tool name to invoke."],
                                "arguments": ["type": "object", "description": "Arguments dictionary for the tool."],
                            ],
                            "required": ["tool"],
                        ],
                    ],
                    "name": ["type": "string", "description": "Undo action name for the batch (default: 'AI Edit')."],
                    "atomic": ["type": "boolean", "description": "If true (default), roll back all changes if any step fails."],
                ],
                "required": ["operations"],
            ],
        ],
        [
            "name": "save_project",
            "description": "Save the current Cutboard project headlessly to a .cutboard file (creating parent directories if needed).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Optional destination path (.cutboard is appended if no extension). Defaults to the current project path."],
                ],
            ],
        ],
        [
            "name": "open_project",
            "description": "Load a saved .cutboard project file headlessly, restoring items, groups, camera, and settings.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": "Absolute path to the .cutboard file."],
                ],
                "required": ["path"],
            ],
        ],
        [
            "name": "create_subclip",
            "description": "Create a non-destructive subclip from an existing canvas clip ('source_id') or a local media file ('path') using a source time range, without modifying the source clip. Supports semantic placement onto any timeline layer or relative to another item.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "source_id": ["type": "string", "description": "UUID of an existing ready clip on the canvas."],
                    "path": ["type": "string", "description": "Absolute path to a local video or audio file (used if 'source_id' is omitted)."],
                    "start": ["type": "number", "description": "Start time in source-file seconds."],
                    "end": ["type": "number", "description": "End time in source-file seconds."],
                    "duration": ["type": "number", "description": "Subclip duration in seconds (used if 'end' is omitted)."],
                    "audio_only": ["type": "boolean", "description": "Create an audio-only subclip (default: false)."],
                    "mute_audio": ["type": "boolean", "description": "Create a muted video subclip with no audio (default: false)."],
                    "quantize_to_frames": ["type": "boolean", "description": "Quantize start, duration, and placement offsets to the project frame rate (default: true)."],
                    "x": ["type": "number", "description": "Optional world X coordinate for the left edge."],
                    "y": ["type": "number", "description": "Optional world Y coordinate for the top edge."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID to place the subclip on."],
                    "layer": ["type": "integer", "description": "Optional semantic track layer on the timeline (0 = primary, +1/+2 = above, -1/-2 = below; default: 0)."],
                    "at_seconds": ["type": "number", "description": "Optional start time in seconds on the timeline (defaults to appending on the layer)."],
                    "after_item_id": ["type": "string", "description": "Optional existing item UUID to place the subclip immediately after."],
                    "before_item_id": ["type": "string", "description": "Optional existing item UUID to place the subclip immediately before."],
                    "above_item_id": ["type": "string", "description": "Optional existing item UUID to place the subclip flush above."],
                    "below_item_id": ["type": "string", "description": "Optional existing item UUID to place the subclip flush below."],
                    "gap_seconds": ["type": "number", "description": "Optional gap in seconds for after_item_id/before_item_id (default: 0)."],
                    "offset_seconds": ["type": "number", "description": "Optional horizontal offset in seconds for above_item_id/below_item_id (default: 0)."],
                ],
            ],
        ],
        [
            "name": "place_clip",
            "description": "Place an existing ready clip using semantic coordinates: onto a timeline layer (at a specific time or appended), flush after/before/above/below another item, or at explicit world coordinates.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of the ready clip to place."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID to place the clip on."],
                    "layer": ["type": "integer", "description": "Semantic track layer on the timeline (0 = primary, +1/+2 = above, -1/-2 = below; default: 0)."],
                    "at_seconds": ["type": "number", "description": "Optional start time in seconds on the timeline (defaults to appending on the layer)."],
                    "after_item_id": ["type": "string", "description": "Optional item UUID to place this clip immediately after."],
                    "before_item_id": ["type": "string", "description": "Optional item UUID to place this clip immediately before."],
                    "above_item_id": ["type": "string", "description": "Optional item UUID to place this clip flush above."],
                    "below_item_id": ["type": "string", "description": "Optional item UUID to place this clip flush below."],
                    "gap_seconds": ["type": "number", "description": "Optional gap in seconds for after_item_id/before_item_id (default: 0)."],
                    "offset_seconds": ["type": "number", "description": "Optional horizontal offset in seconds for above_item_id/below_item_id (default: 0)."],
                    "x": ["type": "number", "description": "Optional explicit world X coordinate."],
                    "y": ["type": "number", "description": "Optional explicit world Y coordinate."],
                    "quantize_to_frames": ["type": "boolean", "description": "Quantize placement offsets to the project frame rate (default: true)."],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "assemble_timeline",
            "description": "Declaratively assemble a multi-layer timeline from an ordered list of source segments in a single atomic Undo step. Can create a new timeline, replace all clips on an existing timeline, or append segments to an existing timeline with 0.0pt flush layer alignment and frame-accurate durations.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "timeline_id": ["type": "string", "description": "Existing Timeline block UUID (required for 'replace' and 'append' modes; omit for 'create')."],
                    "title": ["type": "string", "description": "Optional title for the created or updated Timeline block."],
                    "mode": [
                        "type": "string",
                        "enum": ["create", "replace", "append"],
                        "description": "Assembly mode: 'create' (default when timeline_id omitted), 'replace' (default when timeline_id provided), or 'append'.",
                    ],
                    "x": ["type": "number", "description": "Optional world X coordinate for a newly created Timeline block."],
                    "y": ["type": "number", "description": "Optional world Y coordinate for a newly created Timeline block."],
                    "quantize_to_frames": ["type": "boolean", "description": "Quantize segment starts, durations, and positions to the project frame rate (default: true)."],
                    "segments": [
                        "type": "array",
                        "description": "Ordered non-empty array of segments to assemble.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "source_id": ["type": "string", "description": "UUID of an existing ready clip on the canvas."],
                                "path": ["type": "string", "description": "Absolute path to a local video or audio file."],
                                "start": ["type": "number", "description": "Start time in source-file seconds."],
                                "end": ["type": "number", "description": "End time in source-file seconds."],
                                "duration": ["type": "number", "description": "Segment duration in seconds (used if 'end' is omitted)."],
                                "layer": ["type": "integer", "description": "Semantic track layer (0 = primary, +1/+2 = above, -1/-2 = below; default: 0)."],
                                "at_seconds": ["type": "number", "description": "Optional explicit timeline start time in seconds (defaults to appending on the layer)."],
                                "gap_seconds": ["type": "number", "description": "Optional gap in seconds before this segment when appending on the layer (default: 0)."],
                                "audio_only": ["type": "boolean", "description": "Use only the audio track (default: false)."],
                                "mute_audio": ["type": "boolean", "description": "Mute the clip's audio track (default: false)."],
                            ],
                        ],
                    ],
                ],
                "required": ["segments"],
            ],
        ],
        [
            "name": "ripple_delete",
            "description": "Delete clips or a timeline time range and automatically ripple-shift downstream clips left to close the removed time, preserving sync across layers. Supports clip-ID mode ('ids') and timeline time-range mode ('start_seconds' + 'end_seconds').",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Clip UUIDs to ripple-delete (mutually exclusive with start_seconds/end_seconds).",
                    ],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID for time-range mode (defaults to selected or sole timeline)."],
                    "start_seconds": ["type": "number", "description": "Start of timeline range to cut and ripple-delete, in seconds (mutually exclusive with 'ids')."],
                    "end_seconds": ["type": "number", "description": "End of timeline range to cut and ripple-delete, in seconds (mutually exclusive with 'ids')."],
                    "scope": [
                        "type": "string",
                        "enum": ["timeline", "track"],
                        "description": "Shift all layers on the timeline ('timeline') or only the affected track/layer ('track').",
                    ],
                    "layer": ["type": "integer", "description": "Required in time-range mode when scope is 'track'."],
                    "split_overlapping_layers": ["type": "boolean", "description": "In clip-ID mode with timeline scope, also split and remove overlapping spans on other layers (default: false)."],
                    "quantize_to_frames": ["type": "boolean", "description": "Quantize range boundaries and auto-split points to the project frame rate (default: true)."],
                ],
            ],
        ],
        [
            "name": "close_gaps",
            "description": "Close horizontal gaps on a timeline. In whole-timeline mode (layer omitted), removes only full-timeline gaps where no layer has content so multi-layer sync is preserved. In single-layer mode ('layer' set), compacts clips on that layer left-to-right.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID (defaults to selected or sole timeline)."],
                    "layer": ["type": "integer", "description": "Optional specific layer to compact (omit for sync-preserving whole-timeline gap closing)."],
                    "min_gap_seconds": ["type": "number", "description": "Only close gaps at least this wide in seconds (default: 0)."],
                    "close_leading_gap": ["type": "boolean", "description": "Also close any gap between the timeline start (0s) and the first clip (default: true)."],
                    "quantize_to_frames": ["type": "boolean", "description": "Quantize min_gap_seconds to the project frame rate (default: true)."],
                ],
            ],
        ],
        [
            "name": "validate_timeline",
            "description": "Run fast structural and editorial QA diagnostics on a timeline: detects pre-origin clip heads, ultra-short sliver clips, same-layer overlaps, flash gaps, composed black video gaps, and mid-word speech cuts.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID (defaults to selected or sole timeline)."],
                    "flash_gap_max_seconds": ["type": "number", "description": "Maximum gap duration in seconds flagged as a flash gap or severe black gap (default: 0.15, range 0.01..2.0)."],
                    "min_clip_duration_seconds": ["type": "number", "description": "Minimum clip duration in seconds before flagging a sliver clip (default: 0.3, range 0.01..5.0)."],
                    "mid_word_margin_seconds": ["type": "number", "description": "Minimum margin inside a spoken word in seconds to flag a mid-word cut (default: 0.025, range 0.005..0.2)."],
                ],
            ],
        ],
        [
            "name": "render_timeline_sheet",
            "description": "Render a composed contact-sheet JPEG of the assembled timeline (reflecting multi-layer compositing and black gaps) with burned-in timestamps and optional layer/GAP badges. Open the returned output_path with an image viewer to visually review the edit.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID (defaults to selected or sole timeline)."],
                    "start": ["type": "number", "description": "Start time on the timeline in seconds (default: 0). Ignored when 'timestamps' is set."],
                    "duration": ["type": "number", "description": "Span duration in seconds to sample (default: remainder of timeline). Ignored when 'timestamps' is set."],
                    "timestamps": [
                        "type": "array",
                        "items": ["type": "number"],
                        "description": "Optional explicit timeline timestamps in seconds (up to 24) to sample with exact frame seeking.",
                    ],
                    "frame_count": ["type": "integer", "description": "Number of evenly spaced frames to sample when 'timestamps' is omitted (default: 12, max: 24)."],
                    "tile_width": ["type": "integer", "description": "Width of each tile in pixels (default: 320, range 120..640)."],
                    "columns": ["type": "integer", "description": "Number of columns in the grid (default: 4)."],
                    "show_layer_badges": ["type": "boolean", "description": "Draw top-right layer/GAP pills on each tile (default: true)."],
                    "output_path": ["type": "string", "description": "Optional destination path for the JPEG (defaults to ~/Library/Application Support/Cutboard/Previews/)."],
                ],
            ],
        ],
        [
            "name": "inspect_cuts",
            "description": "Render a side-by-side [OUT | IN] cut-point inspection JPEG showing the exact last frame before and first frame after every visible transition on the composed timeline (including transitions to/from black gaps).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID (defaults to selected or sole timeline)."],
                    "start": ["type": "number", "description": "Optional start time in seconds to filter cuts."],
                    "duration": ["type": "number", "description": "Optional span in seconds starting at 'start' (or 0) to filter cuts."],
                    "offset": ["type": "integer", "description": "0-based pagination offset into the filtered cuts list (default: 0)."],
                    "max_cuts": ["type": "integer", "description": "Maximum number of cut pairs to render per call (default: 12, max: 24)."],
                    "tile_width": ["type": "integer", "description": "Width of each OUT or IN half-tile in pixels (default: 280, range 120..640)."],
                    "pairs_per_row": ["type": "integer", "description": "Number of [OUT | IN] pairs per row (default: 2, range 1..3)."],
                    "output_path": ["type": "string", "description": "Optional destination path for the JPEG (defaults to ~/Library/Application Support/Cutboard/Previews/)."],
                ],
            ],
        ],
        [
            "name": "add_marker",
            "description": "Attach a named, color-coded marker to a clip (anchored in source-file seconds so it stays synced across splits and trims) and display it visually on the canvas.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Clip UUID."],
                    "time": ["type": "number", "description": "Timestamp in seconds (interpreted according to 'time_space')."],
                    "time_space": ["type": "string", "enum": ["source", "clip"], "description": "Time coordinate space: 'source' (default, seconds from source file start) or 'clip' (seconds from clip's trimmed start)."],
                    "label": ["type": "string", "description": "Short marker label shown on the canvas pill."],
                    "note": ["type": "string", "description": "Optional longer note for the marker."],
                    "color": ["type": "string", "enum": ["gray", "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"], "description": "Marker palette color (default: 'yellow')."],
                ],
                "required": ["id", "time", "label"],
            ],
        ],
        [
            "name": "remove_marker",
            "description": "Remove a specific marker by 'marker_id', or clear all markers on a clip with 'id' + 'clear_all: true'.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "marker_id": ["type": "string", "description": "UUID of the marker to remove."],
                    "id": ["type": "string", "description": "Optional clip UUID to scope removal (required when 'clear_all' is true)."],
                    "clear_all": ["type": "boolean", "description": "If true, remove all markers from clip 'id' (default: false)."],
                ],
            ],
        ],
        [
            "name": "list_markers",
            "description": "List markers across a specific clip, a timeline, or the entire canvas, ordered chronologically.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Optional clip UUID (mutually exclusive with 'timeline_id')."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID (mutually exclusive with 'id')."],
                    "color": ["type": "string", "enum": ["gray", "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"], "description": "Optional palette color filter."],
                    "include_trimmed": ["type": "boolean", "description": "Include markers outside the clip's active trimmed range (default: false)."],
                ],
            ],
        ],
        [
            "name": "set_clip_note",
            "description": "Set or clear a free-form editorial note on a clip (rendered as a compact badge on the canvas).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Clip UUID."],
                    "note": ["type": "string", "description": "Note text. Pass an empty string or omit/null to clear the note."],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "set_group_color",
            "description": "Update a group's color, name, and/or editorial note on the canvas.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Group UUID."],
                    "color": ["type": "string", "enum": ["gray", "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"], "description": "Optional palette color name."],
                    "color_index": ["type": "integer", "description": "Optional palette index (0..8)."],
                    "name": ["type": "string", "description": "Optional new group name."],
                    "note": ["type": "string", "description": "Optional group note shown in the group header (empty string clears the note; omit to leave unchanged)."],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "focus_items",
            "description": "Smoothly pan and zoom the canvas camera to frame specific items, a timeline (with its attached clips), a group, or the current selection.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Optional array of clip or Timeline UUIDs to frame.",
                    ],
                    "group_id": ["type": "string", "description": "Optional group UUID whose members should be framed."],
                    "include_attached": ["type": "boolean", "description": "When a Timeline UUID is in 'ids', also include its attached clips (default: true)."],
                    "padding": ["type": "number", "description": "Screen-point padding around the framed bounds (default: 100, range 20..400)."],
                    "max_scale": ["type": "number", "description": "Maximum zoom scale when framing (default: 2.0, range 0.1..8.0)."],
                    "animate": ["type": "boolean", "description": "Smoothly animate the camera transition (default: true)."],
                ],
            ],
        ],
        [
            "name": "get_selection_context",
            "description": "Inspect the human's current focus on the canvas: selected items (with active transcripts and markers), selected groups, playhead position and nearby markers, active timeline, same-layer and cross-layer neighboring clips, and surrounding transcript.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "neighbor_count": ["type": "integer", "description": "Number of preceding and following clips on the same layer to include per anchor clip (default: 1, range 0..5)."],
                    "include_words": ["type": "boolean", "description": "Include word-level timestamps in transcript segments (default: true)."],
                ],
            ],
        ],
        [
            "name": "toggle_transcript_panel",
            "description": "Show, hide, or toggle the floating Timeline Transcript panel, optionally selecting a specific Timeline block.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "visible": ["type": "boolean", "description": "Set to true to show or false to hide the panel. Omit to toggle current visibility."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID to display in the transcript panel when shown."],
                ],
            ],
        ],
        [
            "name": "set_clip_audio",
            "description": "Adjust per-clip audio gain (in dB) and explicit audio fade-in/fade-out durations for one or more clips. Applied in both live playback and MP4 export.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a single clip to update."],
                    "ids": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Array of clip UUIDs to update together.",
                    ],
                    "gain_db": [
                        "type": "number",
                        "description": "Clip audio gain in decibels (0 = unity, clamped -60..24; <= -60 mutes).",
                    ],
                    "fade_in_seconds": [
                        "type": ["number", "null"],
                        "description": "Explicit fade-in duration in seconds (0..10). Pass null or a negative value to reset to automatic cut-hygiene micro-fade.",
                    ],
                    "fade_out_seconds": [
                        "type": ["number", "null"],
                        "description": "Explicit fade-out duration in seconds (0..10). Pass null or a negative value to reset to automatic cut-hygiene micro-fade.",
                    ],
                ],
            ],
        ],
        [
            "name": "export_fcpxml",
            "description": "Export a Timeline block and its attached clips, multi-layer lanes, audio gain adjustments, and markers to FCPXML v1.10 (compatible with DaVinci Resolve, Final Cut Pro, and Cutboard's FCPXML importer).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "output_path": ["type": "string", "description": "Absolute destination path ('.fcpxml' is appended automatically if omitted)."],
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID (defaults to selected block or the only block)."],
                ],
                "required": ["output_path"],
            ],
        ],
    ]
}

// MARK: - MCP stdio server (`Cutboard --mcp`)

enum MCPStdioServer {
    static let protocolVersion = "2024-11-05"

    static func run() {
        Darwin.signal(SIGPIPE, SIG_IGN)
        // Write responses strictly to stdout; any diagnostic output goes to stderr.
        while let line = Swift.readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let msg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                continue
            }

            let method = msg["method"] as? String ?? ""
            let hasID = msg["id"] != nil && !(msg["id"] is NSNull)
            let id: Any = msg["id"] ?? NSNull()
            let params = msg["params"] as? [String: Any] ?? [:]

            switch method {
            case "initialize":
                let clientVersion = params["protocolVersion"] as? String
                let result: [String: Any] = [
                    "protocolVersion": clientVersion ?? protocolVersion,
                    "capabilities": [
                        "tools": ["listChanged": false],
                        "prompts": ["listChanged": false],
                        "resources": ["subscribe": false, "listChanged": false],
                    ],
                    "serverInfo": [
                        "name": "cutboard",
                        "version": "1.0.0",
                    ],
                ]
                if hasID { sendResult(id: id, result: result) }

            case "notifications/initialized", "notifications/cancelled":
                break

            case "ping":
                if hasID { sendResult(id: id, result: [:]) }

            case "tools/list":
                if hasID { sendResult(id: id, result: ["tools": MCPTools.all]) }

            case "prompts/list":
                if hasID { sendResult(id: id, result: ["prompts": MCPCatalog.prompts]) }

            case "prompts/get":
                guard hasID else { break }
                let promptName = params["name"] as? String ?? ""
                let rawArgs = params["arguments"] as? [String: Any] ?? [:]
                var stringArgs: [String: String] = [:]
                for (key, value) in rawArgs {
                    if let str = value as? String {
                        stringArgs[key] = str
                    } else if !(value is NSNull) {
                        stringArgs[key] = String(describing: value)
                    }
                }
                if let promptResult = MCPCatalog.getPrompt(name: promptName, arguments: stringArgs) {
                    sendResult(id: id, result: promptResult)
                } else {
                    sendError(id: id, code: -32602, message: "Unknown prompt: \(promptName)")
                }

            case "resources/list":
                if hasID { sendResult(id: id, result: ["resources": MCPCatalog.resources]) }

            case "resources/read":
                guard hasID else { break }
                let uri = params["uri"] as? String ?? ""
                guard MCPCatalog.hasResource(uri: uri) else {
                    sendError(id: id, code: -32602, message: "Unknown resource: \(uri)")
                    break
                }
                switch MCPCatalog.readResource(uri: uri) {
                case .success(let resourceResult):
                    sendResult(id: id, result: resourceResult)
                case .failure(let err):
                    sendError(id: id, code: -32000, message: err.message)
                }

            case "tools/call":
                guard hasID else { break }
                let toolName = params["name"] as? String ?? ""
                let arguments = params["arguments"] as? [String: Any] ?? [:]
                let ipcPayload: [String: Any] = ["name": toolName, "arguments": arguments]
                switch MCPSocket.sendRequest(ipcPayload) {
                case .success(let resp):
                    if let ok = resp["ok"] as? Bool, ok {
                        let dataObj = resp["data"] ?? [:]
                        let text = prettyJSON(dataObj)
                        sendResult(id: id, result: [
                            "content": [["type": "text", "text": text]],
                            "isError": false,
                        ])
                    } else {
                        let errMsg = resp["error"] as? String ?? "Unknown error"
                        sendResult(id: id, result: [
                            "content": [["type": "text", "text": errMsg]],
                            "isError": true,
                        ])
                    }
                case .failure(let err):
                    sendResult(id: id, result: [
                        "content": [["type": "text", "text": err.message]],
                        "isError": true,
                    ])
                }

            default:
                if hasID {
                    sendError(id: id, code: -32601, message: "Method not found: \(method)")
                }
            }
        }
    }

    static func prettyJSON(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else {
            return String(describing: object)
        }
        return str
    }

    private static func sendResult(id: Any, result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private static func sendError(id: Any, code: Int, message: String) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private static func send(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        data.append(0x0A)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }
}

// MARK: - In-app IPC server (runs inside Cutboard.app)

final class MCPIPCServer: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (String, [String: Any]) async -> Result<[String: Any], MCPError>

    private final class ResponseBox: @unchecked Sendable {
        private let lock = NSLock()
        private var timedOut = false
        private var response: [String: Any]?

        func setIfNotTimedOut(_ value: [String: Any]) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !timedOut else { return false }
            response = value
            return true
        }

        func markTimedOutAndTake() -> [String: Any]? {
            lock.lock()
            defer { lock.unlock() }
            timedOut = true
            return response
        }

        func take() -> [String: Any]? {
            lock.lock()
            defer { lock.unlock() }
            return response
        }
    }

    private let socketPath: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "app.cutboard.mcp.ipc", qos: .userInitiated)
    private let stateLock = NSLock()
    private var inFlight: [UUID: (name: String, startedAt: Date)] = [:]
    private static let logQueue = DispatchQueue(label: "app.cutboard.mcp.ipc.log", qos: .utility)
    private static let maxLogBytes: UInt64 = 1_048_576
    private var serverFD: Int32 = -1
    private var running = false

    init(socketPath: String = MCPSocket.path, handler: @escaping Handler) {
        self.socketPath = socketPath
        self.handler = handler
    }

    func start() {
        guard !running else { return }
        MCPSocket.prepareDirectory(for: socketPath)
        Darwin.unlink(socketPath)

        guard var addr = MCPSocket.makeAddress(socketPath) else {
            fputs("Cutboard MCP: invalid socket path \(socketPath)\n", stderr)
            return
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            fputs("Cutboard MCP: failed to create socket\n", stderr)
            return
        }

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            fputs("Cutboard MCP: failed to bind \(socketPath): errno=\(errno)\n", stderr)
            Darwin.close(fd)
            return
        }
        Darwin.chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 8) == 0 else {
            fputs("Cutboard MCP: failed to listen: errno=\(errno)\n", stderr)
            Darwin.close(fd)
            Darwin.unlink(socketPath)
            return
        }

        serverFD = fd
        running = true
        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        guard running else { return }
        running = false
        if serverFD >= 0 {
            Darwin.shutdown(serverFD, SHUT_RDWR)
            Darwin.close(serverFD)
            serverFD = -1
        }
        Darwin.unlink(socketPath)
    }

    private func acceptLoop() {
        while running {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            if clientFD < 0 {
                let err = errno
                if !running { break }
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                logIPC("acceptLoop stopping on errno=\(err)", emitStderr: true)
                break
            }
            var nosig: Int32 = 1
            Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(clientFD)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }
        MCPSocket.setTimeouts(fd: fd, readSeconds: 10, writeSeconds: 10)
        guard let line = MCPSocket.readLine(fd: fd),
              let req = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let name = req["name"] as? String else {
            send(fd: fd, ["ok": false, "error": "Invalid IPC request."])
            return
        }
        let args = req["arguments"] as? [String: Any] ?? [:]
        let toolTimeout = MCPSocket.timeoutSeconds(for: name, arguments: args)

        let callID = UUID()
        let startedAt = Date()
        stateLock.lock()
        inFlight[callID] = (name: name, startedAt: startedAt)
        stateLock.unlock()

        let sema = DispatchSemaphore(value: 0)
        let box = ResponseBox()
        let task = Task { @MainActor in
            let result = await self.handler(name, args)
            let payload: [String: Any]
            switch result {
            case .success(let data):
                payload = ["ok": true, "data": data]
            case .failure(let err):
                payload = ["ok": false, "error": err.message]
            }

            self.removeInFlight(callID)

            let elapsed = Date().timeIntervalSince(startedAt)
            if box.setIfNotTimedOut(payload) {
                if elapsed > 5.0 {
                    self.logIPC("Slow tool '\(name)' finished in \(String(format: "%.2f", elapsed))s", emitStderr: true)
                }
                sema.signal()
            } else {
                self.logIPC("Late completion for timed-out tool '\(name)' after \(String(format: "%.2f", elapsed))s", emitStderr: true)
            }
        }

        if sema.wait(timeout: .now() + toolTimeout) == .timedOut {
            if let completed = box.markTimedOutAndTake() {
                send(fd: fd, completed)
                return
            }
            task.cancel()
            let elapsed = Date().timeIntervalSince(startedAt)
            let summary = inFlightSummary()
            logIPC(
                "Timed out after \(String(format: "%.2f", elapsed))s waiting for '\(name)' (limit \(Int(toolTimeout))s; in-flight: \(summary))",
                emitStderr: true
            )
            send(fd: fd, [
                "ok": false,
                "error": "Timed out after \(Int(toolTimeout))s waiting for '\(name)' on Cutboard main thread (in-flight: \(summary)).",
            ])
            return
        }

        let response = box.take() ?? ["ok": false, "error": "No response"]
        send(fd: fd, response)
    }

    private func removeInFlight(_ callID: UUID) {
        stateLock.lock()
        inFlight.removeValue(forKey: callID)
        stateLock.unlock()
    }

    private func inFlightSummary() -> String {
        let now = Date()
        stateLock.lock()
        let entries = inFlight.values.sorted { $0.startedAt < $1.startedAt }
        stateLock.unlock()
        guard !entries.isEmpty else { return "none" }
        return entries.map { entry in
            let age = max(0, now.timeIntervalSince(entry.startedAt))
            return "\(entry.name) (\(String(format: "%.1f", age))s)"
        }.joined(separator: ", ")
    }

    private func logIPC(_ message: String, emitStderr: Bool = false) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] Cutboard MCP IPC: \(message)\n"
        if emitStderr {
            fputs(line, stderr)
        }
        Self.logQueue.async {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Cutboard", isDirectory: true)
            let logURL = dir.appendingPathComponent("mcp-ipc.log")
            let fm = FileManager.default
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
               let size = attrs[.size] as? UInt64,
               size > Self.maxLogBytes {
                try? fm.removeItem(at: logURL)
            }
            guard let data = line.data(using: .utf8) else { return }
            if fm.fileExists(atPath: logURL.path),
               let fh = try? FileHandle(forWritingTo: logURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            } else {
                try? data.write(to: logURL, options: .atomic)
            }
        }
    }

    private func send(fd: Int32, _ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        data.append(0x0A)
        _ = MCPSocket.writeAll(fd: fd, data: data)
    }
}
