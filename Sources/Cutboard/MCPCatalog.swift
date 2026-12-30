import Foundation

/// Built-in MCP Prompts (editing recipes) and MCP Resources (conventions + live state snapshots).
enum MCPCatalog {

    // MARK: - Prompts

    static let prompts: [[String: Any]] = [
        [
            "name": "organize_raw_takes",
            "description": "Transcribe, analyze, visually inspect, and organize raw footage on the canvas into color-coded groups with markers and notes.",
            "arguments": [
                [
                    "name": "goal",
                    "description": "Optional editorial goal or story angle to guide take selection and grouping.",
                    "required": false,
                ],
            ],
        ],
        [
            "name": "strip_silences",
            "description": "Tighten a timeline by removing dead air using audio analysis and word-level transcripts without cutting mid-word.",
            "arguments": [
                [
                    "name": "timeline_id",
                    "description": "Optional Timeline block UUID to tighten (defaults to the selected or sole timeline).",
                    "required": false,
                ],
                [
                    "name": "min_silence_seconds",
                    "description": "Minimum silence duration in seconds to strip (default: 0.45).",
                    "required": false,
                ],
            ],
        ],
        [
            "name": "assemble_aroll_broll",
            "description": "Assemble a polished multi-layer A-roll, muted B-roll, and ducked music-bed edit non-destructively with full Pre-Handoff QA.",
            "arguments": [
                [
                    "name": "target_duration_seconds",
                    "description": "Optional target edit duration in seconds.",
                    "required": false,
                ],
                [
                    "name": "brief",
                    "description": "Optional creative brief, narrative arc, or key talking points.",
                    "required": false,
                ],
            ],
        ],
        [
            "name": "rework_selection",
            "description": "Inspect the human's current selection or playhead context and perform a surgical, verified non-destructive rework.",
            "arguments": [
                [
                    "name": "instruction",
                    "description": "Optional editing instruction describing how to rework the selected region.",
                    "required": false,
                ],
            ],
        ],
        [
            "name": "pre_handoff_qa",
            "description": "Run the full Pre-Handoff QA checklist (structural validation, visual sheets, cut inspection, audio hygiene) and optional export.",
            "arguments": [
                [
                    "name": "timeline_id",
                    "description": "Optional Timeline block UUID to audit (defaults to the selected or sole timeline).",
                    "required": false,
                ],
                [
                    "name": "export_fcpxml_path",
                    "description": "Optional absolute destination path to export FCPXML v1.10 after QA passes.",
                    "required": false,
                ],
            ],
        ],
    ]

