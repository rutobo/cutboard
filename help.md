# Cutboard — User Guide

Cutboard is a spatial canvas video editor: clips live on an infinite board like frames in Figma, and the background dot grid serves as a timeline.

## Running Cutboard

```bash
./scripts/bundle.sh && open build/Cutboard.app
```

For development: `swift run Cutboard /path/to/video.mp4` or open `Package.swift` in Xcode.

## Canvas & Timeline Grid

- **Background dots represent seconds.** The distance between adjacent dots is always equal to one second of video. Dots fade out when zoomed far out.
- **Clip width equals its duration:** a 17-second clip spans 17 grid intervals.
- **Clip height** can be adjusted by dragging its top or bottom edge. Shorter clips show a denser filmstrip.

### Navigation

| Action | How |
|---|---|
| Pan canvas | Two-finger drag on trackpad · Space + drag · Middle mouse button |
| Zoom toward cursor | Pinch on trackpad · `⌘`/Ctrl + scroll |
| Zoom in / out | `⌘=` / `⌘−` or `+` / `−` |
| Zoom to 100% | `⌘0` or `Shift+0` |
| Zoom to fit all | `⌘1` or `Shift+1` |

The current zoom level is shown in the bottom-right corner.

## Adding Video & Audio

- Drag and drop files from Finder onto the canvas.
- Copy files in Finder and paste with `⌘V`.
- Menu: **File → Import Video or Audio…** (`⌘I`).
- **Audio files** (mp3, wav, m4a, aiff, and other macOS-supported formats) are imported the same way and appear as green audio clips with waveforms: width matches duration, and trimming, razor cut, layers, playback, and export all work. You can merge an audio clip with a muted video clip ("Merge Video and Audio"), e.g., to add music.

Multiple imported files stack as tracks one below another. Dropping a file near the end of an existing clip on its track places the new clip immediately after it.

## Clips

All objects (clips, `Timeline` blocks, selection frames, group headers, and rulers) share the same fixed screen-space corner radius regardless of zoom level.

- **Filmstrip:** each tile displays the frame at its corresponding second. Frames are decoded only for the visible viewport.
- **Caption** below the clip: filename and duration. Filenames are **hidden by default**; to show them, open Settings (gear icon) and uncheck "Hide clip names".
- **Mini-ruler** in a dark bar above the clip (or above the group header for grouped clips) appears on hover, during playback (across the entire playing chain), and while dragging or trimming. Shows seconds, frame ticks when zoomed in, and frame numbers when zoomed in further.

### Selection & Moving

- Click to select, `Shift`+click to add to selection.
- Marquee drag on empty canvas selects all intersecting clips (hold `Shift` to add).
- Dragging moves selected items with snap-to-grid alignment.
- **Magnetic snapping to neighbors** works on both axes simultaneously:
  - Horizontally: a clip's start snaps to another clip's end, end snaps to start; starts and ends align with clips above or below.
  - Vertically: a clip snaps flush above or below another clip (layers) or aligns with the top edge of a neighbor on the same track.
  A clip can simultaneously snap end-to-end with a neighbor on the left and flush under a clip above. Pink guide lines indicate each active snap (vertical for horizontal snap, horizontal for vertical snap).
- Hold `⌘` to disable magnets and snap freely to project frames.
- `Esc` clears selection. `Backspace` deletes selected items.

### Trimming

- Drag the **left or right edge** of a clip (`↔` cursor) to shorten or extend it like in classic NLEs.
- The left edge adjusts the in-point (`sourceStart`); the right edge adjusts the out-point. The opposite edge stays fixed.
- Edges step by project frames and cannot extend beyond the source file boundaries.
- Edges stop at and snap to adjacent clips on the same track.
- **While trimming**, the preview window (or mini-player above the cursor if preview is closed) shows the live edge frame — the new first frame for the left edge, or new last frame for the right edge — along with the source timecode and updated duration.

### Height

Drag the top or bottom edge (`↕` cursor) to resize clip height. Snaps to the dot grid; hold `⌘` for free resizing.

### Razor Cut

