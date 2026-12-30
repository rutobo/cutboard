# Cutboard — AI-First Roadmap

## Vision

Cutboard is a native macOS spatial canvas video editor built on an **AI-first + human-in-the-loop** philosophy:
- **An external AI agent** (via the built-in MCP server) handles footage organization, culling, assembling timeline variants, and self-verification.
- **A human editor** on the infinite canvas immediately sees both the result and the agent's workspace (raw sources, alternate takes, groups, alternative cuts) and can quickly make surgical adjustments by hand.

### Key Architectural Principle
The spatial canvas remains the core foundation — it is Cutboard's biggest advantage for human-AI collaboration. At the same time, **pixel geometry (`1 sec = 16 world units`, tight-edge snapping, audio-dependent clip heights) is hidden from the AI behind high-level MCP commands**: the agent operates in timelines, layers, and timecodes, while Cutboard computes exact coordinates and guarantees valid cuts and attachments.

## Current Baseline
- Native spatial canvas with time grid, layers, groups, linked/detached audio tracks, `Timeline` blocks, and native MP4 (H.264/AAC) export.
- FCPXML import and `.cutboard` JSON project persistence (including stored transcripts/subtitles).
- Built-in MCP server (`Cutboard --mcp` over Unix socket) with core canvas manipulation tools.
- Native vision (`render_contact_sheet` via AVFoundation) and speech-to-text (`transcribe_clip` via WhisperKit CoreML).

---

## Phase 1 — Reliable Non-Destructive Editing & Geometry Abstraction ✅
*Goal: the agent stops doing manual coordinate math, never corrupts raw sources, and assembles timelines in 2–3 calls without broken attachments.*

- [x] **Non-destructive subclips (`create_subclip`):** extract a `[start, end]` range (or clone as-is) from a canvas clip (`source_id`) or file (`path`) and place a copy onto a timeline or canvas region while leaving the original clip untouched; supports `mute_audio` and `audio_only`.
- [x] **Declarative timeline assembly (`assemble_timeline`):** pass an array of segments `[{source_id/path, start, end, layer, at_seconds?, audio_only?, mute_audio?}]` — Cutboard aligns clips frame-accurately, accounts for video/audio clip heights, and guarantees attachment to the `Timeline` block in a single Undo step.
- [x] **Semantic placement instead of pixel math (`place_clip` + shared placement anchors):** place clips relative to other clips or timelines (`timeline_id` + `layer` + `at_seconds`, `after_item_id`, `before_item_id`, `above_item_id`, `below_item_id`) across `place_clip`, `create_subclip`, `import_media`, and `move_items`.
- [x] **Ripple operations (`ripple_delete`, `close_gaps`):** delete clips or a timeline time range (auto-splitting straddling clips) while shifting downstream clips left, and collapse empty gaps (per-layer or whole-timeline while preserving multi-layer B-roll sync).
- [x] **Transactional Undo (`batch`, `begin_transaction`, `commit_transaction`, `rollback_transaction`):** collapse an entire AI editing pass into a single `⌘Z` step with atomic rollback on error and isolated `NSUndoManager` groups across rapid MCP calls.
- [x] **Project persistence via MCP (`save_project`, `open_project`):** headless `.cutboard` checkpoint save and load preserving exact UUIDs, groups, trims, audio links, and subtitles.

---

## Phase 2 — Precision Vision, Hearing & Media Indexing ✅
*Goal: the AI cuts accurately on words, pauses, and shot changes rather than guessing from a uniform frame grid.*

- [x] **Zoomable vision in `render_contact_sheet`:** expose `start`, `duration`, `timestamps: [Double]`, and `time_space` (`source` / `clip`) in the MCP schema with frame-exact seeking (`CMTime.zero`) and hundredths-second labels (`m:ss.ss`) when zoomed (`<= 10s`) or inspecting explicit cut points.
- [x] **Word-level timestamps & transcript cache access (`get_transcript`, `search_transcript`):** enable WhisperKit `word_timestamps`, persist word-level timings in `.cutboard` projects (backward-compatible), and let agents read per-clip / per-timeline transcripts and search across all canvas clips with exact word bounds and timeline projections without re-running Whisper.
- [x] **Native audio analysis (`analyze_audio`):** AVFoundation + Accelerate (`vDSP`) speech/silence interval detection, dBFS loudness stats (`mean_db`, `peak_db`, `noise_floor_db`, `silence_ratio`), optional downsampled dB envelope, beat/onset & BPM detection for music tracks, and `LinkedAudio` + timeline coordinate projection.
- [x] **Scene change & defect detection (`detect_scenes`):** single-pass native `AVAssetReader` + Accelerate shot-boundary detection (`scenes`, `cuts`) and technical quality filtering (`black_frames`, `blurry_segments`, `shaky_segments`) with per-scene sharpness/stability scores and timeline coordinate projection.

