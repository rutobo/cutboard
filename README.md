# Cutboard

**An AI-first spatial canvas video editor for macOS.**

Cutboard puts video and audio clips on an infinite spatial canvas — like frames in Figma, where the dot grid is a timeline (`1 second` per grid step). It is built primarily for **AI agents** operating through its built-in **MCP server**, while giving humans an immediate visual overview to inspect drafts, compare variants, and make surgical edits by hand.

## Philosophy

- **AI-first, human-in-the-loop.** APIs, data models, and editing workflows are designed for AI agents first. Humans step in for review and fine-grained tweaks.
- **The infinite canvas is the core.** Instead of squeezing everything into a single linear track, an agent can lay out raw footage, alternate takes, B-roll groups, and multiple `Timeline` assemblies side by side on one workspace.
- **Native macOS performance.** Built in Swift with AppKit, AVFoundation, CoreGraphics, and WhisperKit (CoreML) — no Electron, no ffmpeg dependency.

## Features

- **Infinite Spatial Canvas:** Horizontal axis = time (`1 sec = 16 world units`), vertical axis = layers and alternative takes. Snap-to-grid and magnetic alignment for manual tweaks.
- **Layers, Chains & Timeline Blocks:** Place clips end-to-end to form chains, stack them vertically for video overlays and audio mixing, and attach them to `Timeline` blocks for playback and native MP4 (H.264/AAC) export.
- **Built-in MCP Server (`Cutboard --mcp`):** Full programmatic control over the live canvas via Unix domain socket (`~/Library/Application Support/Cutboard/mcp.sock`).
- **Native AI Vision (`render_contact_sheet`):** Fast AVFoundation contact-sheet generator (JPEG grids with burned-in timestamps) so multimodal AI agents can inspect footage and pick cut points.
- **Native AI Hearing (`transcribe_clip`):** Built-in [WhisperKit](https://github.com/argmaxinc/WhisperKit) CoreML speech-to-text across 99+ languages, with subtitles stored directly in `.cutboard` project files.
- **FCPXML Import:** Import sequences from DaVinci Resolve / Final Cut Pro (`.fcpxml` / `.fcpxmld`).
- **Audio & Groups:** Linked waveforms, detach/merge audio tracks, color-coded groups, floating preview window, and full Undo/Redo support.

## Requirements

- **macOS 14.0+** (Apple Silicon recommended for WhisperKit CoreML)
- **Swift 5.10+** (Xcode 15.3+ or Swift toolchain)

## Build & Run

```bash
./scripts/bundle.sh
open build/Cutboard.app
```

For quick development builds:

```bash
swift run Cutboard /path/to/video.mp4
```

## Connecting an AI Agent (MCP)

1. Launch `build/Cutboard.app` (the app hosts the local IPC socket at `~/Library/Application Support/Cutboard/mcp.sock`).
2. Add Cutboard's MCP server to your MCP client (Claude Desktop, Antigravity, Cursor, Codex, etc.):

```json
{
  "mcpServers": {
    "cutboard": {
      "command": "/absolute/path/to/cutboard/build/Cutboard.app/Contents/MacOS/Cutboard",
      "args": ["--mcp"]
    }
  }
}
```

### Available MCP Tools

- **Inspect & Navigate:** `get_state`, `zoom_to_fit`
- **Media & Timelines:** `import_media`, `import_fcpxml`, `add_timeline`, `rename_timeline`, `export_timeline`
- **Editing:** `move_items`, `split_clip`, `trim_clip`, `delete_items`, `select_items`, `detach_audio`, `merge_audio`, `group_items`, `ungroup_items`, `undo`, `redo`
- **Settings:** `set_project_settings`
- **AI Vision & Speech:** `render_contact_sheet`, `transcribe_clip`, `list_whisper_models`, `download_whisper_model`

> **WhisperKit models** are not bundled inside `Cutboard.app`. Download them on demand via Settings (`⌘,`) or the `download_whisper_model` MCP tool; they are stored in `~/Library/Application Support/Cutboard/Models/`.

## Documentation & Roadmap

- [ROADMAP.md](ROADMAP.md) — AI-first development roadmap (high-level non-destructive editing, audio/scene analysis, AI self-review QA, FCPXML export).
- [AGENTS.md](AGENTS.md) — Product philosophy and agent operating rules.
- [help.md](help.md) — Detailed user guide and keyboard shortcuts (in Russian).

## License

Cutboard is released under the [zlib License](LICENSE).