**Double-click** a clip to split it into two pieces at the frame under the cursor. Both pieces reference the same source file without copying media. Splitting is disabled inside a closed group (see "Groups").

## Preview & Playback

### Hover Scrubbing

- A thin yellow line over the clip shows the frame under the cursor. Inside a group, the line spans the full height of the group from the ruler through the bottom clip.
- A mini-player above the cursor displays that frame and timecode `M:SS:FF` (the last two digits are the frame number).
- Hovering shows a still frame without playing audio/video.

### Playhead & Playback

- **Click a clip** to place the solid yellow playhead line. Inside a group, it spans the full height of the group including the ruler.
- **Space** starts/stops playback with audio from the playhead — in the floating preview window if open, or in the inline preview above the playhead.
- Playback runs continuously across an entire **chain** of end-to-end clips without pauses at cuts, including all stacked clips (see "Layers").
- Clicking elsewhere during playback jumps playback to the new position.
- Clicking empty canvas removes the playhead.
- Holding Space and dragging pans the canvas without triggering playback.

### Floating Preview & Timeline Transcript Panels

- **Floating Preview:** toggle with **`P`**, the Picture-in-Picture button in the title bar, `⇧⌘P`, or **View → Floating Preview**. Closed by default and never opens automatically.
  - Drag from anywhere to move, resize freely — aspect ratio always matches the active clip.
  - While open, the hover mini-player is hidden.
  - Window position and size are remembered.
- **Fullscreen Preview:** toggle with **`F`**, `⇧⌘F`, **View → Fullscreen Preview**, or the expand button in the bottom-right corner of the pinned or floating preview viewport.
  - Opens an instant, borderless Cinema Fullscreen view with auto-hiding playback controls, timecode, progress bar, and centered subtitles.
  - Press `Space` to play/pause; press `Esc`, `F`, `⇧⌘F`, click the bottom-right exit button, or double-click the video to exit.
- **Timeline Transcript Panel:** toggle with the quote button in the title bar, `⇧⌘T`, **View → Timeline Transcript**, or MCP `toggle_transcript_panel`.
  - Displays the assembled timeline's spoken transcript in chronological order with timeline timecodes, layer tags, clip names, and marker flags.
  - Includes a timeline switcher, live search filter, and **Copy** button; click any line to jump the playhead and camera directly to that moment on the canvas.

## Clip Chains

Clips placed end-to-end on the same track form a chain:
- Shared continuous time ruler across all clips.
- Preview timecode counts from the start of the chain.
- Playback flows seamlessly across the entire chain.

## Audio

- **Attached audio appears as a separate block below the video:** a dark-green waveform strip half the height of the video frame separated by a thin gap. Attached and detached audio look identical except for corners: attached video + audio share **4 outer rounded corners**, whereas detached clips each have their own 4 rounded corners.
- **Detach audio:** right-click a video clip → **Detach Audio** (or **Edit → Detach Audio**). The audio strip becomes an independent green audio clip in place. The video clip becomes muted.
- Detached audio clips behave like normal canvas items: move, trim, razor-cut, group, or delete them. While placed flush beneath video (or in the same stack/chain), they play and export together; moved away, they do not.
- **Merge video and audio:** select a muted video clip and an audio clip (`Shift`+click or marquee), then right-click → **Merge Video and Audio** (or **Edit → Merge Video and Audio**). If the audio overlaps the video in time, it stays aligned; otherwise it aligns to the start of the video.
- Trimming and razor-cutting video with attached audio keeps video and audio in sync.
- **Audio cut hygiene:** each clip supports per-clip volume gain (`-60..+24 dB`) and optional explicit fade-in/fade-out (`set_clip_audio`), and `audio_crossfade_frames` (default `2` frames) automatically applies short click-free micro-fades at cuts during both live playback and MP4 export.
- Detaching, merging, and audio gain/fade changes are undoable with `⌘Z`.

## Timeline & Export

