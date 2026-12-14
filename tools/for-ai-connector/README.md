# For AI MCP local CLI

This is a small caller for the existing For AI MCP stdio bridge. Use it when the current Codex host does not load the For AI tool namespace. It reuses `bridge.cjs`; it does not implement a second API client or store credentials.

```sh
node tools/for-ai-connector/call-mcp.cjs for-ai-todos --project detox --limit 20
node tools/for-ai-connector/call-mcp.cjs todo-done --note NOTE_ID --match "TODO text" --all-duplicates
node tools/for-ai-connector/call-mcp.cjs for-ai-queue --project risesync --limit 10
printf '%s' '{"query":"For AI","maxResults":10}' | node tools/for-ai-connector/call-mcp.cjs notes_list
printf '%s' '{"noteId":"NOTE_ID"}' | node tools/for-ai-connector/call-mcp.cjs note_read_changes
printf '%s' '{"noteId":"NOTE_ID","attachmentId":"ATTACHMENT_ID"}' | node tools/for-ai-connector/call-mcp.cjs note_attachment_read
printf '%s' '{}' | node tools/for-ai-connector/call-mcp.cjs draft_read
printf '%s' '{"maxResults":20}' | node tools/for-ai-connector/call-mcp.cjs feedback_list
printf '%s' '{"feedbackId":"FEEDBACK_UUID"}' | node tools/for-ai-connector/call-mcp.cjs feedback_read
```

`for-ai-todos` (`todos_query`) reads the Mac app's local `com.rogan.memosquare.plist` notes first (falling back to Blue Cloud only when local storage is unavailable), extracts `- [ ]` checklist items, filters out OnlyChat queue boilerplate, collapses duplicate lines with `duplicateCount`, and returns compact paginated items with `countsByProject`. Do NOT call `note_read` on giant notes (`detox`, `FF`) just to inspect TODOs.

`for-ai-todo-done-local --note <id> --match <text>` updates a checklist directly in the Mac-local preferences plist and does not call Blue Cloud. It compares the plist again before an atomic replacement, preserves unrelated preferences, verifies readback, and refuses writes while any `For AI` app process is running so its in-memory notes cannot overwrite the update. Save and close For AI before using this local writer. Use `--line <n>` for one exact row or `--all-duplicates` only when identical rows should all change. `--note-text <text>` adds a short completion receipt to the row.

`todo-done` (`todo_toggle`) safely toggles `- [ ]` <-> `- [x]` in Blue Cloud using compare-and-swap `expectedRevision` and readback verification instead of creating duplicate progress notes. Use `--all-duplicates` when an identical checklist line appears multiple times in the same note.

`for-ai-queue` combines read-only status and active-task MCP reads, then fetches exact status for up to 10 untriaged receipts marked completed, review-ready, blocked, failed, or interrupted. Failed/blocked/interrupted receipts without an allowlisted diagnostic are explicitly labeled `diagnosticUnavailable`, with automatic retry disabled; the command never retries work. This exposes safe owner-review outcomes without reading feedback bodies. `--project <id>` filters the output and receipt lookups to one connected project; `--limit 1..10` bounds each list and receipt lookup count. It prints project IDs and bounded status metadata only; feedback/task bodies and session IDs are omitted.

The underlying `feedback_queue` MCP read uses the full local connector journal instead of `status`'s recent-20 display window. It returns up to 100 oldest untriaged receipts with allowlisted metadata and never contacts Blue Cloud. This prevents older app-specific TODO receipts from disappearing when other projects receive newer feedback.

Pass arguments as a JSON object on stdin, never on the process command line. The CLI allows the existing note, draft, receipt, and status data tools; it blocks pairing and pause operations. It also exposes the existing `resume` tool so an explicitly requested recovery can resume automatic intake after its rate-limit wait has expired. `draft_write` still requires the latest `expectedRevision` from `draft_read`; `note_create` remains add-only and idempotent. Use the full MCP tool namespace when the host provides it.

`feedback_list` returns at most 50 recent feedback metadata rows without message bodies. `feedback_read` returns one exact item for its ID after revalidating the paired Blue Cloud account. Both reuse `/api/feedback/mine`; a production `404` means the server route is not deployed yet. `request_status` exposes only receipt status, allowlisted outcome code, implementation/analysis booleans and a valid update time; it never returns task output or feedback text.

`note_attachment_read` downloads only an exact image attachment already listed on the exact note in the verified paired account. It caps bytes at 2 MiB, returns MIME/name/size/SHA-256 plus base64, and rejects non-image or mismatched blobs.
