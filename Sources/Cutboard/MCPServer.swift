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
        // sockaddr_un.sun_path на macOS — 104 байта включая нуль-терминатор.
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

    static func readLine(fd: Int32) -> Data? {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 {
                return data.isEmpty ? nil : data
            }
            if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                data.append(contentsOf: buf[0..<nl])
                return data
            }
            data.append(contentsOf: buf[0..<n])
        }
    }

    static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    static func sendRequest(_ payload: [String: Any]) -> Result<[String: Any], MCPError> {
        let sockPath = path
        guard var addr = makeAddress(sockPath) else {
            return .failure(.init(message: "Слишком длинный путь к сокету: \(sockPath)"))
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .failure(.init(message: "Не удалось создать Unix-сокет."))
        }
        defer { Darwin.close(fd) }

        var nosig: Int32 = 1
        Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            return .failure(.init(
                message: "Cutboard.app не запущен или IPC-сокет недоступен (\(sockPath)). Запустите Cutboard и повторите запрос."
            ))
        }

        guard var reqData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            return .failure(.init(message: "Не удалось сериализовать запрос."))
        }
        reqData.append(0x0A)
        guard writeAll(fd: fd, data: reqData) else {
            return .failure(.init(message: "Не удалось отправить запрос в Cutboard.app."))
        }

        guard let respData = readLine(fd: fd),
              let resp = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] else {
            return .failure(.init(message: "Пустой или некорректный ответ от Cutboard.app."))
        }
        return .success(resp)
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
            "description": "Import one or more local video or audio files onto the canvas and wait until their metadata finishes loading. 1 second = 16 world units (Timeline.secondWidth). Optionally attach them after an existing item or to the right edge of a timeline block.",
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
                    "timeline_id": ["type": "string", "description": "Optional Timeline block UUID to attach clips directly to its right edge."],
                    "after_item_id": ["type": "string", "description": "Optional existing item UUID to place clips right after on the same track."],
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
            "description": "Move one or more items by a delta (dx, dy in world units) or place a single item at an absolute (x, y) world position. 1 second = 16 world units.",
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
                    "x": ["type": "number", "description": "Absolute world X coordinate (when moving a single item or as anchor for the first item)."],
                    "y": ["type": "number", "description": "Absolute world Y coordinate (when moving a single item or as anchor for the first item)."],
                    "snap_to_grid": ["type": "boolean", "description": "Snap resulting positions to the 1-second grid (default: false)."],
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
            "description": "List available native WhisperKit CoreML models, which ones are downloaded locally, and which model is currently selected.",
            "inputSchema": ["type": "object", "properties": [:]],
        ],
        [
            "name": "download_whisper_model",
            "description": "Download a native WhisperKit CoreML model into Application Support (not bundled in the app). Users can also choose and download models in Cutboard Settings (⌘,).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "model_id": [
                        "type": "string",
                        "description": "Optional model ID from list_whisper_models (defaults to currently selected model).",
                    ],
                    "select": [
                        "type": "boolean",
                        "description": "Set as active model after downloading (default: true).",
                    ],
                ],
            ],
        ],
        [
            "name": "transcribe_clip",
            "description": "Transcribe speech with timestamps using the built-in native WhisperKit engine. Pass either a canvas clip 'id' (transcribes its trimmed range) or a local file 'path'. Supports 99+ languages with automatic language detection.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a clip on the canvas."],
                    "path": ["type": "string", "description": "Absolute path to a local video/audio file (used if 'id' is omitted)."],
                    "language": ["type": "string", "description": "Optional ISO language code (e.g. 'ru', 'en'). Omit or pass 'auto' for auto-detection."],
                    "model_id": ["type": "string", "description": "Optional Whisper model ID (defaults to selected model)."],
                    "auto_download": ["type": "boolean", "description": "Automatically download the model if missing (default: false)."],
                ],
            ],
        ],
        [
            "name": "render_contact_sheet",
            "description": "Render a native JPEG contact sheet (grid of frames with burned-in timestamps) for a canvas video clip ('id') or local video file ('path') so an AI agent can inspect visual content.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "UUID of a video clip on the canvas."],
                    "path": ["type": "string", "description": "Absolute path to a local video file (used if 'id' is omitted)."],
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
    ]
}

// MARK: - MCP stdio server (`Cutboard --mcp`)

enum MCPStdioServer {
    static let protocolVersion = "2024-11-05"

    static func run() {
        // Пишем ответы строго в stdout, любые диагностические сообщения — в stderr.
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
                    ],
                    "serverInfo": [
                        "name": "cutboard",
                        "version": "0.1.0",
                    ],
                ]
                if hasID { sendResult(id: id, result: result) }

            case "notifications/initialized", "notifications/cancelled":
                break

            case "ping":
                if hasID { sendResult(id: id, result: [:]) }

            case "tools/list":
                if hasID { sendResult(id: id, result: ["tools": MCPTools.all]) }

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

    private static func prettyJSON(_ object: Any) -> String {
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
        FileHandle.standardOutput.write(data)
    }
}

// MARK: - In-app IPC server (runs inside Cutboard.app)

final class MCPIPCServer: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (String, [String: Any]) async -> Result<[String: Any], MCPError>

    private let socketPath: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "app.cutboard.mcp.ipc", qos: .userInitiated)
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
                if !running { break }
                continue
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
        guard let line = MCPSocket.readLine(fd: fd),
              let req = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let name = req["name"] as? String else {
            send(fd: fd, ["ok": false, "error": "Некорректный IPC-запрос."])
            return
        }
        let args = req["arguments"] as? [String: Any] ?? [:]

        let sema = DispatchSemaphore(value: 0)
        var response: [String: Any] = ["ok": false, "error": "Нет ответа"]
        Task { @MainActor in
            let result = await self.handler(name, args)
            switch result {
            case .success(let data):
                response = ["ok": true, "data": data]
            case .failure(let err):
                response = ["ok": false, "error": err.message]
            }
            sema.signal()
        }
        sema.wait()
        send(fd: fd, response)
    }

    private func send(fd: Int32, _ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        data.append(0x0A)
        _ = MCPSocket.writeAll(fd: fd, data: data)
    }
}