- **A new canvas starts with one `Timeline` block** positioned slightly left of center so clips can be attached to its right edge.
- **Rename a block:** double-click it (or right-click → **Rename**), type a new name, and press `Enter` (`Esc` cancels). Renaming is undoable with `⌘Z`, and the title is used as the default export filename.
- **Press `T` to jump to a Timeline:** smoothly pans the camera to frame the block and its attached track (zoomed no closer than 100%). With multiple `Timeline` blocks, pressing `T` cycles through them in creation order.
- **Add another `Timeline` block:** `⌘T`, **File → Add Timeline**, or right-click empty canvas → **Add Timeline**.
- **Attach a track:** drag a clip to the right edge of the block — it snaps flush (pink line). Clips placed within the timeline's track corridor (including stacked layers above/below and clips after horizontal gaps, up to any subsequent `Timeline` block) belong to that timeline's sequence for preview and export.
- Moving the `Timeline` block **moves its entire attached sequence with it**. A `Timeline` block cannot be trimmed or split.
- **Export MP4:** `⌘E`, **File → Export Timeline…**, or right-click the block → **Export…**. Saves an `.mp4` (H.264/AAC) with a progress dialog and Cancel button, then reveals the exported file in Finder.
- **Export FCPXML:** `⇧⌘E`, **File → Export FCPXML…**, right-click the block → **Export FCPXML…**, or MCP `export_fcpxml`. Exports valid FCPXML v1.10 (preserving multi-layer lanes, gaps, audio gain, and clip markers) for DaVinci Resolve and Final Cut Pro.
- Time `0` of the exported video is the right edge of the `Timeline` block. Stacked clips export just as they preview: top clip visible, all audio tracks mixed. Output resolution matches the first clip (others are letterboxed/pillarboxed to fit); frame rate comes from project settings.
- **Clicking a `Timeline` block** places the playhead at time `0` of its track (and updates the floating preview if open).
- **Play timeline from start:** select the `Timeline` block and press `Space`.
- **Automatic height & persistent ruler:** the block automatically stretches vertically to cover all attached layers and its top ruler while keeping Layer `0`'s baseline anchored. The timeline ruler stays visible from time `0` to the end of the sequence even when zoomed far out.

## Layers (Stacked Clips)

- Drag a clip to the top or bottom edge of another clip to snap it flush (pink guide line); its start or end aligns with the neighbor.
- Stacked clips behave like NLE video tracks: where clips overlap in time, **the top clip is visible** and covers the clip below. Where there is no top clip, the lower clip shows through; gaps render black.
- Audio from all stacked clips is mixed together.
- To unstack a clip, drag it away so there is a gap — clips with a gap are not linked.

## Groups

- **Group:** `⌘G` or right-click → **Group**.
- **Ungroup:** `⇧⌘G` or right-click → **Ungroup**.
- A colored title bar ("Group N") appears above the group spanning its full width.
- **Group color:** right-click the title bar to choose a color (gray, red, orange, yellow, green, teal, blue, purple, pink). Undoable via `⌘Z`.

**Closed groups** move and select as a single unit; individual clips inside cannot be trimmed, resized, or split.

**Open a group for editing** by double-clicking any clip in the group, double-clicking its title bar, or right-clicking → **Edit Group**. Inside an open group:
- Clips can be selected, moved, trimmed, resized, and razor-cut individually.
- Marquee selection only selects clips within the open group.
- A single shared time ruler stays visible across the full span of the group.

Exit group editing with `Esc` or by clicking outside the group.

## Context Menu (Right-Click)

- **On a Timeline block:** Export…, Export FCPXML…, Transcribe All Clips, Rename, Delete.
- **On a clip:** Copy, Paste After Clip, Get Info, Transcribe Clip, Detach/Merge Audio, Group/Ungroup, Edit Group, Delete.
- **On empty canvas:** Paste (at click point), Add Timeline, Group Selected.

**Clip Info (`⌘⌥I`):** resolution, frame rate, codec, bitrate, audio info, capture date, file dates, size, and path.

## Undo & Redo

- **`⌘Z`** to undo, **`⇧⌘Z`** to redo. The Edit menu shows the action name.
- Undoable actions: import, subclip creation, move/place, resize height, trim, razor cut, delete, ripple delete, close gaps, timeline assembly, detach/merge audio, group/ungroup, group color, timeline rename, transcription, and grouped AI transactions.
- **AI Transactions:** multi-step MCP edits run inside `batch` or `begin_transaction` / `commit_transaction` collapse into a single `⌘Z` step so you can revert an entire AI pass at once.
- Excluded from history: selection, playhead position, zoom, and canvas pan.