    static func getPrompt(name: String, arguments: [String: String]) -> [String: Any]? {
        switch name {
        case "organize_raw_takes":
            let goal = arguments["goal"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let goalLine = (goal?.isEmpty == false)
                ? "Editorial goal: \(goal!)\n\n"
                : ""
            let text = """
            Organize the raw footage on the Cutboard canvas for rapid editorial review.
            \(goalLine)Follow this workflow:
            1. Inspect the board with `get_state` to see all imported clips, groups, and timelines.
            2. Call `get_transcript` to identify which clips are missing transcripts.
            3. For clips needing speech or signal analysis, run `transcribe_clip` (with `word_timestamps: true`, passing `language` explicitly if known), plus `detect_scenes` and `analyze_audio` where helpful.
            4. Whenever visual evaluation is needed (framing, focus, lighting, camera movement), call `render_contact_sheet` and inspect the rendered JPEG before deciding.
            5. Wrap all board-organization mutations in `begin_transaction` / `commit_transaction` (so the human can undo the entire pass in one step):
               - Group raw footage into color-coded groups using `group_items` and `set_group_color`:
                 - `"Best Takes"` → green
                 - `"B-roll"` → blue
                 - `"Rejects"` → red
               - Attach timeline/clip markers (`add_marker`) for standout moments or flubs, and write concise summaries with `set_clip_note`.
            6. Finish with `focus_items` on the organized groups so the human immediately sees the updated board.
            """
            return promptPayload(
                description: "Organize raw footage into color-coded groups with transcripts, markers, and notes.",
                text: text
            )

        case "strip_silences":
            let timelineID = arguments["timeline_id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawMinSilence = arguments["min_silence_seconds"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let minSilence = (rawMinSilence?.isEmpty == false) ? rawMinSilence! : "0.45"
            let targetLine = (timelineID?.isEmpty == false)
                ? "Target timeline ID: `\(timelineID!)`\n"
                : "Target timeline: use the selected or sole timeline returned by `get_state`.\n"
            let text = """
            Strip dead air and long pauses (>= \(minSilence)s) from the target timeline while preserving natural speech pacing.
            \(targetLine)
            Follow this workflow:
            1. Call `get_state` to inspect all clips attached to the target timeline.
            2. Run `analyze_audio` on the A-roll clips to locate silence spans >= \(minSilence)s, and call `get_transcript` (or `transcribe_clip` with `word_timestamps: true` if missing) to get exact word boundaries.
            3. Never cut mid-word: keep ~40–80ms of natural breath padding before word starts and after word ends, and preserve intentional dramatic pauses.
            4. Apply all edits inside a single Undo transaction (`begin_transaction` / `commit_transaction` or `batch`) using non-destructive subclips via `assemble_timeline`, or `ripple_delete` (`scope: "timeline"` or `"track"`) followed by `close_gaps`.
            5. Ensure click-free cut transitions by calling `set_project_settings` with `audio_crossfade_frames: 2`.
            6. Verify the tightened edit with `validate_timeline` and visually/structurally check edit points with `inspect_cuts`. Fix any issues before finishing.
            """
            return promptPayload(
                description: "Strip silences from a timeline safely using audio + word-level transcript boundaries.",
                text: text
            )

        case "assemble_aroll_broll":
            let targetDuration = arguments["target_duration_seconds"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let brief = arguments["brief"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            var contextLines: [String] = []
            if let d = targetDuration, !d.isEmpty {
                contextLines.append("Target duration: ~\(d) seconds.")
            }
            if let b = brief, !b.isEmpty {
                contextLines.append("Creative brief: \(b)")
            }
            let contextBlock = contextLines.isEmpty ? "" : contextLines.joined(separator: "\n") + "\n\n"
            let text = """
            Assemble a polished multi-layer A-roll + B-roll + music edit non-destructively on a Cutboard timeline.
            \(contextBlock)Follow this workflow:
            1. Call `get_state` and `get_transcript` / `search_transcript` to map out the strongest story beats and clean takes.
            2. Visually inspect candidate A-roll and B-roll shots using `render_contact_sheet` and `detect_scenes` so you exclude black, blurry, shaky, or poorly framed spans.
            3. Assemble the edit non-destructively in a single Undo step via `assemble_timeline`:
               - Layer `0`: primary A-roll speech track.
               - Layer `+1`: B-roll visual overlays covering cuts or illustrating points, with `mute_audio: true`.
               - Layer `-1`: music bed with `audio_only: true`.
            4. Duck and shape the music bed with `set_clip_audio` (for example, `gain_db: -16`, `fade_in_seconds: 1.0`, `fade_out_seconds: 1.5`) and verify `audio_crossfade_frames: 2` via `set_project_settings`.
            5. Run the full Pre-Handoff QA loop:
               - Call `validate_timeline` and repair every reported issue in a single Undo transaction.
               - Call `render_timeline_sheet` to inspect the composed video visually.
               - Call `inspect_cuts` to verify every edit transition.
            6. Open the transcript view (`toggle_transcript_panel`) and frame the finished timeline with `focus_items` for human review.
            """
            return promptPayload(
                description: "Assemble a non-destructive multi-layer A-roll, B-roll, and ducked music edit with full QA.",
                text: text
            )

        case "rework_selection":
            let instruction = arguments["instruction"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let instructionLine = (instruction?.isEmpty == false)
                ? "Human instruction: \(instruction!)\n\n"
                : ""
            let text = """
            Rework the region the human is currently focused on without disturbing the rest of the timeline.
            \(instructionLine)Follow this workflow:
            1. Call `get_selection_context` first to inspect what the human selected (or where the playhead is), its same-layer neighbors, overlapping layers, markers, and surrounding transcript.
            2. If visual timing or framing matters, inspect zoomed frames using `render_contact_sheet` with `start`/`duration` or explicit `timestamps`.
            3. Perform surgical, non-destructive edits inside a single Undo transaction (`begin_transaction` / `commit_transaction` or `batch`) — keep source master clips intact.
            4. Run `validate_timeline` and `inspect_cuts` around the edited window to verify there are no gaps, overlaps, sliver clips, or mid-word cuts.
            5. Call `focus_items` on the reworked section so the human can immediately review the change.
            """
            return promptPayload(
                description: "Inspect the human's selection/playhead context and perform a surgical verified rework.",
                text: text
            )

        case "pre_handoff_qa":
            let timelineID = arguments["timeline_id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fcpxmlPath = arguments["export_fcpxml_path"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            var contextLines: [String] = []
            if let tid = timelineID, !tid.isEmpty {
                contextLines.append("Target timeline ID: `\(tid)`")
            }
            if let path = fcpxmlPath, !path.isEmpty {
                contextLines.append("After QA passes, export FCPXML v1.10 to: `\(path)`")
            }
            let contextBlock = contextLines.isEmpty ? "" : contextLines.joined(separator: "\n") + "\n\n"
            let text = """
            Run the mandatory Pre-Handoff QA pass before delivering this timeline to the human or exporting.
            \(contextBlock)Follow this workflow:
            1. Call `validate_timeline` to check for flash gaps, black gaps, sliver clips, same-layer overlaps, pre-origin clips, and mid-word speech cuts.
            2. Repair all detected issues inside a single Undo transaction (`begin_transaction` / `commit_transaction` or `batch`), then re-run `validate_timeline` until clean.
            3. Visually inspect the composed timeline output with `render_timeline_sheet` and check every edit transition with `inspect_cuts` (opening the generated JPEGs).
            4. Verify audio balance (`set_clip_audio` for gain and explicit fades) and click-free cut hygiene (`set_project_settings` with `audio_crossfade_frames: 2`).
            5. If requested, deliver the final output via `export_timeline` (MP4) and/or `export_fcpxml` (FCPXML v1.10 for DaVinci Resolve / Final Cut Pro), and save the project with `save_project`.
            """
            return promptPayload(
                description: "Run structural, visual, cut-level, and audio QA checks before handoff or export.",
                text: text
            )

        default:
            return nil
        }
    }

    private static func promptPayload(description: String, text: String) -> [String: Any] {
        [
            "description": description,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        "type": "text",
                        "text": text,
                    ],
                ],
            ],
        ]
    }

    // MARK: - Resources

    static let resources: [[String: Any]] = [
        [
            "uri": "cutboard://guide/conventions",
            "name": "Cutboard AI Editing Conventions",
            "description": "Core conventions for AI-first video editing in Cutboard: semantic layers, non-destructive subclips, transactional Undo, vision/hearing/QA loop, audio hygiene, collaboration, and FCPXML handoff.",
            "mimeType": "text/markdown",
        ],
        [
            "uri": "cutboard://state/canvas",
            "name": "Canvas State",
            "description": "Live JSON snapshot of the Cutboard canvas including timelines, clips, groups, markers, notes, and project settings.",
            "mimeType": "application/json",
        ],
        [
            "uri": "cutboard://state/selection",
            "name": "Selection Context",
            "description": "Live JSON snapshot of the human's current selection or playhead context, neighbors, overlapping layers, markers, and surrounding transcript.",
            "mimeType": "application/json",
        ],
    ]

    static func hasResource(uri: String) -> Bool {
        resources.contains { ($0["uri"] as? String) == uri }
    }

    static func readResource(uri: String) -> Result<[String: Any], MCPError> {
        switch uri {
        case "cutboard://guide/conventions":
            return .success([
                "contents": [
                    [
                        "uri": uri,
                        "mimeType": "text/markdown",
                        "text": conventionsMarkdown,
                    ],
                ],
            ])

        case "cutboard://state/canvas":
            return fetchJSONResource(uri: uri, toolName: "get_state")

        case "cutboard://state/selection":
            return fetchJSONResource(uri: uri, toolName: "get_selection_context")

        default:
            return .failure(MCPError(message: "Unknown resource URI: \(uri)"))
        }
    }

    private static func fetchJSONResource(uri: String, toolName: String) -> Result<[String: Any], MCPError> {
        let ipcPayload: [String: Any] = ["name": toolName, "arguments": [:]]
        switch MCPSocket.sendRequest(ipcPayload) {
        case .success(let resp):
            if let ok = resp["ok"] as? Bool, ok {
                let dataObj = resp["data"] ?? [:]
                let text = MCPStdioServer.prettyJSON(dataObj)
                return .success([
                    "contents": [
                        [
                            "uri": uri,
                            "mimeType": "application/json",
                            "text": text,
                        ],
                    ],
                ])
            } else {
                let errMsg = resp["error"] as? String ?? "Failed to read resource \(uri)"
                return .failure(MCPError(message: errMsg))
            }
        case .failure(let err):
            return .failure(err)
        }
    }

    private static let conventionsMarkdown = """
    # Cutboard AI Editing Conventions

    ## 1. AI-First Philosophy & Spatial Canvas
    - Cutboard is an AI-first non-linear editor built on an infinite spatial canvas: **horizontal = time**, **vertical = layers and variants**, organized around `Timeline` blocks.
    - Never compute raw pixel coordinates for timeline placement. Always use semantic timeline tools (`assemble_timeline`, `place_clip`, `ripple_delete`, `close_gaps`) and let Cutboard handle layout.

    ## 2. Semantic Layers
    - **Layer `0`**: Primary A-roll storyline (main video + speech audio).
    - **Layer `+1`, `+2`, ...**: Visual overlays above A-roll (B-roll, cutaways, graphics). Mute B-roll audio (`mute_audio: true`) unless ambient sound is intentional.
    - **Layer `-1`, `-2`, ...**: Audio-only beds beneath A-roll (music, ambience, SFX) with `audio_only: true`.

    ## 3. Non-Destructive Editing
    - Keep imported master clips intact on the canvas as source material.
    - Build edits with `create_subclip` or `assemble_timeline` (which creates trimmed subclips referencing the source media) instead of destructively mutating raw takes.

    ## 4. Transactional Undo Discipline
    - Wrap multi-step edits in `begin_transaction` / `commit_transaction` (or `batch`) so the human can undo an entire AI pass with a single `⌘Z`.
    - Call `rollback_transaction` if an intermediate check fails so you never leave half-finished edits on the canvas.

    ## 5. Vision, Hearing & Mandatory Pre-Handoff QA Loop
    - **See**: `render_contact_sheet` (for source clips/ranges), `detect_scenes` (shot boundaries).
    - **Hear**: `transcribe_clip` (with `word_timestamps: true`, passing `language` explicitly when known), `get_transcript`, `search_transcript`, `analyze_audio`.
    - **QA before handoff**:
      1. `validate_timeline` — fix flash gaps, black gaps, sliver clips, same-layer overlaps, pre-origin clips, and mid-word speech cuts.
      2. `render_timeline_sheet` — visually inspect the composed multi-layer output.
      3. `inspect_cuts` — verify every edit transition frame-by-frame.

    ## 6. Audio Gain & Cut Hygiene
    - Use `set_clip_audio` to balance speech, duck music beds (e.g., `gain_db: -16`), and add smooth explicit fades (`fade_in_seconds`, `fade_out_seconds`).
    - Keep `audio_crossfade_frames: 2` (via `set_project_settings`) so hard cuts receive subtle automatic micro-fades without clicks or pops.

    ## 7. Human-in-the-Loop Collaboration
    - Call `get_selection_context` first when the human asks to tweak "this part" or "the selected clip".
    - Communicate intent directly on the board with `add_marker`, `set_clip_note`, `set_group_color` (e.g., green = Best Takes, blue = B-roll, red = Rejects), `toggle_transcript_panel`, and `focus_items`.

    ## 8. Export & NLE Handoff
    - Render finished timelines to MP4 via `export_timeline`.
    - Hand off multi-layer timelines, audio gain adjustments, and markers to DaVinci Resolve or Final Cut Pro via `export_fcpxml` (FCPXML v1.10).
    - Persist project state with `save_project`.
    """
}