---

## Phase 3 — AI Self-Review Loop (Pre-Handoff QA) ✅
*Goal: the agent catches and fixes technical assembly mistakes before handing the canvas to the human.*

- [x] **Timeline diagnostics (`validate_timeline`):** automated checks for accidental 1–4 frame flash gaps, uncovered black video gaps (including leading gaps), tiny leftover slivers (< 0.3s), unintended same-layer overlaps, pre-origin clips, and mid-word / mid-segment speech cuts with suggested trim times based on cached transcripts.
- [x] **Assembled timeline vision (`render_timeline_sheet`):** render a contact sheet of the *composed `Timeline`* via `SequenceBuilder` (respecting all stacked layers, orientation, and letterboxing) with `start`/`duration`/`timestamps`, layer badges (`L0`, `L+1`, `GAP`), and explicit black-gap fallback tiles.
- [x] **Cut inspection (`inspect_cuts`):** render a contact sheet of side-by-side frame pairs (`last frame before cut | first frame after cut`) with amber dividers, layer tags, and gap indicators for every visible edit point on a timeline, supporting time-window filtering and pagination (`offset`/`max_cuts`).

---

## Phase 4 — Spatial AI ↔ Human Dialogue (Human-in-the-Loop UX) ✅
*Goal: make the agent's decisions transparent on the canvas and make manual review and surgical tweaks effortless.*

- [x] **Canvas & clip markers/notes (`add_marker`, `remove_marker`, `list_markers`, `set_clip_note`):** color-coded markers pinned to clip source timecodes (rendered directly on clips with non-overlapping pills), clip notes, and group notes — all Undoable and persisted in `.cutboard` projects.
- [x] **Visual organization & camera control via MCP (`set_group_color`, `focus_items`):** set group color/name/note in one call and smoothly fly the camera to frame clips, groups, or timelines + attached tracks.
- [x] **Selection-aware context (`get_selection_context`):** returns the user's selected clips/groups, playhead state, active timeline, previous/next same-layer neighbors, overlapping other-layer clips, markers, and surrounding word-level transcript in a single call.
- [x] **Agent activity visibility in UI:** live translucent AI activity HUD pill at the top of the canvas (active MCP tool, open transaction state, recent edit summary) plus a temporary glowing teal highlight outline on items created or modified in the latest AI pass.
- [x] **Optional timeline transcript panel (`Timeline Transcript`, `⇧⌘T`, `toggle_transcript_panel`):** floating dark panel with timeline switcher, live search filter, copy-script button, marker flags, and click-to-jump playhead/camera sync.

---

## Phase 5 — Editing Hygiene, Portability & Smart MCP ✅
*Goal: smooth playback review and seamless interoperability with external agents and pro NLEs.*

- [x] **FCPXML export (`export_fcpxml`, `⇧⌘E`, `FCPXMLExporter.swift`):** export an AI-assembled, human-refined timeline as valid FCPXML v1.10 (preserving multi-layer lanes, gaps, volume adjustments, and clip markers) for DaVinci Resolve, Final Cut Pro, and round-trip import via `FCPXMLImporter`.
- [x] **Audio cut hygiene (`set_clip_audio`, `audio_crossfade_frames`):** per-clip volume gain (`-60..+24 dB`), optional explicit fade-in/fade-out, and automatic short micro-fades (default 2 frames) applied via `AVMutableAudioMix` in both live playback and MP4 export to eliminate clicks/pops at cuts.
- [x] **MCP Prompts & Resources + Agent Skill (`MCPCatalog.swift`, `skills/cutboard-editor/SKILL.md`):** expose 5 built-in editing recipes (`prompts/list` / `prompts/get`), 3 MCP resources (`cutboard://guide/conventions`, live `cutboard://state/canvas`, live `cutboard://state/selection`), and a portable external Agent Skill so Claude, Antigravity, Cursor, and Codex work effectively out of the box.
