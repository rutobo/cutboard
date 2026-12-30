---
name: cutboard-editor
description: Edit videos in Cutboard via MCP — infinite spatial canvas, semantic layers, vision and speech inspection, non-destructive transactional editing, mandatory Pre-Handoff QA, human collaboration, and MP4/FCPXML delivery.
---

# Cutboard Editor Skill

Use this skill whenever you edit, organize, audit, or export video projects in **Cutboard** through its MCP server.

## 1. Core Mental Model

- **Infinite spatial canvas:** time runs horizontally; layers and alternate takes stack vertically around `Timeline` blocks.
- **Never do pixel coordinate math** for timeline placement. Use semantic placement tools (`assemble_timeline`, `place_clip`, `ripple_delete`, `close_gaps`) and let Cutboard compute canvas geometry.
- **Semantic layers:**
  - `0` — Primary A-roll storyline (main video + speech audio).
  - `+1`, `+2`, ... — Visual overlays above A-roll (B-roll, cutaways, graphics). Set `mute_audio: true` on B-roll unless natural sound is intentional.
  - `-1`, `-2`, ... — Audio-only tracks beneath A-roll (music beds, ambience, SFX) with `audio_only: true`.

## 2. How to See and Hear Video

Never edit blind. Inspect frames and speech before choosing cut points:

- **See frames:** call `render_contact_sheet` (pass a clip `id` or local `path`; supports `frame_count` up to 24, `tile_width`, `columns`, `start`/`duration`, or explicit `timestamps`). Open the returned JPEG (`output_path`) with an image-reading tool to judge framing, focus, lighting, and motion.
- **Detect visual cuts:** call `detect_scenes` to find shot boundaries and avoid black, blurry, or shaky transitions.
- **Hear speech:** call `transcribe_clip` (set `word_timestamps: true`, and pass `language` explicitly when known — e.g. `"ru"` or `"en"` — to prevent auto-detect misfires on quiet openings). Choose `engine: "tinyasr"` for fast (~150× RT) bulk indexing of clean speech (optionally passing `context` with proper nouns or jargon to bias recognition) or `engine: "whisperkit"` for noisy footage and surgical word-boundary cuts. Query existing transcripts with `get_transcript` and `search_transcript`.
- **Analyze audio levels & silences:** call `analyze_audio` to locate silence spans and speech energy without cutting mid-word (leave ~40–80ms breath padding around words).

## 3. Non-Destructive Editing & Transactional Undo Discipline

- **Preserve raw footage:** keep imported master clips intact on the canvas. Build edits using `create_subclip` or `assemble_timeline` rather than destructively modifying raw takes.
- **Timeline assembly & refinement:**
  - `assemble_timeline` — build or rebuild a multi-layer timeline cleanly in one call.
  - `place_clip` — position a clip on a specific timeline, time offset, and semantic layer.
  - `ripple_delete` — remove a clip or range while closing space (`scope: "timeline"` or `"track"`).
  - `close_gaps` — eliminate unintended gaps on a track or timeline.
- **Single-step Undo:** wrap every multi-step edit pass in `begin_transaction` / `commit_transaction` (or `batch`) so the human can undo your entire pass with one `⌘Z`. Use `rollback_transaction` if an intermediate step fails.

## 4. Mandatory Pre-Handoff QA Loop

Before handing any edited timeline to the human or exporting, run all three checks:

1. **`validate_timeline`** — detect flash gaps, black gaps, sliver clips, same-layer overlaps, pre-origin clips, and mid-word speech cuts. Fix all reported issues inside a single Undo transaction and re-validate until clean.
2. **`render_timeline_sheet`** — render and visually inspect the composed multi-layer timeline output.
3. **`inspect_cuts`** — render and inspect every edit transition (before/after frames) to verify pacing, continuity, and clean visual transitions.

## 5. Human-in-the-Loop Collaboration

- **Start from user intent:** when the human says "fix this part" or "tighten the selected clip", call `get_selection_context` first to inspect the selected items or playhead position, same-layer neighbors, overlapping layers, markers, and surrounding transcript.
- **Leave clear visual breadcrumbs on the canvas:**
  - `add_marker` — flag key beats, sync points, or review questions.
  - `set_clip_note` — attach concise editorial notes to clips.
  - `set_group_color` — color-code raw-footage groups (e.g., `"Best Takes"` green, `"B-roll"` blue, `"Rejects"` red).
  - `toggle_transcript_panel` — open the transcript view when reviewing dialogue edits.
  - `focus_items` — pan/zoom the viewport to the finished timeline or reworked region so the human immediately sees your work.

## 6. Audio Cut Hygiene & Final Delivery

- **Mix & duck audio:** use `set_clip_audio` to adjust `gain_db` (e.g., `-16` dB for a music bed under dialogue) and set explicit `fade_in_seconds` / `fade_out_seconds` (e.g., `1.0` / `1.5` seconds for music fades).
- **Click-free cuts:** ensure `audio_crossfade_frames: 2` via `set_project_settings` so hard dialogue cuts receive subtle automatic micro-fades.
- **Deliver & save:**
  - `export_timeline` — render the composed timeline to MP4.
  - `export_fcpxml` — export FCPXML v1.10 (with multi-layer lanes, audio gain adjustments, and markers) for DaVinci Resolve or Final Cut Pro.
  - `save_project` — persist the Cutboard project file.

## 7. MCP Connection & Built-in Prompts / Resources

Connect any MCP-compatible client (Claude Desktop, Antigravity, Cursor, Codex) to the running `Cutboard.app` via the bundled stdio MCP server:

```json
{
  "mcpServers": {
    "cutboard": {
      "command": "/ABSOLUTE/PATH/TO/cutboard/build/Cutboard.app/Contents/MacOS/Cutboard",
      "args": ["--mcp"]
    }
  }
}
```

### Built-in MCP Prompts (`prompts/list`, `prompts/get`)
- `organize_raw_takes` — transcribe, analyze, visually evaluate, and group raw takes into color-coded groups with markers and notes.
- `strip_silences` — remove dead air (`min_silence_seconds`, default `0.45`) using audio + word boundaries without cutting mid-word.
- `assemble_aroll_broll` — build a non-destructive A-roll (`0`), muted B-roll (`+1`), and ducked music (`-1`) edit with full QA.
- `rework_selection` — inspect `get_selection_context` and perform a surgical, verified rework of the human's active region.
- `pre_handoff_qa` — run structural validation, composed visual sheets, cut inspection, audio hygiene, and optional MP4/FCPXML export.

### Built-in MCP Resources (`resources/list`, `resources/read`)
- `cutboard://guide/conventions` (`text/markdown`) — concise AI-first Cutboard editing conventions reference.
- `cutboard://state/canvas` (`application/json`) — live canvas state snapshot (`get_state`).
- `cutboard://state/selection` (`application/json`) — live selection and playhead context snapshot (`get_selection_context`).
