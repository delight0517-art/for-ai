---
name: auto-for-ai
description: >
  Continuous AI-Agent / MCP execution mode for Auto FOR AI ("auto for ai", "Auto FOR AI", "남은 거 끝날 때까지 진행", "10분간 auto for ai"). Drains all remaining actionable items across `auto-for-ai` and `for-ai` MCP queues (pending handoffs, Blue Cloud notes, and project `TODO.md` Planned sections) by completing one feature/slice per conversation until `remainingTotal == 0` or the explicit time limit expires.
---

# Auto FOR AI (MCP / AI Agent Per-Slice Drain)

Use this skill whenever the user asks an AI agent to run **Auto FOR AI** (for all projects or a specific target project), with or without a time budget.

## MCP Compatibility
- Use `auto_for_ai_agent_next` for pending notes and handoffs, and `auto_for_ai_tasks_list` for the cross-device task ledger on the `auto-for-ai` MCP server.
- Its pause state is authoritative: do not bypass a pause or resume background processing unless the current user explicitly asks to execute Auto FOR AI.
- Resolve target project repositories via `~/.config/for-ai/projects.json` (or `FOR_AI_PROJECTS_JSON`); inspect each project's `TODO.md` Planned sections and merge actionable items into the current queue view.
- If a needed MCP tool is absent from the active client, report the exact missing tool and use the supported tools plus repository scan.

## Core Contract: One Slice Per Session -> Hand Off Until Empty (`remainingTotal == 0`)

Complete **one feature/slice** per session, verify it, update its source of truth (`TODO.md`, note item via `auto_for_ai_mark_item` / `todo_toggle`, or handoff via `for_ai_handoff.py`), and continue or hand off to a fresh session while actionable items remain.

### Pre-flight Checklist Normalization & Blocked Item Recording
1. If `auto_for_ai_agent_next` reports `needsChecklistNormalization: true` (`unstructuredTotal > 0`), call `auto_for_ai_normalize_inputs` first so unformatted notes become `- [ ]` checklist items.
2. If an item is blocked in the current environment (missing device, missing live credentials/OAuth, platform-only target), record the exact blocker with `auto_for_ai_mark_item(noteId=..., matchText=..., status="failed", detail="[Skipped YYYY-MM-DD] <reason>")` and proceed to the next actionable item.
3. Never repeat work already marked skipped/blocked without new evidence.

### When to Stop
- `remainingTotal == 0`, OR
- The user-requested time limit has elapsed, OR
- Every remaining item is genuinely blocked on external credentials, physical hardware, or explicit user sign-off.
