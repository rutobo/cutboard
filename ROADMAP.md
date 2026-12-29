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

## Phase 1 — Reliable Non-Destructive Editing & Geometry Abstraction
*Goal: the agent stops doing manual coordinate math, never corrupts raw sources, and assembles timelines in 2–3 calls without broken attachments.*

- **Non-destructive subclips (`create_subclip` / `clone_clip`):** extract a `[start, end]` range from a source clip and place a copy onto a timeline or canvas region while leaving the original clip untouched.
- **Declarative timeline assembly (`assemble_timeline`):** pass an array of segments `[{source_id/path, start, end, layer, audio_only?}]` — Cutboard aligns clips frame-accurately, accounts for video/audio clip heights, and guarantees attachment to the `Timeline` block.
- **Semantic placement instead of pixel math:** place clips relative to other clips or timelines (e.g., "on timeline T, layer +1, at 0:12", "after clip X").
- **Ripple operations (`ripple_delete`, `close_gaps`):** delete a clip or pause while automatically shifting the rest of the chain left.
- **Transactional Undo (`batch` / `begin_transaction` + `commit_transaction`):** collapse an entire AI editing pass into a single `⌘Z` step ("Undo: AI Assembly") so the human can revert an unsatisfactory pass in one shortcut.
- **Project persistence via MCP (`save_project`, `open_project`):** let the agent save checkpoints before major structural changes.

---

## Phase 2 — Precision Vision, Hearing & Media Indexing
*Goal: the AI cuts accurately on words, pauses, and shot changes rather than guessing from a uniform frame grid.*

- **Zoomable vision in `render_contact_sheet`:** expose `start` and `duration` in the MCP schema (already supported in `ContactSheetRenderer`) and add `timestamps: [Double]` — overview the whole clip first, then zoom into a 2–3 second window around a cut point with frame accuracy.
- **Word-level timestamps & transcript cache access (`get_transcript`, `search_transcript`):** persist word-level timestamps in the project and let agents read and search transcripts across all canvas clips without re-running Whisper.
- **Native audio analysis (`analyze_audio`):** silence/pause detection (speech vs. silence intervals and dB levels) using AVFoundation / Accelerate; optionally beat/peak detection for music tracks.
- **Scene change & defect detection (`detect_scenes`):** fast native shot-boundary detection and basic technical quality filtering (black frames, heavy blur/shake).

---

## Phase 3 — AI Self-Review Loop (Pre-Handoff QA)
*Goal: the agent catches and fixes technical assembly mistakes before handing the canvas to the human.*

- **Timeline diagnostics (`validate_timeline`):** automated checks for accidental 1–2 frame gaps, tiny leftover slivers (< 0.3s), unintended overlaps, and mid-word speech cuts based on transcripts.
- **Assembled timeline vision (`render_timeline_sheet`):** render a contact sheet of the *composed `Timeline`* (respecting all stacked layers), not just individual source files.
- **Cut inspection (`inspect_cuts`):** render a contact sheet of frame pairs (`last frame before cut | first frame after cut`) for every edit point on a timeline — fast verification of jump cuts and visual glitches.

---

## Phase 4 — Spatial AI ↔ Human Dialogue (Human-in-the-Loop UX)
*Goal: make the agent's decisions transparent on the canvas and make manual review and surgical tweaks effortless.*

- **Canvas & clip markers/notes:** let the agent label zones and groups ("Best Takes", "Rejects", "B-roll") and attach color-coded markers to clip timecodes ("stumble", "strong quote", "alternate take above").
- **Visual organization & camera control via MCP:** `set_group_color`, `focus_items` (smoothly frame what the agent just built).
- **Selection-aware context (`get_selection_context`):** the human selects a rough section or places the playhead and asks the external agent to rework just that segment — the agent immediately receives the selected clips, neighbors, and surrounding transcript.
- **Agent activity visibility in UI:** subtle indicator when an external MCP client is modifying the canvas, plus temporary highlighting of clips created or touched in the latest AI pass.
- **Optional timeline transcript panel:** a text view of the assembled timeline next to the canvas so humans can quickly read and verify spoken narrative flow without clicking through dozens of tiles.

---

## Phase 5 — Editing Hygiene, Portability & Smart MCP
*Goal: smooth playback review and seamless interoperability with external agents and pro NLEs.*

- **FCPXML export** (pairing with the existing `FCPXMLImporter`): hand off an AI-assembled, human-refined timeline directly into DaVinci Resolve or Final Cut Pro for final color grading and sound mixing.
- **Audio cut hygiene:** per-clip gain (volume) and short audio crossfades (2–4 frames) at cuts to eliminate clicks/pops during review.
- **MCP Prompts & Resources + Agent Skill:** expose built-in editing recipes (`prompts/list` — e.g., organize raw takes, strip silences, assemble A-roll + B-roll) and canvas conventions directly from the MCP server so any external agent (Claude, Antigravity, Cursor, Codex) works effectively out of the box.
