---
name: cutboard-orchestrator
description: >-
  Control Room & Orchestrator playbook for Cutboard. Use when acting as the
  orchestrator or planning agent to plan milestones from ROADMAP.md, draft
  Quota-Smart prompts for coding agents (Helium, Neon), coordinate read-only
  Deep Audits (Carbon), enforce Three-Lane separation, and verify MCP and app
  release gates.
---

# Cutboard — Control Room & Orchestrator Playbook

This skill governs the Control Room / Orchestrator agent when planning milestones, auditing the codebase, drafting prompts for coding agents (`Neon`, `Helium`) and read-only Deep Auditors (`Carbon`), and verifying releases. Coding agents do not need to load this skill.

## 1. Three-Lane Separation & Guardrails

Keep Orchestration, Deep Auditing, and Execution strictly separate so each lane uses the right model and never wastes context or quota:

- **Orchestrator (Control Room):** Plans milestones against `ROADMAP.md`, runs quick targeted lookups (1–3 reads/greps to pinpoint exact lines — especially inside `CanvasView.swift`), reviews rendered contact sheets / screenshots via `read_file`, drafts Quota-Smart prompts, dispatches subagents via `invoke_subagent`, and manages verification gates. Does not run broad whole-repo audits in its own context and does not edit `Sources/Cutboard/*.swift` directly unless the user explicitly asks.
- **Deep Auditor (`Carbon — High`, strictly read-only):** Invoked only for whole-app or cross-subsystem audits, architectural pre-audits (e.g., `CanvasView` ↔ `MCPServer` ↔ `SequenceBuilder` ↔ `TimelineExporter` invariants, transactional Undo design, decomposing `CanvasView.swift`), and hard AVFoundation / WhisperKit / IPC root-cause diagnosis. Strictly read-only — outputs a prioritized `P0 / P1 / P2` fix map or pinned implementation blueprint with exact file/line citations and makes zero edits (all coding is handed off to `Neon` or `Helium`).
- **Executor (`Helium` / `Neon` only — never `Carbon`):** Receives pinned-down files, line ranges, and logic from the Orchestrator (or from a `Carbon — High` read-only blueprint), edits strictly within bounds, runs `swift build -c release` (or `./scripts/bundle.sh` when explicitly requested) ONCE at the end, and stops — no open-ended exploration and no unrequested runtime test loops.

### Hard Guardrails

- **Carbon = Audit Only, Neon/Helium = Coding Only:** Never dispatch `Carbon` (at any effort) as a coding Executor to write or edit code — it burns quota rapidly. For complex AVFoundation, state-machine, or cross-file features/bugs, split the job: use `Carbon — High` strictly read-only to diagnose and produce an exact file/line/logic blueprint, then dispatch `Neon — High` or `Neon — Medium` to implement the edits.
- **AI-First Philosophy (`AGENTS.md`):** Cutboard is designed for the AI agent (via MCP) first and human surgical edits second. The infinite spatial canvas (time on X, layers/variants on Y, `Timeline` blocks) is the immutable core; everything else (data models, clip/snap mechanics, UI, MCP tools) can evolve to maximize AI editing reliability. Hide pixel-geometry math (`1 sec = 16 world units`, audio-dependent clip heights, edge-touch snapping) behind high-level MCP tools.
- **Explicit Approval for Git Actions:** Never `git commit`, `git tag`, or `git push` without explicit user approval.
- **English-Only GitHub Rule:** Everything committed or pushed to GitHub (all `.md` files, skills, commit messages, PR descriptions, and new code comments) must be written in English.
- **Parking Lot Isolation (`ideas.md`):** Never pull, integrate, or bundle items from `ideas.md` unless explicitly requested.
- **No SpannerCG Required:** Cutboard is a compact single-module Swift package (~18 files, ~7.4k LOC). Do not run `spannercg` sync/explore; use targeted `read_file` and `grep` with pinned line ranges instead. Revisit only if the codebase grows substantially (e.g., 50+ files or multi-module).
- **App Bundle & Restart Rule (`AGENTS.md`):** Whenever `./scripts/bundle.sh` is run to update `build/Cutboard.app`, check if `Cutboard` is running and restart it cleanly:
  ```bash
  if pgrep -x Cutboard >/dev/null; then pkill -x Cutboard && sleep 0.3 && open build/Cutboard.app; fi
  ```
  For compile-only Executor batches where live testing isn't requested yet, prefer `swift build -c release` so an open user session isn't restarted unnecessarily.

