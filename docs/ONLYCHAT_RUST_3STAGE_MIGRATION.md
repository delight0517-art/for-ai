# OnlyChat & For AI 3-Stage Incremental Rust Migration Architecture

This document defines the non-big-bang, 3-stage incremental Rust migration roadmap implemented in `crates/for_ai_core` and wired into `ForAiRustCoreFfi` and `ForAiOnlyChatBridge`.

## Core Principle
- **No Big-Bang Rewrite (`bigBangRewrite: false`)**: Keep existing Dart/Python/Node orchestration and UI intact while replacing hot-path parsing, diffing, IPC, and daemon loops one stage at a time.
- **Rollback-Safe (`rollbackSafe: true`)**: Every FFI boundary provides a pure-Dart or Python fallback when `libfor_ai_core.dylib` (or Windows DLL) is unavailable.

## 3-Stage Roadmap

1. **Stage 1 — Parsing & Computation FFI Replacement (`ffi_parse_compute`)**
   - **Target**: `rust_cdylib_napi_pyo3` (`libfor_ai_core.dylib` / `for_ai_core.dll`)
   - **Scope**: Large JSON/log parsing, 3-way non-destructive merge (`merge`), twin deduplication (`dedup`), note evaluation & batch split planning (`detector`), body sanitization (`sanitizer`), typing guard (`typing_guard`), and impl promotion (`impl_promoter`).
   - **FFI Entrypoints**: `for_ai_merge_three_way`, `for_ai_evaluate_note_json`, `for_ai_classify_inbox_retry_json`, `for_ai_plan_batch_splits_json`, `for_ai_sanitize_note_body_json`, `for_ai_reconcile_editor_sync_json`, `for_ai_onlychat_migration_roadmap_json`.

2. **Stage 2 — Background Daemon Separation (`background_daemon`)**
   - **Target**: `rust_daemon_binary` (`for_ai_auto_doctor`, `for_ai_impl_promoter`)
   - **Scope**: Decouple polling, queue hygiene, and sync workers into standalone Rust binaries communicating over loopback HTTP (`http://127.0.0.1:8899/api/forai-feedback/ingest`) or Unix domain sockets (`unix://...`).

3. **Stage 3 — Cross-Platform Common Core (`cross_platform_core`)**
   - **Target**: `shared_rust_ipc_core` (`ipc`, `migration`, `lib`)
   - **Scope**: Unify Mac and Windows business logic, IPC envelope construction (`for_ai_build_ipc_envelope_json`), local IPC probing (`for_ai_probe_local_ipc_json`), and `for_ai` + `only_chat` + `aieb` routing parity.

## Diagnostic API
- **Rust FFI**: `for_ai_onlychat_migration_roadmap_json(system_name, platform, daemon_port, daemon_reachable)`
- **Dart FFI**: `ForAiRustCoreFfi.getOnlyChatMigrationRoadmap(...)` (with `getOnlyChatMigrationRoadmapFallbackPureDart(...)`)
- **OnlyChat Bridge**: `ForAiOnlyChatBridge.diagnoseRustMigrationRoadmap(...)`
