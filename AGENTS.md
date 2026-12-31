# Cutboard Project Rules

## Product Philosophy (AI-First)

- **AI first, human second.** When designing any feature, data structure, or API, the primary user of Cutboard is an AI agent (via MCP). Manual UI ergonomics matter, but are secondary: the AI is expected to handle the bulk of the editing work while the human steps in for review and surgical tweaks.
- **The canvas is the immutable core.** The infinite spatial canvas (time on the horizontal axis, layers and variants on the vertical axis, `Timeline` blocks) is the core idea of the application and does not change.
- **Everything else can evolve.** Any other mechanics, UI elements, clip/cut models, and MCP tools may and should be reconsidered whenever real editing workflows and AI effectiveness require it.
- The active AI-first development plan is maintained in `ROADMAP.md`.

## Core Behavioral Invariants

- **Strict subtitle isolation:** Subtitles shown during hover, scrubbing, or playback must belong **only** to the active clip itself (or a directly stacked/touching clip in the same connected stack/chain at the same X when a B-roll overlay sits flush on top of A-roll). Never bleed or fall back to subtitles from another timeline or from a vertically disconnected track separated by empty canvas space.

## Repository Language Rule

- **English only for everything pushed to GitHub.** All tracked files — documentation (`.md`), UI strings, error messages, code comments, commit messages, and PR descriptions — must be written in English.

## Build & Tooling

- After building `build/Cutboard.app` (via `./scripts/bundle.sh`), always check if `Cutboard` is currently running; if so, quit the old process and launch the updated build:

```bash
if pgrep -x Cutboard >/dev/null; then pkill -x Cutboard && sleep 0.3 && open build/Cutboard.app; fi
```

- **MCP server:** built directly into the binary (`build/Cutboard.app/Contents/MacOS/Cutboard --mcp`), communicating with the running `Cutboard.app` over the Unix domain socket `~/Library/Application Support/Cutboard/mcp.sock`.
- **WhisperKit models:** not bundled inside `.app` — downloaded on demand to `~/Library/Application Support/Cutboard/Models/` via Settings (`⌘,`) or MCP (`download_whisper_model`).
- **How an agent "sees" and "hears" video:**
  - **Vision (frames):** call MCP `render_contact_sheet` (pass a canvas clip `id` or a local file `path`; options include `frame_count` up to 24, `tile_width`, `columns`). It natively (~0.5s on 4K HEVC) renders a JPEG frame grid with burned-in timestamps to `~/Library/Application Support/Cutboard/Previews/` and returns `output_path` + `timestamps` — open that JPEG with an image-reading tool to evaluate shots and choose cut points.
  - **Hearing (speech):** call MCP `transcribe_clip` (`id` or `path`). If the spoken language is known (e.g. Russian), pass `language: "ru"` explicitly — auto-detection can misfire on noisy or quiet clip openings. Use `list_whisper_models` / `download_whisper_model` to inspect or download models.