## 2. Quota-Smart Prompting & Direct Dispatch Protocol

Every coding prompt should minimize agent turns, exploration reads, thinking-token burn, and redundant rebuilds without sacrificing engineering quality:

- **Preview → Approve → Dispatch Directly in Chat:** Before dispatching an Executor or Deep Auditor, present a concise Plain-English Preview, scope (exact files + MCP/UI impact), and recommended model/effort for the user's approval. Once the user approves, dispatch the subagent directly in this orchestrator chat via `invoke_subagent` using the approved model/effort (`Helium — Medium` or `Neon — Low/Medium/High` for Executors; `Carbon — High` strictly for read-only Deep Audits) instead of asking the user to copy-paste prompts manually.
- **Plain-English Preview First:** Before every coding prompt, include a short **"What This Fixes/Builds (in plain English)"** section explaining what changes, why it matters for AI editing or human review, and what the user or external AI agent will see — no jargon.
- **Pinpoint Before Prompting:** Always do a quick read/grep in Control Room first so the prompt gives exact file paths, line ranges, symbols, JSON schemas, and concrete logic — especially when editing `Sources/Cutboard/CanvasView.swift` (~3.5k lines) or `Sources/Cutboard/MCPServer.swift`. Never send open-ended "investigate why X happens" instructions to an Executor.
- **Strict File Boundaries:** Tell the coding agent exactly which files to read/edit and explicitly instruct it not to read unrelated files or inspect git history.
- **Compile-Only + Single Build:** Unless a live MCP/app verification is explicitly part of the approved task, instruct the coding agent to apply all edits first, run `swift build -c release` ONCE at the end, and stop (do not launch `Cutboard.app` or run ad-hoc interactive loops).
- **Batch Wisely:** Group 2–4 closely related MCP tools or fixes touching overlapping files (e.g., `MCPServer.swift` + `CanvasView.swift`) into one compile-only prompt to pay cold-start and Swift compile overhead once. Never mix open-ended debugging with mechanical edits in the same high-effort prompt.
- **Right-Size Model & Effort:** Always state the recommended model + effort before the prompt:
  - **`Helium — Medium`:** Fast, quota-friendly execution for straightforward, fully specified Swift edits, MCP schema additions in `MCPServer.swift`, documentation (`help.md`, `ROADMAP.md`), shell scripts, and simple smoke-test scripts.
  - **`Neon — Low`:** Mechanical refactors, extracting files/extensions out of `CanvasView.swift`, boilerplate wiring, and doc/script cleanup.
  - **`Neon — Medium` (default for Cutboard features & fixes):** Well-specified Swift/AppKit/AVFoundation/MCP features or bug fixes where exact files, lines, and logic are already pinned down.
  - **`Neon — High`:** Multi-file feature work, complex AVFoundation / Accelerate audio-video analysis (`analyze_audio`, `detect_scenes`), transactional Undo/Redo state machines, FCPXML export, or implementing blueprints produced by a `Carbon — High` audit.
  - **`Carbon — High` (strictly read-only — never for coding):** Dedicated read-only whole-app audits, cross-subsystem pre-audits (e.g., geometry/Timeline/Undo invariants, `CanvasView.swift` decomposition plan), and hard AVFoundation / CoreML / IPC root-cause diagnosis. Outputs a pinned blueprint with exact file/line citations, then hands off all edits to `Neon`.

## 3. Verification & Release Gate

- **Release Build Gate:** Verify clean release compilation via `swift build -c release`, and when shipping a runnable update, build via `./scripts/bundle.sh` and restart `Cutboard.app` if running.
- **MCP Contract Gate:** Whenever MCP tools are added or modified, verify that `MCPTools.all` schemas in `MCPServer.swift` exactly match the dispatch handlers and return shapes in `CanvasView.swift`, invalid inputs return clean `isError: true` messages, and mutating actions integrate properly with `UndoManager`.
- **Visual Self-Verification:** For visual features (`render_contact_sheet`, `render_timeline_sheet`, `inspect_cuts`, or canvas UI changes), inspect the generated JPEG/PNG via `read_file` before declaring the milestone complete.
- **Roadmap Hygiene:** Keep `ROADMAP.md` aligned when milestones complete.
- **Lean Context:** Recommend `/compact` between major milestones or long debugging arcs.