## Projects (`.cutboard`)

- Projects are saved as JSON `.cutboard` files preserving exact item UUIDs, trims, custom heights, linked/detached audio, groups (with colors and notes), clip markers and notes, subtitles (including word-level timestamps), timeline baselines, settings, and camera position.
- Open a `.cutboard` file from Finder, CLI (`open -a build/Cutboard.app /path/to/project.cutboard`), or headlessly via MCP (`save_project`, `open_project`).

## MCP Server & AI Editing

Cutboard ships a built-in stdio MCP server inside the app binary (`build/Cutboard.app/Contents/MacOS/Cutboard --mcp`) that communicates with the running `Cutboard.app` over the Unix domain socket `~/Library/Application Support/Cutboard/mcp.sock`.

### Semantic Layer Model
AI agents do not need to compute pixel coordinates (`1 second = 16 world units`) or video/audio clip heights manually:
- **Layer `0`:** primary track aligned with the `Timeline` block baseline.
- **Layers `+1`, `+2`, …:** stacked flush above Layer `0` (higher layers visually override lower layers in preview and export — ideal for B-roll and overlays).
- **Layers `-1`, `-2`, …:** stacked flush below Layer `0` (ideal for music beds, SFX, and detached dialogue; all attached audio mixes together).

### Live AI Activity Visibility
- While an external MCP client is running a tool or holds an open transaction, a subtle **AI activity HUD pill** appears at the top of the canvas.
- Clips and timelines created or modified in the latest AI pass receive a temporary **teal highlight outline** (auto-fades after a few seconds or clears immediately when you click the canvas).

### Available MCP Tools (51)

| Category | Tools |
|---|---|
| **Inspection, Selection & Camera** | `get_state` (includes `project_path`, `is_document_edited`, per-clip `timeline_id` / `layer` / `timeline_start_seconds`, notes, markers & audio settings), `get_selection_context` (selected clips/groups, playhead, same-layer neighbors, overlapping layers, surrounding transcript), `select_items`, `focus_items` (smooth camera fly-to for clips, groups, or timelines), `zoom_to_fit` |
| **Media & Non-Destructive Subclips** | `import_media`, `import_fcpxml`, `create_subclip` (extract `[start, end]` or clone from `source_id`/`path` without modifying the source; supports `mute_audio`, `audio_only`, and semantic placement) |
| **Declarative Assembly & Placement** | `add_timeline`, `rename_timeline`, `assemble_timeline` (`create` / `replace` / `append` multi-layer sequences in one Undo step with frame quantization), `place_clip` (`timeline_id` + `layer` + `at_seconds`, `after_item_id`, `before_item_id`, `above_item_id`, `below_item_id`), `move_items` |
| **Clip & Ripple Editing** | `split_clip`, `trim_clip`, `delete_items`, `ripple_delete` (by clip IDs or `[start_seconds, end_seconds]` range with auto-split on straddling clips), `close_gaps` (per-layer or whole-timeline while preserving B-roll sync) |
| **Audio, Groups, Markers & Notes** | `detach_audio`, `merge_audio`, `set_clip_audio` (per-clip `gain_db`, `fade_in_seconds`, `fade_out_seconds`), `group_items`, `ungroup_items`, `set_group_color` (color, name, and zone note), `add_marker`, `remove_marker`, `list_markers`, `set_clip_note` |
| **Transactional Undo** | `begin_transaction`, `commit_transaction`, `rollback_transaction`, `batch` (atomic rollback on error by default), `undo`, `redo` |
| **Project Checkpoints & UI Panels** | `save_project`, `open_project`, `toggle_transcript_panel` |
| **Vision, Speech & Media Analysis** | `render_contact_sheet` (full overview, zoomed `start`/`duration` window, or frame-exact `timestamps` in `source`/`clip` space), `transcribe_clip` (supports both `whisperkit` and fast `tinyasr` engines, optional `context` biasing glossary, and `word_timestamps` saved in project), `get_transcript` (read cached per-clip, per-timeline, or canvas-wide transcript index), `search_transcript` (text/regex search returning word-level & timeline timestamps), `analyze_audio` (native speech/silence intervals, dBFS stats, envelope, beats/BPM), `detect_scenes` (native shot boundaries + black/blur/shake defect detection), `list_whisper_models` (lists both WhisperKit CoreML models and TinyASR language packs), `download_whisper_model` (downloads WhisperKit models or `tinyasr:<pack>` packs) |
| **Pre-Handoff QA & Timeline Vision** | `validate_timeline` (automated checks for flash gaps, black gaps, sliver clips, same-layer overlaps, pre-origin clips, and mid-word speech cuts), `render_timeline_sheet` (composed multi-layer timeline contact sheet with layer/gap badges), `inspect_cuts` (side-by-side `OUT \| IN` frame-pair contact sheet for every visible cut with pagination) |
| **Settings & Export** | `set_project_settings` (frame rate, clip names, subtitles, `audio_crossfade_frames`), `export_timeline` (MP4), `export_fcpxml` (FCPXML v1.10) |

### MCP Prompts, Resources & Agent Skill
- **Built-in Prompts (`prompts/list`, `prompts/get`):** `organize_raw_takes`, `strip_silences`, `assemble_aroll_broll`, `rework_selection`, `pre_handoff_qa`.
- **Built-in Resources (`resources/list`, `resources/read`):** `cutboard://guide/conventions` (Markdown), `cutboard://state/canvas` (live JSON), `cutboard://state/selection` (live JSON).
- **Portable Agent Skill:** load `skills/cutboard-editor/SKILL.md` in Claude Code, Antigravity, Cursor, or Codex for ready-to-use Cutboard editing conventions and QA workflows.

## Copy & Paste

- `⌘C` copies selected clips as files (can also be pasted into Finder).
- `⌘V` with one clip selected pastes immediately after it; otherwise pastes at screen center. Repeated `⌘V` places clips end-to-end.

## Settings (Gear Icon, `⌘,`)

- **Hide clip names:** hides filenames below clips (enabled by default; group names stay visible).
- **Project frame rate:** `23.976`, `24`, `25`, `29.97`, `30`, `50`, `59.94`, `60` fps. Controls frame stepping, trimming quantization, timecodes, and ruler ticks.
- **Speech Recognition engine, models & language:** choose between **WhisperKit (CoreML — Precision)** for maximum accuracy on noisy audio and exact word boundaries, or **TinyASR (CPU — Fast, ~32 MB)** for ~100–190× realtime on-device indexing across compact language packs (`en-ru-uk`, `en-es-it-pt`, `fr-de`, `zh`, `ja`, etc.). Download/delete models and pick the default transcription language.

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⌘N` / `⌘O` / `⌘S` | New / Open / Save Project |
| `⌘Z` / `⇧⌘Z` | Undo / Redo |
| `⌘I` | Import video or audio |
| `T` | Jump to Timeline block (cycles through blocks) |
| `⌘T` | Add Timeline block |
| `⌘E` | Export timeline (MP4) |
| `⇧⌘E` | Export FCPXML… |
| `⌘C` / `⌘V` | Copy / Paste |
| `⌫` | Delete |
| `⌘A` | Select all |
| `Esc` | Clear selection / Exit group editing |
| `⌘G` / `⇧⌘G` | Group / Ungroup |
| `⌘⌥I` | Clip info |
| `Space` | Play / Stop (tap); Pan canvas (hold + drag) |
| `P` / `⇧⌘P` | Toggle floating preview |
| `F` / `⇧⌘F` | Toggle fullscreen preview (`Esc` to exit) |
| `⇧⌘T` | Toggle Timeline Transcript panel |
| `⌘=` / `⌘−` / `+` / `−` | Zoom in / out |
| `⌘0`, `Shift+0` | Zoom to 100% |
| `⌘1`, `Shift+1` | Zoom to fit all |
| `⌘,` | Settings |
| `⌃⌘F` | Full-screen mode |
