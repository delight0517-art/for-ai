#!/usr/bin/env python3
"""
User-scoped Blue Cloud -> OnlyChat loopback feedback bridge.

Reads the authenticated user's synced notes (/api/user/notes-sync) and
cross-device handoffs (/api/for-ai/handoffs) using the user's own Blue Cloud
session (no admin credentials), computes ~1000-char chunk diffs and meaningful
change thresholds, and pushes bounded items to OnlyChat's loopback
POST /api/forai-feedback/ingest endpoint.

Never logs or prints tokens/secrets.
"""

import argparse
import ctypes
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request
from collections import Counter
from datetime import datetime
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from for_ai_handoff import api_request, current_platform, discover_bluecloud_token
import auto_for_ai_state as auto_state_mod


_RUST_LIB = None
_RUST_LIB_LOAD_ATTEMPTED = False
_RUST_LIB_PATH = Path(__file__).resolve().parent / "bin" / "libfor_ai_core.dylib"
_INBOX_FILE_PATH = Path.home() / ".my-codex" / "for-ai-feedback-inbox.json"
_AIEB_DEFAULT_ENDPOINT = "http://127.0.0.1:18880"
_AUTOMATIC_ROUTER_MODEL = "자동 (Router 최적 선택)"
_ACCOUNT_CHAIN_RESOLUTIONS_PATH = Path.home() / ".my-codex" / "for-ai-account-chain-resolutions.json"


def _load_rust_lib():
    global _RUST_LIB, _RUST_LIB_LOAD_ATTEMPTED
    if _RUST_LIB_LOAD_ATTEMPTED:
        return _RUST_LIB
    _RUST_LIB_LOAD_ATTEMPTED = True
    try:
        if _RUST_LIB_PATH.exists():
            lib = ctypes.CDLL(str(_RUST_LIB_PATH))
            lib.for_ai_evaluate_note_json.argtypes = [
                ctypes.c_char_p,
                ctypes.c_char_p,
                ctypes.c_char_p,
                ctypes.c_char_p,
                ctypes.c_bool,
                ctypes.c_char_p,
                ctypes.c_int64,
                ctypes.c_int64,
            ]
            lib.for_ai_evaluate_note_json.restype = ctypes.c_void_p
            if hasattr(lib, "for_ai_classify_inbox_retry_json"):
                lib.for_ai_classify_inbox_retry_json.argtypes = [
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_int64,
                    ctypes.c_int64,
                    ctypes.c_int64,
                    ctypes.c_int64,
                    ctypes.c_int64,
                    ctypes.c_int64,
                ]
                lib.for_ai_classify_inbox_retry_json.restype = ctypes.c_void_p
            if hasattr(lib, "for_ai_plan_batch_splits_json"):
                lib.for_ai_plan_batch_splits_json.argtypes = [
                    ctypes.c_char_p,
                    ctypes.c_size_t,
                ]
                lib.for_ai_plan_batch_splits_json.restype = ctypes.c_void_p
            if hasattr(lib, "for_ai_build_ipc_envelope_json"):
                lib.for_ai_build_ipc_envelope_json.argtypes = [
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                ]
                lib.for_ai_build_ipc_envelope_json.restype = ctypes.c_void_p
            if hasattr(lib, "for_ai_probe_local_ipc_json"):
                lib.for_ai_probe_local_ipc_json.argtypes = [
                    ctypes.c_char_p,
                    ctypes.c_uint16,
                    ctypes.c_uint64,
                ]
                lib.for_ai_probe_local_ipc_json.restype = ctypes.c_void_p
            if hasattr(lib, "for_ai_ipc_post_json"):
                lib.for_ai_ipc_post_json.argtypes = [
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_char_p,
                    ctypes.c_uint64,
                ]
                lib.for_ai_ipc_post_json.restype = ctypes.c_void_p
            lib.for_ai_free_string.argtypes = [ctypes.c_void_p]
            lib.for_ai_free_string.restype = None
            _RUST_LIB = lib
    except Exception:
        _RUST_LIB = None
    return _RUST_LIB


def rust_engine_available() -> bool:
    return _load_rust_lib() is not None


RUST_MIGRATION_STAGES = (
    {
        "stage": 1,
        "name": "json_log_parsing_and_diff_core",
        "description": "Large JSON/log parsing and note diff evaluation via libfor_ai_core.dylib",
    },
    {
        "stage": 2,
        "name": "standalone_daemon_binary_8899",
        "description": "Standalone background daemon binary compatible with 127.0.0.1:8899",
    },
    {
        "stage": 3,
        "name": "cross_platform_ipc_core_engine",
        "description": "Cross-platform common core engine and local socket/IPC pipeline for for_ai and aieb",
    },
)


def rust_migration_pipeline_status(daemon_url: str = "http://127.0.0.1:8899") -> Dict[str, Any]:
    """Return diagnostic status for the 3-stage Rust hybrid migration pipeline."""
    lib = _load_rust_lib()
    lib_available = lib is not None
    ipc_available = bool(lib is not None and hasattr(lib, "for_ai_ipc_post_json"))
    return {
        "platform": current_platform(),
        "rust_core_available": lib_available,
        "rust_ipc_available": ipc_available,
        "rust_lib_path": str(_RUST_LIB_PATH),
        "onlychat_daemon_url": daemon_url,
        "stages": [
            {
                **stage,
                "active": (
                    lib_available
                    if stage["stage"] == 1
                    else (ipc_available if stage["stage"] == 3 else False)
                ),
            }
            for stage in RUST_MIGRATION_STAGES
        ],
    }


def _read_and_free_rust_json(lib, ptr) -> Optional[Dict[str, Any]]:
    if not ptr:
        return None
    try:
        raw = ctypes.cast(ptr, ctypes.c_char_p).value
        if not raw:
            return None
        return json.loads(raw.decode("utf-8", "replace"))
    finally:
        lib.for_ai_free_string(ptr)


def build_onlychat_ipc_envelope(
    action: str,
    payload: Dict[str, Any],
    source: str = "for_ai",
    target: str = "only_chat",
    router_target: str = "aieb",
) -> Dict[str, Any]:
    """Build a compact local socket/IPC envelope for only_chat and aieb routing."""
    lib = _load_rust_lib()
    if lib is not None and hasattr(lib, "for_ai_build_ipc_envelope_json"):
        try:
            payload_json = json.dumps(payload or {}, ensure_ascii=False)
            parsed = _read_and_free_rust_json(
                lib,
                lib.for_ai_build_ipc_envelope_json(
                    _c_str(action),
                    _c_str(payload_json),
                    _c_str(source),
                    _c_str(target),
                    _c_str(router_target),
                ),
            )
            if isinstance(parsed, dict):
                return parsed
        except Exception:
            pass
    return {
        "v": 1,
        "source": source,
        "target": target,
        "router": router_target,
        "action": action,
        "rustCore": lib is not None,
        "payload": payload,
    }


PLOVER_TUTOR_ROUTING_PROFILE: Dict[str, Any] = {
    "schemaVersion": 1,
    "profileId": "plover_steno_tutor_low_cost",
    "appId": "plover_steno",
    "onlyChatPort": 8899,
    "onlyChatEndpoint": "http://127.0.0.1:8899",
    "routerTarget": "aieb",
    "costTier": "low_cost",
    "taskScope": "steno_tutor_qa",
    "preferredModels": [
        "qwen2.5:3b",
        "gemini-4-hydrogen-low",
        "gemini-4-neon-low",
        "gemini-4-carbon-low",
        "gpt-5.6-luna",
    ],
    "excludedExpensiveModels": [
        "claude-opus-5-5-high",
        "claude-opus-5-5-medium",
        "gemini-4-hydrogen-xhigh",
        "gemini-4-neon-xhigh",
    ],
    "budgetPolicy": {
        "maxTokens": 1024,
        "temperature": 0.2,
        "preferLocalWhenHealthy": True,
        "autoFallbackOnQuotaLimit": True,
        "escalateOnlyOnExplicitRequest": True,
    },
    "endpoints": {
        "status": "/api/status",
        "ingest": "/api/forai-feedback/ingest",
        "legacyFeedback": "/api/integrations/for-ai/feedback",
    },
}


def default_routing_profile_for_app(app_id: str) -> Optional[Dict[str, Any]]:
    """Return canonical routing profile for apps with a dedicated low-cost profile."""
    if (app_id or "").strip().lower() == "plover_steno":
        return json.loads(json.dumps(PLOVER_TUTOR_ROUTING_PROFILE))
    return None


def _load_auto_config() -> Dict[str, Any]:
    try:
        import auto_for_ai_state as _state_mod
        return _state_mod.read_auto_for_ai_config()
    except Exception:
        return {}


def select_low_cost_tutor_model(
    status_payload: Optional[Dict[str, Any]],
    profile: Optional[Dict[str, Any]] = None,
    difficulty: Optional[str] = None,
    config: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Select the best available low-cost model from OnlyChat(8899) + aieb status."""
    cfg = config if isinstance(config, dict) else _load_auto_config()
    eff_diff = str(difficulty or cfg.get("defaultDifficulty") or "low").strip().lower()
    if eff_diff not in ("low", "medium", "high"):
        eff_diff = "low"
    diff_cfg = (cfg.get("difficultyTiers") or {}).get(eff_diff) or {}

    prof = profile or PLOVER_TUTOR_ROUTING_PROFILE
    cfg_preferred = [str(m) for m in (cfg.get("preferredModels") or []) if m]
    preferred: List[str] = cfg_preferred if cfg_preferred else list(prof.get("preferredModels") or [])
    override_model = diff_cfg.get("model") or cfg.get("defaultModel")
    if override_model and override_model not in preferred:
        preferred = [str(override_model)] + preferred
    override_tier_id = diff_cfg.get("tierId") or cfg.get("defaultTierId")

    excluded = set(prof.get("excludedExpensiveModels") or [])
    excluded.update(str(m) for m in (cfg.get("excludedModels") or []) if m)

    if not isinstance(status_payload, dict):
        default_model = preferred[0] if preferred else "qwen2.5:3b"
        return {
            "selectedModel": default_model,
            "provider": "local-openai-compatible" if default_model == "qwen2.5:3b" else "account-router",
            "accountId": "ollama-local" if default_model == "qwen2.5:3b" else None,
            "tierId": None,
            "reason": "offline_default_low_cost_profile",
            "fallbackChain": preferred,
        }

    candidates: Dict[str, Dict[str, Any]] = {}
    router = status_payload.get("accountRouter") or {}
    for acc in router.get("accounts") or []:
        if not isinstance(acc, dict) or not acc.get("enabled", False):
            continue
        if acc.get("quotaThrottled") is True:
            continue
        avail = str(acc.get("availability") or "available").lower()
        if avail not in ("available", "healthy", "ready", "ok"):
            continue
        local_ai = acc.get("localAi") or {}
        if local_ai.get("cooldownUntil"):
            continue
        acc_models = [str(m.get("id") or "") for m in (acc.get("models") or []) if isinstance(m, dict)]
        if acc.get("model"):
            acc_models.append(str(acc["model"]))
        for m_id in acc_models:
            if not m_id or m_id in excluded or m_id in candidates:
                continue
            candidates[m_id] = {
                "selectedModel": m_id,
                "provider": str(acc.get("provider") or "account-router"),
                "accountId": acc.get("id"),
                "tierId": None,
                "availability": avail,
            }

    for tier in status_payload.get("tiers") or []:
        if not isinstance(tier, dict) or not tier.get("enabled", False):
            continue
        health = tier.get("health") or {}
        if health.get("isThrottled") is True:
            continue
        ready = tier.get("providerReady") or {}
        if ready.get("available") is False:
            continue
        m_id = str(tier.get("model") or "")
        if override_tier_id and str(tier.get("id") or "") == str(override_tier_id) and m_id not in excluded:
            return {
                "selectedModel": m_id or str(override_model or "qwen2.5:3b"),
                "provider": str(tier.get("provider") or diff_cfg.get("provider") or "account-router"),
                "accountId": tier.get("account") or None,
                "tierId": tier.get("id"),
                "difficulty": eff_diff,
                "reason": "matched_configured_difficulty_tier",
                "fallbackChain": preferred,
            }
        if not m_id or m_id in excluded or m_id in candidates:
            continue
        candidates[m_id] = {
            "selectedModel": m_id,
            "provider": str(tier.get("provider") or "account-router"),
            "accountId": tier.get("account") or None,
            "tierId": tier.get("id"),
            "availability": "available",
        }

    for model_id in preferred:
        if model_id in candidates:
            picked = dict(candidates[model_id])
            picked["reason"] = "matched_preferred_low_cost_model"
            picked["fallbackChain"] = preferred
            return picked

    for m_id in status_payload.get("routerModels") or []:
        if m_id in candidates and m_id not in excluded:
            picked = dict(candidates[m_id])
            picked["reason"] = "fallback_available_non_excluded_model"
            picked["fallbackChain"] = preferred
            return picked

    default_model = preferred[0] if preferred else "qwen2.5:3b"
    return {
        "selectedModel": default_model,
        "provider": "account-router",
        "accountId": None,
        "tierId": None,
        "reason": "all_candidates_unavailable_using_profile_default",
        "fallbackChain": preferred,
    }


def apply_default_app_routing(
    item: Dict[str, Any],
    status_payload: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """Attach default low-cost routing metadata and session-split policy to ingest items."""
    cfg = _load_auto_config()
    session_mode = str(cfg.get("sessionMode") or "per_feature")
    if "sessionMode" not in item:
        item["sessionMode"] = session_mode
    if session_mode == "per_feature":
        item.setdefault("newSession", True)
        if not item.get("sessionKey"):
            raw_key = f"{item.get('appId') or 'for_ai'}:{item.get('noteId') or item.get('id') or item.get('title') or ''}"
            item["sessionKey"] = f"forai-{hashlib.sha1(raw_key.encode('utf-8')).hexdigest()[:12]}"

    app_id = str(item.get("appId") or "")
    profile = default_routing_profile_for_app(app_id)
    if not profile:
        return item
    if "routingProfile" not in item:
        item["routingProfile"] = profile
    if "routerTarget" not in item:
        item["routerTarget"] = profile.get("routerTarget", "aieb")
    if "selectedRoute" not in item:
        item["selectedRoute"] = select_low_cost_tutor_model(
            status_payload,
            profile,
            difficulty=item.get("difficulty"),
            config=cfg,
        )
    if not item.get("accountRouterModelSelection"):
        item["accountRouterModelSelection"] = item["selectedRoute"].get("selectedModel")
    return item


def probe_onlychat_ipc_rust(
    unix_socket_path: str = "",
    tcp_port: int = 8899,
    timeout_ms: int = 250,
) -> Optional[Dict[str, Any]]:
    """Probe local OnlyChat / Mac Auto Router IPC availability via Rust core."""
    lib = _load_rust_lib()
    if lib is None or not hasattr(lib, "for_ai_probe_local_ipc_json"):
        return None
    try:
        return _read_and_free_rust_json(
            lib,
            lib.for_ai_probe_local_ipc_json(
                _c_str(unix_socket_path),
                int(max(0, min(65535, tcp_port))),
                int(max(1, timeout_ms)),
            ),
        )
    except Exception:
        return None


def post_ipc_json_rust(
    endpoint: str,
    path: str,
    token: str,
    payload: Dict[str, Any],
    timeout_ms: int = 15000,
) -> Optional[Dict[str, Any]]:
    """Send JSON POST over Unix socket or TCP_NODELAY loopback via Rust core."""
    lib = _load_rust_lib()
    if lib is None or not hasattr(lib, "for_ai_ipc_post_json"):
        return None
    try:
        body_json = json.dumps(payload, ensure_ascii=False)
        return _read_and_free_rust_json(
            lib,
            lib.for_ai_ipc_post_json(
                _c_str(endpoint),
                _c_str(path),
                _c_str(token),
                _c_str(body_json),
                int(max(100, timeout_ms)),
            ),
        )
    except Exception:
        return None


def _c_str(value: str) -> bytes:
    return (value or "").replace("\x00", " ").encode("utf-8", "replace")


def evaluate_note_work_rust(
    title: str,
    prev_body: str,
    new_body: str,
    platform: str,
    already_dispatched_same_hash: bool,
    last_inbox_status: str,
    idle_elapsed_ms: int,
    idle_threshold_ms: int,
) -> Optional[Dict[str, Any]]:
    lib = _load_rust_lib()
    if lib is None:
        return None
    ptr = lib.for_ai_evaluate_note_json(
        _c_str(title),
        _c_str(prev_body),
        _c_str(new_body),
        _c_str(platform),
        bool(already_dispatched_same_hash),
        _c_str(last_inbox_status),
        int(max(0, idle_elapsed_ms)),
        int(max(0, idle_threshold_ms)),
    )
    if not ptr:
        return None
    try:
        raw = ctypes.cast(ptr, ctypes.c_char_p).value
        if not raw:
            return None
        return json.loads(raw.decode("utf-8", "replace"))
    finally:
        lib.for_ai_free_string(ptr)


def classify_inbox_retry_rust(
    status: str,
    failure_reason: str,
    now_ms: int,
    ref_ms: int,
    transient_retry_count: int,
    max_transient_retries: int,
    transient_cooldown_ms: int,
    provider_cooldown_ms: int,
) -> Optional[Dict[str, Any]]:
    lib = _load_rust_lib()
    if lib is None or not hasattr(lib, "for_ai_classify_inbox_retry_json"):
        return None
    ptr = lib.for_ai_classify_inbox_retry_json(
        _c_str(status),
        _c_str(failure_reason),
        int(max(0, now_ms)),
        int(max(0, ref_ms)),
        int(max(0, transient_retry_count)),
        int(max(0, max_transient_retries)),
        int(max(0, transient_cooldown_ms)),
        int(max(0, provider_cooldown_ms)),
    )
    if not ptr:
        return None
    try:
        raw = ctypes.cast(ptr, ctypes.c_char_p).value
        if not raw:
            return None
        return json.loads(raw.decode("utf-8", "replace"))
    finally:
        lib.for_ai_free_string(ptr)


def plan_batch_splits_rust(item_byte_sizes: List[int], max_batch_bytes: int = 180 * 1024) -> Optional[List[List[int]]]:
    lib = _load_rust_lib()
    if lib is None or not hasattr(lib, "for_ai_plan_batch_splits_json"):
        return None
    csv_str = ",".join(str(max(0, int(x))) for x in item_byte_sizes)
    ptr = lib.for_ai_plan_batch_splits_json(_c_str(csv_str), int(max(1024, max_batch_bytes)))
    if not ptr:
        return None
    try:
        raw = ctypes.cast(ptr, ctypes.c_char_p).value
        if not raw:
            return None
        parsed = json.loads(raw.decode("utf-8", "replace"))
        if isinstance(parsed, list):
            return [[int(idx) for idx in grp] for grp in parsed if isinstance(grp, list)]
        return None
    finally:
        lib.for_ai_free_string(ptr)


def _ingest_inbox_key(raw_item_id: str) -> str:
    hex_digest = hashlib.sha256((raw_item_id or "").encode("utf-8")).hexdigest()
    feedback_id = (
        f"{hex_digest[:8]}-{hex_digest[8:12]}-4{hex_digest[13:16]}"
        f"-8{hex_digest[17:20]}-{hex_digest[20:32]}"
    )
    return hashlib.sha256(feedback_id.encode("utf-8")).hexdigest()


PRE_FIX_RECOVERY_CUTOFF_ISO = "2026-11-25T09:51:00Z"
MAC_OS_FILTER_FIX_CUTOFF_ISO = "2026-11-25T09:18:00Z"
TRANSIENT_FAILURE_RETRY_COOLDOWN_SEC = 1200
PROVIDER_OUTAGE_RETRY_COOLDOWN_SEC = 300
ANALYSIS_ONLY_REQUEUE_COOLDOWN_SEC = 1800
MAX_TRANSIENT_FAILURE_RETRIES = 3
INGEST_MAX_BATCH_BYTES = 180 * 1024
_DETERMINISTIC_POLICY_BLOCK_RE = re.compile(
    r"(?:작업 허용 목록 밖의 제공자 도구 이벤트|허용 목록에 없습니다|거절해 작업을 차단)"
)
_PROVIDER_OUTAGE_RE = re.compile(
    r"(?:all eligible provider tiers failed|provider_failure|provider-unavailable|provider_unavailable|"
    r"authentication required|검증된 ai account router 계정|antigravity_request_failed|"
    r"antigravity google 로그인이 필요|temporarily_unavailable)",
    re.IGNORECASE,
)


def _load_inbox_entries() -> Dict[str, Dict[str, Any]]:
    try:
        if not _INBOX_FILE_PATH.exists():
            return {}
        data = json.loads(_INBOX_FILE_PATH.read_text(encoding="utf-8"))
        entries = data.get("entries") if isinstance(data, dict) else None
        if not isinstance(entries, dict):
            return {}
        out: Dict[str, Dict[str, Any]] = {}
        for k, entry in entries.items():
            if isinstance(entry, dict):
                st = str(entry.get("status") or "").strip().lower()
                if st:
                    out[str(k)] = {
                        "status": st,
                        "updatedAt": str(entry.get("updatedAt") or ""),
                        "failureReason": str(entry.get("failureReason") or ""),
                        "outcomeCode": str(entry.get("outcomeCode") or ""),
                        "analysisOnly": bool(entry.get("analysisOnly")),
                        "implementationCompleted": bool(entry.get("implementationCompleted")),
                        "hasImplementationEvidence": bool(entry.get("implementationEvidence")),
                    }
        return out
    except Exception:
        return {}


def _load_inbox_statuses() -> Dict[str, str]:
    return {k: v["status"] for k, v in _load_inbox_entries().items()}


def _check_onlychat_provider_ready(endpoint: Optional[str]) -> Optional[bool]:
    if not endpoint:
        return None
    try:
        req = urllib.request.Request(f"{endpoint.rstrip('/')}/api/status", method="GET")
        with urllib.request.urlopen(req, timeout=2.0) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        tiers = data.get("tiers")
        if not isinstance(tiers, list) or not tiers:
            return None
        for tier in tiers:
            if not isinstance(tier, dict) or tier.get("enabled") is False:
                continue
            if tier.get("provider") == "codex":
                continue
            pr = tier.get("providerReady")
            if not isinstance(pr, dict):
                continue
            if pr.get("available") is True and pr.get("authenticationRequired") is not True:
                if tier.get("provider") == "account-router" and pr.get("state") == "provider_failure":
                    continue
                return True
        return False
    except Exception:
        return None


def _effective_inbox_status(
    key: str,
    inbox_statuses: Dict[str, str],
    inbox_entries: Dict[str, Dict[str, Any]],
    *,
    now_ms: Optional[int] = None,
    transient_retry_count: int = 0,
    synced_at_ms: Optional[int] = None,
    is_stage1_mac_todo: bool = False,
    out_retry_meta: Optional[Dict[str, Any]] = None,
    provider_ready: Optional[bool] = None,
) -> Tuple[str, bool]:
    st = str(inbox_statuses.get(key) or "").strip().lower()
    if not st:
        return "", False
    entry = inbox_entries.get(key) or {}
    upd_ms = _parse_iso_ms(entry.get("updatedAt"))
    if is_stage1_mac_todo and st == "completed":
        mac_cutoff_ms = _parse_iso_ms(MAC_OS_FILTER_FIX_CUTOFF_ISO) or 0
        if upd_ms is not None and upd_ms < mac_cutoff_ms:
            if out_retry_meta is not None:
                out_retry_meta["consumesRetryBudget"] = False
            return "interrupted", True
        is_explicit_analysis_only = (
            bool(entry.get("analysisOnly"))
            or (
                str(entry.get("outcomeCode") or "") == "result_available_in_only_chat_session"
                and not entry.get("implementationCompleted")
                and not entry.get("hasImplementationEvidence")
            )
        )
        if is_explicit_analysis_only and provider_ready is not False:
            cur_ms = int(now_ms if now_ms is not None else time.time() * 1000)
            sync_ms = int(synced_at_ms or 0)
            ref_candidates = [x for x in (sync_ms, upd_ms or 0) if x > 0]
            ref_ms = max(ref_candidates) if ref_candidates else 0
            if ref_ms == 0 or (cur_ms - ref_ms >= ANALYSIS_ONLY_REQUEUE_COOLDOWN_SEC * 1000):
                if out_retry_meta is not None:
                    out_retry_meta["consumesRetryBudget"] = False
                    out_retry_meta["classification"] = "analysis_only_incomplete"
                return "interrupted", False
    if st in ("interrupted", "blocked", "failed", "needs_clarification"):
        cutoff_ms = _parse_iso_ms(PRE_FIX_RECOVERY_CUTOFF_ISO) or 0
        if entry.get("status") == st and upd_ms is not None and upd_ms < cutoff_ms:
            if out_retry_meta is not None:
                out_retry_meta["consumesRetryBudget"] = False
            return "interrupted", True
        failure_reason = str(entry.get("failureReason") or "")
        if st in ("blocked", "failed"):
            cur_ms = int(now_ms if now_ms is not None else time.time() * 1000)
            sync_ms = int(synced_at_ms or 0)
            ref_candidates = [x for x in (sync_ms, upd_ms or 0) if x > 0]
            ref_ms = max(ref_candidates) if ref_candidates else 0
            rust_retry = classify_inbox_retry_rust(
                st,
                failure_reason,
                cur_ms,
                ref_ms,
                transient_retry_count,
                MAX_TRANSIENT_FAILURE_RETRIES,
                TRANSIENT_FAILURE_RETRY_COOLDOWN_SEC * 1000,
                PROVIDER_OUTAGE_RETRY_COOLDOWN_SEC * 1000,
            )
            if rust_retry is not None:
                if out_retry_meta is not None:
                    out_retry_meta.update(rust_retry)
                eff_rust_st = str(rust_retry.get("effectiveStatus") or st)
                if eff_rust_st == "interrupted" and rust_retry.get("classification") == "provider_outage" and provider_ready is False:
                    return st, False
                return eff_rust_st, False
            if _DETERMINISTIC_POLICY_BLOCK_RE.search(failure_reason):
                return st, False
            if _PROVIDER_OUTAGE_RE.search(failure_reason):
                if out_retry_meta is not None:
                    out_retry_meta["consumesRetryBudget"] = False
                    out_retry_meta["classification"] = "provider_outage"
                if provider_ready is False:
                    return st, False
                if ref_ms > 0 and cur_ms - ref_ms >= PROVIDER_OUTAGE_RETRY_COOLDOWN_SEC * 1000:
                    return "interrupted", False
                return st, False
            if transient_retry_count < MAX_TRANSIENT_FAILURE_RETRIES:
                if out_retry_meta is not None:
                    out_retry_meta["consumesRetryBudget"] = True
                    out_retry_meta["classification"] = "transient_failure"
                if ref_ms > 0 and cur_ms - ref_ms >= TRANSIENT_FAILURE_RETRY_COOLDOWN_SEC * 1000:
                    return "interrupted", False
    return st, False


def _next_unused_retry_id(
    base_id: str,
    start_retry: int,
    inbox_statuses: Dict[str, str],
    max_retry: int = 30,
) -> Tuple[str, int]:
    r = max(1, int(start_retry))
    while r <= max_retry:
        candidate = f"{base_id}-r{r}"
        if _ingest_inbox_key(candidate) not in inbox_statuses:
            return candidate, r
        r += 1
    return f"{base_id}-r{max_retry}", max_retry


def _dual_status_from_category(cat: str) -> Dict[str, Any]:
    if cat == "both_completed":
        return {"category": "both_completed", "windowsDone": True, "macDone": True, "footer": "양쪽(Win+Mac) 완료"}
    if cat == "windows_todo":
        return {"category": "windows_todo", "windowsDone": False, "macDone": True, "footer": "Mac 완료 (Windows 대기)"}
    if cat == "mac_todo":
        return {"category": "mac_todo", "windowsDone": True, "macDone": False, "footer": "Windows 완료 (Mac 대기)"}
    return {"category": "both_pending", "windowsDone": False, "macDone": False, "footer": "양쪽(Win+Mac) 대기"}


_OS_STATUS_RE = re.compile(
    r"<!--\s*for_ai_os_status:\s*win=(true|false)\s*,\s*mac=(true|false)\s*-->",
    re.IGNORECASE,
)
_EXECUTION_MODE_READY_RE = re.compile(
    r"<!--\s*for_ai_execution_mode:\s*human_guided_ready\s*-->",
    re.IGNORECASE,
)
_HUMAN_CONFIRM_RE = re.compile(
    r"(컨펌\s*완료|승인\s*완료|진행해|실행해|착수해|\bapproved\b|\bproceed\b)",
    re.IGNORECASE,
)


def is_human_guided_ready_note(body: str) -> bool:
    text = body or ""
    return bool(_EXECUTION_MODE_READY_RE.search(text) or "작업 착수 준비 완료!" in text)


def has_human_confirm_after_stage1(body: str) -> bool:
    text = body or ""
    end_marker = "<!-- for_ai_stage1_end -->"
    idx = text.lower().rfind(end_marker)
    if idx >= 0:
        tail = text[idx + len(end_marker):]
        # Strip transient footers if present before checking for explicit user confirmation.
        tail = re.sub(r"\[Auto FOR AI 상태\][^\n]*", "", tail)
        return bool(_HUMAN_CONFIRM_RE.search(tail))
    return False


_SECTION_HEADING_RE = re.compile(r"^\s{0,3}#{2,3}\s+.*\[(Windows|Mac|iOS)\]\s*$", re.IGNORECASE)
_UNCHECKED_RE = re.compile(r"^\s*[-*]\s+\[ \]\s+\S")
_CHECKED_ITEM_RE = re.compile(r"^\s*(?:[-*]|\d+[.)])\s+\[[xX]\]")
_LIST_ITEM_RE = re.compile(r"^\s*(?:[-*]|\d+[.)])\s+(.+)$")
_NOOP_ITEM_RE = re.compile(r"^(?:\(?\s*(?:없음|완료|none|n/a)\s*\)?)$", re.IGNORECASE)
_AUTO_FOOTER_ITEM_RE = re.compile(
    r"^(?:(?:[-*]|\d+[.)])\s+)?(?:\[[ xX]\]\s+)?(?:───\s*🤖\s*Auto FOR AI|\[Auto FOR AI 상태\]|상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]|모델/실행\s*:|비고\s*:|마지막\s*업데이트\s*:|처리\s*시각\s*:|─{3,}\s*$)"
)
_WINDOWS_REFERENCE_RE = re.compile(r"\b(?:windows?|win)(?:\b|=)|윈도우", re.IGNORECASE)


def _is_auto_footer_item(text: str) -> bool:
    return bool(_AUTO_FOOTER_ITEM_RE.match((text or "").strip()))


def pending_checkbox_sections(body: str) -> tuple:
    """Return (windows_pending, mac_pending) from unchecked `- [ ]` OR plain
    unchecked bullet/numbered items under `## ... [Windows]` / `[Mac]` / `[iOS]`,
    plus unscoped unchecked items that explicitly name Windows."""
    win_pending = mac_pending = False
    current = None
    in_auto_footer = False
    for line in (body or "").splitlines():
        stripped = line.strip()
        if (
            stripped.startswith("─── 🤖 Auto FOR AI")
            or stripped.startswith("[Auto FOR AI 상태]")
            or _is_auto_footer_item(stripped)
        ):
            if stripped.startswith("─── 🤖 Auto FOR AI"):
                in_auto_footer = True
            continue
        if in_auto_footer:
            if stripped.startswith("─"):
                in_auto_footer = False
            continue
        h = _SECTION_HEADING_RE.match(line)
        if h:
            current = h.group(1).lower()
            continue
        if line.lstrip().startswith("#"):
            current = None
            continue
        lm = _LIST_ITEM_RE.match(line)
        if lm and _is_auto_footer_item(lm.group(1)):
            if "─── 🤖 Auto FOR AI" in lm.group(1):
                in_auto_footer = True
            continue
        if not current:
            if _UNCHECKED_RE.match(line) and _WINDOWS_REFERENCE_RE.search(line):
                win_pending = True
            continue
        is_pending = bool(_UNCHECKED_RE.match(line))
        if not is_pending and not _CHECKED_ITEM_RE.match(line):
            m = _LIST_ITEM_RE.match(line)
            if m and not _NOOP_ITEM_RE.match(m.group(1).strip()):
                is_pending = True
        if is_pending:
            if current == "windows":
                win_pending = True
            else:
                mac_pending = True
    return win_pending, mac_pending


def evaluate_dual_os_status(title: str, body: str) -> Dict[str, Any]:
    if is_human_guided_ready_note(body) and not has_human_confirm_after_stage1(body):
        win_pending, _ = pending_checkbox_sections(body)
        if not win_pending:
            return {
                "category": "human_guided_ready",
                "windowsDone": True,
                "macDone": False,
                "footer": "작업 착수 준비 완료! (컨펌 대기)",
            }
    combined = f"{title}\n{body}"
    # The structurer re-emits the marker on every pass, so the LAST marker is the
    # current one. Using the first let a stale `win=true` hide pending work.
    markers = list(_OS_STATUS_RE.finditer(combined))
    m = markers[-1] if markers else None
    if m:
        win_done = m.group(1).lower() == "true"
        mac_done = m.group(2).lower() == "true"
        # A "done" marker never overrides real unchecked items in that OS section.
        win_pending, mac_pending = pending_checkbox_sections(body)
        if win_done and win_pending:
            win_done = False
        if mac_done and mac_pending:
            mac_done = False
    elif "양쪽(Win+Mac) 완료" in combined or "both_completed" in combined:
        win_done, mac_done = True, True
    elif "Mac 완료 (Windows 대기)" in combined:
        win_done, mac_done = False, True
    elif "Windows 완료 (Mac 대기)" in combined:
        win_done, mac_done = True, False
    else:
        win_done, mac_done = False, False

    if win_done and mac_done:
        return {"category": "both_completed", "windowsDone": True, "macDone": True, "footer": "양쪽(Win+Mac) 완료"}
    if mac_done and not win_done:
        return {"category": "windows_todo", "windowsDone": False, "macDone": True, "footer": "Mac 완료 (Windows 대기)"}
    if win_done and not mac_done:
        return {"category": "mac_todo", "windowsDone": True, "macDone": False, "footer": "Windows 완료 (Mac 대기)"}
    return {"category": "both_pending", "windowsDone": False, "macDone": False, "footer": "양쪽(Win+Mac) 대기"}


def default_state_file() -> Path:
    if sys.platform.startswith("win"):
        base = Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData/Local"))
        return base / "For_AI" / "onlychat_sync_state.json"
    return Path.home() / "Library/Application Support/For_AI/onlychat_sync_state.json"


def discover_onlychat_endpoint(override_url: Optional[str] = None) -> Optional[str]:
    if override_url:
        url = override_url.strip().rstrip("/")
        if re.match(r"^http://(127\.0\.0\.1|localhost):\d+$", url):
            return url
        raise ValueError("OnlyChat URL must be an exact http://127.0.0.1:<port> or http://localhost:<port> loopback URL.")

    candidates: List[Path] = []
    if sys.platform.startswith("win"):
        local_app = os.environ.get("LOCALAPPDATA")
        if local_app:
            candidates.append(Path(local_app) / "OnlyChat/runtime/endpoint.json")
    elif sys.platform == "darwin":
        candidates.append(Path.home() / "Library/Application Support/OnlyChat/runtime/endpoint.json")
        candidates.append(Path.home() / ".my-codex/runtime/endpoint.json")

    for cand in candidates:
        if not cand.exists():
            continue
        try:
            data = json.loads(cand.read_text(encoding="utf-8"))
            raw_url = str(data.get("url") or "").strip().rstrip("/")
            cand_url: Optional[str] = None
            if raw_url and re.match(r"^http://(127\.0\.0\.1|localhost):\d+$", raw_url):
                cand_url = raw_url
            else:
                port = data.get("port")
                if isinstance(port, int) and port > 0:
                    cand_url = f"http://127.0.0.1:{port}"
            if cand_url:
                try:
                    with urllib.request.urlopen(f"{cand_url}/api/status", timeout=1.0) as resp:
                        if 200 <= getattr(resp, "status", 200) < 500:
                            return cand_url
                except urllib.error.HTTPError as exc:
                    if 200 <= getattr(exc, "code", 500) < 500:
                        return cand_url
                except Exception:
                    continue
        except Exception:
            pass

    env_url = (os.environ.get("FOR_AI_ONLY_CHAT_API") or "").strip().rstrip("/")
    if env_url and re.match(r"^http://(127\.0\.0\.1|localhost):\d+$", env_url):
        return env_url

    probe_url = "http://127.0.0.1:8899"
    for probe_path in ("/", "/api/status"):
        try:
            with urllib.request.urlopen(f"{probe_url}{probe_path}", timeout=1.5) as resp:
                if 200 <= getattr(resp, "status", 200) < 500:
                    return probe_url
        except urllib.error.HTTPError as exc:
            if 200 <= getattr(exc, "code", 500) < 500:
                return probe_url
        except Exception:
            continue
    return None


def discover_onlychat_token() -> str:
    env_tok = os.environ.get("ONLY_CHAT_FORAI_TOKEN", "").strip()
    if env_tok:
        return env_tok
    candidates = (
        Path.home() / ".my-codex/for-ai-connector.json",
        Path.home() / "Library/Containers/com.rogan.memosquare/Data/Library/Application Support/com.rogan.memosquare/Connector/connection.json",
        Path.home() / "Library/Application Support/For_AI/connection.json",
    )
    for conn_file in candidates:
        if not conn_file.exists():
            continue
        try:
            data = json.loads(conn_file.read_text(encoding="utf-8"))
            tok = str(data.get("token") or "").strip()
            is_temp_backoff = bool(data.get("rateLimitedBackoff") or (float(data.get("retryAt") or 0) > time.time() * 1000))
            if tok and (data.get("enabled") is not False or (data.get("paired") is True and is_temp_backoff)):
                return tok
        except Exception:
            continue
    return ""


def _resolve_mac_onlychat_app() -> Optional[Path]:
    candidates = [
        Path.home() / "Applications/Only Chat.app",
        Path("/Applications/Only Chat.app"),
    ]
    for p in candidates:
        if p.exists():
            return p
    return None


def _is_mac_onlychat_process_running() -> bool:
    if sys.platform != "darwin":
        return False
    try:
        res = subprocess.run(
            ["pgrep", "-f", r"Only Chat\.app/Contents/MacOS/OnlyChat"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=2,
            check=False,
        )
        return res.returncode == 0
    except Exception:
        return False


def ensure_onlychat_running(
    override_url: Optional[str] = None,
    boot_if_down: bool = False,
    wait_seconds: int = 20,
) -> Optional[str]:
    endpoint = discover_onlychat_endpoint(override_url)
    if endpoint or not boot_if_down:
        return endpoint
    if sys.platform == "darwin":
        if not _is_mac_onlychat_process_running():
            app_path = _resolve_mac_onlychat_app()
            if app_path:
                subprocess.Popen(
                    ["open", "-g", "-a", str(app_path)],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
    elif sys.platform.startswith("win"):
        local_app = os.environ.get("LOCALAPPDATA") or ""
        exe_cand = Path(local_app) / "Programs/OnlyChat/Only Chat.exe"
        if exe_cand.exists():
            subprocess.Popen([str(exe_cand)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    deadline = time.time() + max(1, wait_seconds)
    while time.time() < deadline:
        time.sleep(1.0)
        endpoint = discover_onlychat_endpoint(override_url)
        if endpoint:
            return endpoint
    return None


def _match_app_id_text(text: str) -> Optional[str]:
    lower = (text or "").lower()
    if (
        "3f 브라우저" in lower
        or "3f browser" in lower
        or "threef_browser" in lower
        or re.search(r"(?:^|[\s\[/:-])3f(?:$|[\s\]/:-])", lower)
    ):
        return "threef_browser"
    if (
        "focus fence" in lower
        or "focusfence" in lower
        or "focus_fence" in lower
        or re.search(r"(?:^|[\s\[/:-])ff(?:$|[\s\]/:-])", lower)
    ):
        return "focus_fence"
    if (
        "포모도로" in lower
        or "pomodoro" in lower
        or "pomdoro" in lower
        or "vintage pomodro" in lower
    ):
        return "pomodoro"
    if "aieb" in lower or "educational book" in lower or "디지털북" in lower:
        return "aieb"
    if "secom" in lower or "세콤" in lower:
        return "secom"
    if (
        "속기" in lower
        or "plover" in lower
        or "steno" in lower
        or "plover_steno" in lower
    ):
        return "plover_steno"
    if "detox" in lower or "디톡스" in lower:
        return "detox"
    if (
        "risesync" in lower
        or "라이즈싱크" in lower
        or "auto_alarm" in lower
        or "auto alarm" in lower
    ):
        return "risesync"
    if "수업 알리미" in lower or "everytime" in lower:
        return "everytime_reminder"
    if "errand_radar" in lower or "errand radar" in lower or "챙겨줘" in lower:
        return "errand_radar"
    if (
        "ai auto router" in lower
        or "only chat" in lower
        or "onlychat" in lower
        or "only_chat" in lower
    ):
        return "only_chat"
    if "for ai" in lower or "for_ai" in lower or "forai" in lower:
        return "for_ai"
    return None


def infer_app_id(title: str, body: str) -> str:
    combined = f"{title or ''}\n{body or ''}".lower()
    explicit = re.search(r"\[project:([a-z0-9_-]+)\]", combined)
    if explicit:
        slug = explicit.group(1)
        if slug in ("idea", "forai"):
            return "for_ai"
        return slug
    from_title = _match_app_id_text(title or "")
    if from_title:
        return from_title
    return _match_app_id_text(combined) or "for_ai"


_CHUNK_DIFF_PY = None
_CHUNK_DIFF_PY_LOAD_ATTEMPTED = False


def _load_chunk_diff_py():
    global _CHUNK_DIFF_PY, _CHUNK_DIFF_PY_LOAD_ATTEMPTED
    if _CHUNK_DIFF_PY_LOAD_ATTEMPTED:
        return _CHUNK_DIFF_PY
    _CHUNK_DIFF_PY_LOAD_ATTEMPTED = True
    bridge_dir = str(Path(__file__).resolve().parent)
    if bridge_dir not in sys.path:
        sys.path.insert(0, bridge_dir)
    try:
        import onlychat_chunk_diff_py  # type: ignore

        _CHUNK_DIFF_PY = onlychat_chunk_diff_py
    except Exception:
        _CHUNK_DIFF_PY = None
    return _CHUNK_DIFF_PY


def chunk_diff_rust_available() -> bool:
    return _load_chunk_diff_py() is not None


def _split_chunks_py(text: str, chunk_size: int = 1000) -> List[Dict[str, Any]]:
    raw = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    if not raw.strip():
        return []
    limit = max(200, min(4000, chunk_size))
    chunks: List[Dict[str, Any]] = []
    cursor = 0
    idx = 0
    while cursor < len(raw):
        end = min(len(raw), cursor + limit)
        if end < len(raw):
            sl = raw[cursor:end]
            h_idx = sl.rfind("\n#")
            p_idx = sl.rfind("\n\n")
            l_idx = sl.rfind("\n")
            if h_idx > int(limit * 0.45):
                end = cursor + h_idx
            elif p_idx > int(limit * 0.45):
                end = cursor + p_idx + 2
            elif l_idx > int(limit * 0.55):
                end = cursor + l_idx + 1
        part = raw[cursor:end]
        m = re.search(r"^\s{0,3}#{1,4}\s+(.+)$", part, re.MULTILINE)
        heading = (m.group(1) if m else part.strip().splitlines()[0] if part.strip() else "").strip()[:80]
        chunks.append({
            "index": idx,
            "start": cursor,
            "end": end,
            "heading": heading,
            "sha256": hashlib.sha256(part.encode("utf-8")).hexdigest(),
            "charCount": len(part),
            "preview": re.sub(r"\s+", " ", part).strip()[:120],
        })
        cursor = end
        idx += 1
    return chunks


def split_chunks(text: str, chunk_size: int = 1000) -> List[Dict[str, Any]]:
    mod = _load_chunk_diff_py()
    if mod is not None:
        try:
            return mod.split_chunks(text or "", max(200, min(4000, int(chunk_size))))
        except Exception:
            pass
    return _split_chunks_py(text, chunk_size)


def _diff_chunks_py(prev_chunks: List[Dict[str, Any]], body: str, now_ms: int) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]], int]:
    prev_by_idx = {int(c.get("index", -1)): c for c in prev_chunks if isinstance(c, dict)}
    prev_by_hash = {c.get("sha256"): c for c in prev_chunks if isinstance(c, dict) and c.get("sha256")}
    new_raw = _split_chunks_py(body)
    updated: List[Dict[str, Any]] = []
    changed: List[Dict[str, Any]] = []
    delta = 0

    for c in new_raw:
        same_pos = prev_by_idx.get(c["index"])
        matched = same_pos if (same_pos and same_pos.get("sha256") == c["sha256"]) else prev_by_hash.get(c["sha256"])
        if matched:
            updated.append({**c, "status": "unchanged", "updatedAt": matched.get("updatedAt") or now_ms})
        else:
            prev_len = int(same_pos.get("charCount", 0)) if same_pos else 0
            delta += abs(c["charCount"] - prev_len) or c["charCount"]
            entry = {**c, "status": "modified" if same_pos else "added", "updatedAt": now_ms}
            updated.append(entry)
            changed.append(entry)

    if len(prev_chunks) > len(new_raw):
        for old in prev_chunks[len(new_raw):]:
            delta += int(old.get("charCount", 0))
    return updated, changed, delta


def diff_chunks(prev_chunks: List[Dict[str, Any]], body: str, now_ms: int) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]], int]:
    mod = _load_chunk_diff_py()
    if mod is not None:
        try:
            safe_prev = [c for c in (prev_chunks or []) if isinstance(c, dict)]
            return mod.diff_chunks(safe_prev, body or "", int(now_ms))
        except Exception:
            pass
    return _diff_chunks_py(prev_chunks, body, now_ms)


def load_state(path: Path) -> Dict[str, Any]:
    if not path.exists():
        return {"schemaVersion": 2, "lastRevision": None, "notes": {}, "ackedHandoffs": []}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        if isinstance(data, dict):
            data.setdefault("schemaVersion", 2)
            data.setdefault("lastRevision", None)
            data.setdefault("notes", {})
            data.setdefault("ackedHandoffs", [])
            return data
    except Exception:
        pass
    return {"schemaVersion": 2, "lastRevision": None, "notes": {}, "ackedHandoffs": []}


def save_state(path: Path, state: Dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(path)


_STATUS_FOOTER_LINE_RE = re.compile(r"^\s*\[Auto FOR AI 상태\].*$")
_CHECKED_BOX_LINE_RE = re.compile(r"^\s*[-*]\s*\[[xX]\].*$")
_UNCHECKED_BOX_LINE_RE = re.compile(r"^\s*[-*]\s*\[\s\]\s*\S+")
_URGENT_PRIORITY_RE = re.compile(
    r"(?:\[\s*(?:긴급|1순위|P0|URGENT|EMERGENCY|EMERGENY|CRITICAL)\s*\]|\b(?:URGENT|EMERGENCY|EMERGENY|CRITICAL|P0)\b|긴급)",
    re.IGNORECASE,
)


def _is_urgent_note(title: str, body: str) -> bool:
    sample = f"{title or ''}\n{(body or '')[:2000]}"
    return bool(_URGENT_PRIORITY_RE.search(sample))
_EXPLICIT_TRIGGERS = ("ㄱㄱ", "#run", "[run]", "!run")
_ACTION_HINTS_RE = re.compile(
    r"(해줘|해주|해줄|구현|수정|추가|고쳐|버그|오류|에러|연동|동기화|빌드|배포|적용|만들|요청|필요|할것|부팅|감지|"
    r"fix|add|implement|update|remove|bug|error|build|sync|deploy|todo|check|please|\?)",
    re.IGNORECASE,
)


_STAGE1_PRESENT_RE = re.compile(r"<!--\s*for_ai_stage1_structured:v1\b[^>]*-->", re.I)
_STAGE1_RAW_CUTOFF_RE = re.compile(r"(?:^|\n)---\s*\n+##\s*📝\s*원문[^\n]*[\s\S]*$", re.M)
_STAGE1_RAW_HEADER_ONLY_RE = re.compile(r"(?:^|\n)##\s*📝\s*원문[^\n]*[\s\S]*$", re.M)


def _is_mac_platform(plat: str) -> bool:
    return (plat or "").strip().lower() in ("mac", "darwin", "macos")


def _has_stage1_mac_or_ios_unchecked(body: str) -> bool:
    if not body or not _STAGE1_PRESENT_RE.search(body):
        return False
    local_body = _extract_local_os_stage1_body(body, is_mac=True)
    return bool(re.search(r"^\s*[-*]\s*\[\s\]\s+\S", local_body, re.M))


_BUG_REPORT_RE = re.compile(
    r"(?:버그|오류|에러|크래시|먹통|안\s*됨|안\s*돼|실패|예외|스택|트레이스|"
    r"\bbug\b|\berror\b|\bcrash\b|\bexception\b|\btraceback\b|\bfail(?:ed|ure)?\b|\bfix\b)",
    re.IGNORECASE,
)


def _is_bug_report_note(title: str, body: str) -> bool:
    sample = f"{title or ''}\n{(body or '')[:2000]}"
    return bool(_BUG_REPORT_RE.search(sample))


_INLINE_IMG_LINE_RE = re.compile(r"^!\[([^\]]*)\]\(([^)]+)\)$")
_INLINE_IMG_ANY_RE = re.compile(r"!\[([^\]]*)\]\(([^)]+)\)")
_BLOCK_HEADER_RE = re.compile(r"^\s*<!--\s*for_ai_block:([A-Za-z0-9_-]+)\s*-->\s*$", re.I)
_IMG_EXTENSIONS = (".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic", ".bmp", ".tif", ".tiff")


def _extract_local_os_stage1_body(body: str, is_mac: bool, *, max_tasks: Optional[int] = None) -> str:
    """Filter Stage 1 structured notes to only local OS unchecked tasks, preserving
    immediately-following/inline images belonging to kept tasks."""
    if not body or not _STAGE1_PRESENT_RE.search(body):
        return body
    cleaned = _STAGE1_RAW_CUTOFF_RE.sub("", body)
    cleaned = _STAGE1_RAW_HEADER_ONLY_RE.sub("", cleaned)

    exclude_markers = (
        ("## 🖥️ Windows 할 일", "[Windows]")
        if is_mac
        else ("## 🍎 Mac 할 일", "[Mac]", "## 📱 iOS 할 일", "[iOS]")
    )
    header_lines: List[str] = []
    # Each task group is [task_line, optional_following_img_lines...]
    sections: List[Tuple[str, List[List[str]]]] = []
    current_heading: Optional[str] = None
    current_tasks: List[List[str]] = []
    skipping_section = False
    last_task_kept = False
    for ln in cleaned.splitlines():
        stripped = ln.strip()
        if not stripped or stripped.startswith("<!--") or stripped == "---":
            last_task_kept = False
            continue
        if stripped.startswith("## "):
            if current_heading is not None and current_tasks:
                sections.append((current_heading, current_tasks))
            current_tasks = []
            last_task_kept = False
            if any(tok in stripped for tok in exclude_markers):
                current_heading = None
                skipping_section = True
                continue
            current_heading = stripped
            skipping_section = False
            continue
        if skipping_section:
            continue
        if current_heading is None:
            if stripped.startswith("# ") or stripped.startswith("- **대상 앱**"):
                header_lines.append(stripped)
            continue
        if re.match(r"^[-*]\s*\[[xX]\]", stripped):
            last_task_kept = False
            continue
        if re.match(r"^[-*]\s*\[\s\]\s+\S", stripped):
            current_tasks.append([stripped])
            last_task_kept = True
            continue
        if _INLINE_IMG_LINE_RE.match(stripped) and last_task_kept and current_tasks:
            current_tasks[-1].append(stripped)
    if current_heading is not None and current_tasks:
        sections.append((current_heading, current_tasks))

    if sections:
        total_tasks = sum(len(tasks) for _, tasks in sections)
        out_lines = list(header_lines)
        remaining = max_tasks if (max_tasks is not None and max_tasks > 0) else None
        for heading, tasks in sections:
            if remaining is not None and remaining <= 0:
                break
            chosen = tasks if remaining is None else tasks[:remaining]
            if chosen:
                out_lines.append(heading)
                for group in chosen:
                    out_lines.extend(group)
            if remaining is not None:
                remaining -= len(chosen)
        if max_tasks is not None and total_tasks > max_tasks:
            out_lines.append(f"(미완료 전체 {total_tasks}건 중 우선 {max_tasks}건만 전달)")
        return "\n".join(out_lines).strip()
    return "\n".join(header_lines).strip() or cleaned.strip()


def _resolve_local_attachment_path(
    ref: str,
    note: Dict[str, Any],
    extra_search_dirs: Optional[List[Path]] = None,
) -> Optional[str]:
    clean_ref = (ref or "").strip()
    if not clean_ref:
        return None
    p = Path(clean_ref)
    if p.suffix.lower() not in _IMG_EXTENSIONS:
        return None
    base = p.name or clean_ref

    for raw_p in (note.get("imagePaths") or []):
        s = str(raw_p or "").strip()
        if not s:
            continue
        sp = Path(s)
        if (s == clean_ref or sp.name == base) and sp.is_file():
            return str(sp)

    for att in (note.get("attachments") or []):
        if not isinstance(att, dict):
            continue
        lp = str(att.get("localPath") or "").strip()
        name = str(att.get("name") or "").strip()
        if lp and (lp == clean_ref or Path(lp).name == base or name == base) and Path(lp).is_file():
            return lp

    search_dirs: List[Path] = list(extra_search_dirs or [])
    if not search_dirs:
        home = Path.home()
        for pat in (
            "Library/Containers/com.rogan.memosquare/Data/Library/Application Support/com.rogan.memosquare/for_ai_attachments",
            "Library/Containers/com.example.appDeleteAssistant/Data/Library/Application Support/com.example.app_delete_assistant/for_ai_attachments",
            "Library/Application Support/com.rogan.memosquare/for_ai_attachments",
            "Library/Application Support/For_AI/for_ai_attachments",
        ):
            cand_dir = home / pat
            if cand_dir.is_dir():
                search_dirs.append(cand_dir)

    for d in search_dirs:
        cand = d / base
        if cand.is_file():
            return str(cand)
    if p.is_absolute() and p.is_file():
        try:
            resolved = p.resolve(strict=True)
            for directory in search_dirs:
                try:
                    resolved.relative_to(directory.resolve(strict=True))
                    return str(resolved)
                except (OSError, ValueError):
                    continue
        except OSError:
            pass
    return None


def _norm_ctx_line(line: str) -> str:
    s = re.sub(r"^[-*]\s*\[[ xX]\]\s*", "", (line or "").strip())
    s = _INLINE_IMG_ANY_RE.sub("", s)
    return re.sub(r"\s+", " ", s).strip().lower()


def _line_matches_selected(norm_line: str, selected_norms: List[str]) -> bool:
    if len(norm_line) < 4:
        return False
    for sn in selected_norms:
        if not sn:
            continue
        if norm_line in sn or sn in norm_line:
            return True
    return False


def _extract_contextual_images(
    raw_body: str,
    selected_body: str,
    note: Dict[str, Any],
    *,
    extra_search_dirs: Optional[List[Path]] = None,
) -> List[Dict[str, str]]:
    """Collect image references relevant to [selected_body] from:
    1) inline ![label](ref) inside selected_body itself,
    2) the same <!-- for_ai_block:... --> block as any matched line,
    3) 1-2 lines adjacent (directly below or above) matched lines in raw_body,
    4) unreferenced note imagePaths/attachments as fallback when note has no inline refs."""
    norm_body = (raw_body or "").replace("\r\n", "\n").replace("\r", "\n")
    selected_norms = [
        _norm_ctx_line(ln)
        for ln in (selected_body or "").splitlines()
        if ln.strip() and not ln.strip().startswith("#") and not ln.strip().startswith("<!--")
    ]
    selected_norms = [x for x in selected_norms if len(x) >= 4]

    collected: List[Tuple[str, str, str]] = []  # (ref, label, context_line)
    seen_refs = set()

    def _add(ref: str, label: str, ctx: str) -> None:
        r = ref.strip()
        if not r or r in seen_refs:
            return
        seen_refs.add(r)
        collected.append((r, (label or "사진").strip(), (ctx or "").strip()))

    # 1) Direct inline images in selected_body
    last_sel_ctx = ""
    for ln in (selected_body or "").splitlines():
        stripped = ln.strip()
        imgs = list(_INLINE_IMG_ANY_RE.finditer(stripped))
        if imgs:
            for m in imgs:
                _add(m.group(2), m.group(1), last_sel_ctx or stripped)
        elif stripped and not stripped.startswith("<!--"):
            last_sel_ctx = re.sub(r"^[-*]\s*\[[ xX]\]\s*", "", stripped)[:120]

    # 2) Same Notion-style <!-- for_ai_block:... --> block in raw_body
    raw_lines = norm_body.splitlines()
    blocks: List[List[str]] = []
    cur_blk: List[str] = []
    has_block_markers = any(_BLOCK_HEADER_RE.match(l) for l in raw_lines)
    if has_block_markers:
        for ln in raw_lines:
            if _BLOCK_HEADER_RE.match(ln):
                if cur_blk:
                    blocks.append(cur_blk)
                cur_blk = []
            else:
                cur_blk.append(ln)
        if cur_blk:
            blocks.append(cur_blk)
        for blk in blocks:
            text_lines = [l.strip() for l in blk if l.strip() and not _INLINE_IMG_LINE_RE.match(l.strip())]
            blk_matched = any(_line_matches_selected(_norm_ctx_line(tl), selected_norms) for tl in text_lines)
            if blk_matched or not selected_norms:
                ctx_label = text_lines[0][:120] if text_lines else ""
                for bl in blk:
                    for m in _INLINE_IMG_ANY_RE.finditer(bl):
                        _add(m.group(2), m.group(1), ctx_label)

    # 3) Proximity scan in raw_body (image on same line, 1-2 lines below, or 1 line above matched text)
    for i, ln in enumerate(raw_lines):
        stripped = ln.strip()
        if not stripped:
            continue
        if not _line_matches_selected(_norm_ctx_line(stripped), selected_norms):
            continue
        ctx_short = re.sub(r"^[-*]\s*\[[ xX]\]\s*", "", _INLINE_IMG_ANY_RE.sub("", stripped)).strip()[:120]
        # Same line
        for m in _INLINE_IMG_ANY_RE.finditer(stripped):
            _add(m.group(2), m.group(1), ctx_short)
        # Up to 3 lines below within same block/paragraph (allowing multiple photos under one request line)
        j = i + 1
        while j < len(raw_lines) and j <= i + 4:
            nxt = raw_lines[j].strip()
            if not nxt:
                # Allow 1 blank line only if immediately followed by an image
                if j + 1 < len(raw_lines) and _INLINE_IMG_LINE_RE.match(raw_lines[j + 1].strip()):
                    j += 1
                    continue
                break
            if nxt.startswith("---") or nxt.startswith("##") or _BLOCK_HEADER_RE.match(nxt) or re.match(r"^[-*]\s*\[[ xX]\]", nxt):
                break
            imgs = list(_INLINE_IMG_ANY_RE.finditer(nxt))
            if imgs:
                for m in imgs:
                    _add(m.group(2), m.group(1), ctx_short)
                j += 1
                continue
            break
        # 1 line immediately above (only if it's a pure image caption right before the request)
        if i > 0:
            prev = raw_lines[i - 1].strip()
            if _INLINE_IMG_LINE_RE.match(prev):
                for m in _INLINE_IMG_ANY_RE.finditer(prev):
                    _add(m.group(2), m.group(1), ctx_short)

    # 4) Fallback to unreferenced image attachments/imagePaths only if no inline image was matched in raw_body
    any_inline_in_raw = bool(_INLINE_IMG_ANY_RE.search(norm_body))
    if not collected and not any_inline_in_raw:
        for raw_p in (note.get("imagePaths") or []):
            s = str(raw_p or "").strip()
            if s and Path(s).suffix.lower() in _IMG_EXTENSIONS:
                _add(s, "첨부 이미지", str(note.get("title") or "")[:120])
        for att in (note.get("attachments") or []):
            if not isinstance(att, dict):
                continue
            name = str(att.get("name") or "")
            mime = str(att.get("mimeType") or "").lower()
            if mime.startswith("image/") or Path(name).suffix.lower() in _IMG_EXTENSIONS:
                _add(att.get("localPath") or name, name or "첨부 이미지", str(note.get("title") or "")[:120])

    att_by_name = {}
    for att in (note.get("attachments") or []):
        if isinstance(att, dict) and att.get("name"):
            att_by_name[str(att["name"]).strip()] = att

    resolved_items: List[Dict[str, str]] = []
    for ref, label, ctx in collected[:8]:
        local_path = _resolve_local_attachment_path(ref, note, extra_search_dirs=extra_search_dirs)
        base = Path(ref).name or ref
        att_meta = att_by_name.get(base) or att_by_name.get(ref) or {}
        item: Dict[str, str] = {
            "ref": ref,
            "label": label,
            "contextLine": ctx,
        }
        if local_path:
            item["localPath"] = local_path
        if att_meta.get("driveFileId"):
            item["driveFileId"] = str(att_meta["driveFileId"])
        if att_meta.get("blobId"):
            item["blobId"] = str(att_meta["blobId"])
        resolved_items.append(item)
    return resolved_items


def _parse_iso_ms(raw: Any) -> Optional[int]:
    s = str(raw or "").strip()
    if not s:
        return None
    try:
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        return int(datetime.fromisoformat(s).timestamp() * 1000)
    except Exception:
        return None


_STAGE1_END_TAG_RE = re.compile(r"<!--\s*for_ai_stage1_end\s*-->", re.I)


def _strip_footer_keep_stage1(text: str) -> str:
    raw = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    try:
        return _load_stage1_module().strip_transient_footers(raw)
    except Exception:
        return raw.strip()


def _strip_transient_for_diff(text: str, *, preserve_os_status: bool = False) -> str:
    raw = (text or "").replace("\r\n", "\n").replace("\r", "\n")
    status_tags: List[str] = []
    if preserve_os_status:
        os_match = _OS_STATUS_RE.search(raw)
        if os_match:
            status_tags.append(os_match.group(0))
        auto_status_match = re.search(r"^\s*\[Auto FOR AI 상태\][^\n]*", raw, re.M)
        if auto_status_match:
            status_tags.append(auto_status_match.group(0).strip())
    cleaned = _strip_footer_keep_stage1(raw)
    cleaned = _STAGE1_PRESENT_RE.sub("", cleaned)
    cleaned = _STAGE1_END_TAG_RE.sub("", cleaned)
    cleaned = re.sub(r"^\s*\[Auto FOR AI 상태\][^\n]*", "", cleaned, flags=re.M)
    cleaned = re.sub(r"\n{3,}", "\n\n", cleaned).strip()
    if status_tags:
        header = "\n".join(status_tags)
        return f"{header}\n{cleaned}" if cleaned else header
    return cleaned


def _is_noise_status_handoff(handoff: Dict[str, Any]) -> bool:
    """
    Returns True only if the handoff is an empty loopback or non-actionable status echo.
    Cross-platform handoffs (e.g. windows -> mac) with instructions are NEVER noise.
    """
    if not handoff or not isinstance(handoff, dict):
        return True
    instructions = str(handoff.get("instructions") or "").strip()
    if not instructions:
        return True
    src = str(handoff.get("sourcePlatform") or "").strip().lower()
    tgt = str(handoff.get("targetPlatform") or "").strip().lower()
    plat = current_platform()
    plat_aliases = ("mac", "darwin", "macos", "any") if plat in ("mac", "darwin", "macos") else (plat, "any")
    # Loopback handoffs generated by this platform for this platform without explicit target are noise
    if src in plat_aliases and tgt in plat_aliases and not handoff.get("explicitTarget"):
        return True
    return False


def _normalize_lines_for_diff(text: str) -> List[str]:
    norm_text = _OS_STATUS_RE.sub("", _strip_transient_for_diff(text, preserve_os_status=False))
    lines: List[str] = []
    for raw_line in norm_text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if _STATUS_FOOTER_LINE_RE.match(line) or _CHECKED_BOX_LINE_RE.match(line):
            continue
        lines.append(re.sub(r"\s+", " ", line))
    return lines


def has_explicit_trigger(lines: List[str]) -> bool:
    joined = "\n".join(lines).lower()
    return any(tok in joined for tok in _EXPLICIT_TRIGGERS)


def _line_is_actionable(line: str) -> bool:
    if _UNCHECKED_BOX_LINE_RE.match(line):
        return True
    lower = line.lower()
    if any(tok in lower for tok in _EXPLICIT_TRIGGERS):
        return True
    without_urls = re.sub(r"https?://\S+", "", line).strip()
    without_markup = re.sub(r"^#{1,6}\s*|[-=_*`~>\[\]()!.,:;|/\\]+", " ", without_urls).strip()
    if not without_markup:
        return False
    if _ACTION_HINTS_RE.search(without_urls):
        return True
    return len(re.sub(r"\s+", "", without_markup)) >= 25


def detect_new_actionable_lines(
    prev_body: str,
    new_body: str,
    min_chars: int = 15,
) -> Optional[Dict[str, Any]]:
    prev_counts = Counter(_normalize_lines_for_diff(prev_body))
    added_lines: List[str] = []
    for line in _normalize_lines_for_diff(new_body):
        if prev_counts.get(line, 0) > 0:
            prev_counts[line] -= 1
        else:
            added_lines.append(line)

    if not added_lines:
        return None

    immediate = has_explicit_trigger(added_lines)
    total_added_chars = sum(len(l) for l in added_lines)
    if total_added_chars < min_chars and not immediate:
        return None

    if not immediate and not any(_line_is_actionable(l) for l in added_lines):
        return None

    return {
        "addedLines": added_lines,
        "addedChars": total_added_chars,
        "immediate": immediate,
    }


def collect_candidates(
    notes_resp: Dict[str, Any],
    handoffs_resp: Dict[str, Any],
    state: Dict[str, Any],
    min_chars: int = 15,
    remote_peer_handoffs: Optional[List[Dict[str, Any]]] = None,
    idle_seconds: int = 180,
    now_ms: Optional[int] = None,
    include_initial: bool = True,
    max_batch: int = 5,
    out_meta: Optional[Dict[str, Any]] = None,
    provider_ready: Optional[bool] = None,
) -> Tuple[List[Dict[str, Any]], Dict[str, List[Dict[str, Any]]]]:
    if now_ms is None:
        now_ms = int(time.time() * 1000)
    plat = current_platform()
    plat_aliases = ("mac", "darwin", "macos", "any") if plat in ("mac", "darwin", "macos") else (plat, "any")
    handoff_items: List[Dict[str, Any]] = []
    note_items: List[Dict[str, Any]] = []
    pending_snapshots: Dict[str, List[Dict[str, Any]]] = {}
    baseline_updates: Dict[str, Dict[str, Any]] = {}
    pending_updates: Dict[str, Dict[str, Any]] = {}
    cleared_pending_ids: List[str] = []
    transient_retries_by_note: Dict[str, int] = {}
    inbox_entries = _load_inbox_entries()
    inbox_statuses = _load_inbox_statuses()
    acked_handoffs = set(state.get("ackedHandoffs") or [])
    handoff_meta = state.get("handoffMeta") or {}

    for h in handoffs_resp.get("handoffs") or []:
        hid = str(h.get("id") or "").strip()
        status = str(h.get("status") or "pending")
        if not hid or status not in ("pending", "in_progress") or _is_noise_status_handoff(h):
            continue
        hm = handoff_meta.get(hid) or {}
        h_retry = int(hm.get("retryCount") or 0)
        h_transient_retry = int(hm.get("transientRetryCount") or 0)
        h_key = str(hm.get("lastFeedbackKey") or "") or _ingest_inbox_key(f"hof-{hid}")
        h_retry_meta: Dict[str, Any] = {}
        h_ib, h_pre_fix = _effective_inbox_status(
            h_key,
            inbox_statuses,
            inbox_entries,
            now_ms=now_ms,
            transient_retry_count=h_transient_retry,
            synced_at_ms=hm.get("syncedAt"),
            out_retry_meta=h_retry_meta,
            provider_ready=provider_ready,
        )
        eff_h_retry = 0 if h_pre_fix else h_retry
        h_consumes_budget = bool(h_retry_meta.get("consumesRetryBudget", True))
        is_recoverable_handoff = (
            (hid in acked_handoffs)
            and (h_ib == "interrupted")
            and ((not h_consumes_budget) or (eff_h_retry < 5))
        )
        if hid in acked_handoffs and not is_recoverable_handoff:
            continue
        instructions = str(h.get("instructions") or "").strip()
        if not instructions:
            continue
        src_os = str(h.get("sourcePlatform") or "mac")
        tgt_os = (str(h.get("targetPlatform") or plat).strip().lower()) or plat
        raw_proj = str(h.get("project") or "").strip()
        app_id = (
            raw_proj
            if (raw_proj and raw_proj != "general")
            else infer_app_id(str(h.get("title") or ""), instructions)
        )
        if tgt_os not in plat_aliases:
            if remote_peer_handoffs is not None:
                remote_peer_handoffs.append({
                    "id": hid,
                    "title": str(h.get("title") or hid)[:180],
                    "appId": app_id[:120],
                    "sourceOs": src_os[:32],
                    "targetOs": tgt_os[:32],
                    "status": status,
                })
            continue
        if is_recoverable_handoff:
            hof_item_id, _ = _next_unused_retry_id(f"hof-{hid}", eff_h_retry + 1, inbox_statuses)
        else:
            hof_item_id = f"hof-{hid}"
        handoff_items.append({
            "id": hof_item_id,
            "noteId": str(h.get("noteId") or f"hof-{hid}")[:120],
            "title": str(h.get("title") or hid)[:180],
            "appId": app_id[:120],
            "text": instructions[:12000],
            "sourceOs": src_os[:32],
            "targetOs": tgt_os[:32],
            "parityStatus": "pending",
            "explicitSend": True,
            "createdAt": now_ms,
            "updatedAt": now_ms,
        })

    note_state = state.get("notes") or {}
    for n in notes_resp.get("notes") or []:
        nid = str(n.get("id") or "").strip()
        body = str(n.get("body") or "").strip()
        title_str = str(n.get("title") or nid)
        if not nid or not body:
            continue
        prev = note_state.get(nid) or {}
        dispatched_hash = prev.get("dispatchedHash")
        body_hash = hashlib.sha256(body.encode("utf-8")).hexdigest()
        already_dispatched_same_hash = dispatched_hash == body_hash
        prev_body = str(prev.get("lastBody") or "")
        clean_body = _strip_transient_for_diff(body, preserve_os_status=True)
        clean_prev_body = _strip_transient_for_diff(prev_body, preserve_os_status=True) if prev_body else ""

        updated_chunks, changed_chunks, _delta = diff_chunks(prev.get("chunks") or [], clean_body or body, now_ms)

        if not include_initial and dispatched_hash is None:
            baseline_updates[nid] = {
                "bodyHash": body_hash,
                "dispatchedHash": body_hash,
                "lastBody": body,
                "chunks": updated_chunks,
                "syncedAt": now_ms,
            }
            continue

        default_item_id = f"note-{nid}-{body_hash[:10]}"
        prev_disp_key = _ingest_inbox_key(f"note-{nid}-{str(dispatched_hash or '')[:10]}") if dispatched_hash else ""
        lookup_key = str(prev.get("lastFeedbackKey") or "") or (prev_disp_key if prev_disp_key in inbox_statuses else "") or _ingest_inbox_key(default_item_id)
        is_stage1_mac_todo = _is_mac_platform(plat) and _has_stage1_mac_or_ios_unchecked(body)
        prev_transient = int(prev.get("transientRetryCount") or 0)
        retry_meta: Dict[str, Any] = {}
        raw_inbox_status, is_pre_fix = _effective_inbox_status(
            lookup_key,
            inbox_statuses,
            inbox_entries,
            now_ms=now_ms,
            transient_retry_count=prev_transient,
            synced_at_ms=prev.get("syncedAt"),
            is_stage1_mac_todo=is_stage1_mac_todo,
            out_retry_meta=retry_meta,
            provider_ready=provider_ready,
        )
        retry_count = 0 if is_pre_fix else int(prev.get("retryCount") or 0)
        eff_transient_retry = 0 if is_pre_fix else prev_transient
        last_inbox_status = "" if (raw_inbox_status == "interrupted" and retry_count >= 30) else raw_inbox_status
        never_ingested = (
            already_dispatched_same_hash
            and not str(prev.get("lastFeedbackKey") or "")
            and (lookup_key not in inbox_statuses)
            and (prev.get("skippedHash") != body_hash)
        )

        pending = prev.get("pendingCandidate") or {}
        note_updated_ms = _parse_iso_ms(n.get("updatedAt"))
        if pending.get("candidateHash") == body_hash:
            last_changed_ms = int(pending.get("lastChangedAtMs") or now_ms)
            first_seen_ms = int(pending.get("firstSeenAtMs") or last_changed_ms)
        else:
            fallback_ms = (
                min(int(prev.get("syncedAt") or now_ms), now_ms)
                if never_ingested
                else now_ms
            )
            last_changed_ms = (
                note_updated_ms
                if (note_updated_ms is not None and note_updated_ms <= now_ms)
                else fallback_ms
            )
            first_seen_ms = last_changed_ms if never_ingested else now_ms

        if is_human_guided_ready_note(body) and not has_human_confirm_after_stage1(body):
            baseline_updates[nid] = {
                "humanGuidedReady": True,
                "bodyHash": body_hash,
                "dispatchedHash": body_hash,
                "lastBody": body,
                "chunks": updated_chunks,
                "skippedHash": body_hash,
                "syncedAt": now_ms,
            }
            continue

        idle_elapsed_ms = max(0, now_ms - last_changed_ms)
        rust_res = evaluate_note_work_rust(
            title=title_str,
            prev_body="" if never_ingested else clean_prev_body,
            new_body=clean_body or body,
            platform=plat,
            already_dispatched_same_hash=already_dispatched_same_hash and not never_ingested,
            last_inbox_status=last_inbox_status,
            idle_elapsed_ms=idle_elapsed_ms,
            idle_threshold_ms=max(0, int(idle_seconds)) * 1000,
        )

        next_retry = 0
        if rust_res is not None:
            decision = str(rust_res.get("decision") or "skip")
            reason = str(rust_res.get("reason") or "")
            dual_status = (
                evaluate_dual_os_status(title_str, body)
                if _OS_STATUS_RE.search(body)
                else _dual_status_from_category(str(rust_res.get("dualOsStatus") or "both_pending"))
            )
            added_lines = [str(x) for x in (rust_res.get("addedLines") or [])]
            added_chars = sum(len(x) for x in added_lines)
            actionable = {
                "addedLines": added_lines,
                "addedChars": added_chars,
                "immediate": int(rust_res.get("remainingMs") or 0) == 0 and idle_elapsed_ms < (idle_seconds * 1000),
            }
            if decision == "skip":
                if already_dispatched_same_hash and not never_ingested:
                    if prev.get("pendingCandidate"):
                        cleared_pending_ids.append(nid)
                else:
                    preserved_key = str(prev.get("lastFeedbackKey") or "") or (lookup_key if lookup_key in inbox_statuses else "")
                    baseline_updates[nid] = {
                        "bodyHash": body_hash,
                        "dispatchedHash": body_hash,
                        "lastBody": body,
                        "chunks": updated_chunks,
                        "skippedHash": body_hash,
                        **({"lastFeedbackKey": preserved_key} if preserved_key else {}),
                        **({"retryCount": retry_count} if prev.get("retryCount") else {}),
                        **({"transientRetryCount": eff_transient_retry} if eff_transient_retry else {}),
                        "syncedAt": int(prev.get("syncedAt") or now_ms) if preserved_key else now_ms,
                    }
                continue
            if decision == "wait_idle":
                pending_updates[nid] = {
                    "candidateHash": body_hash,
                    "firstSeenAtMs": first_seen_ms,
                    "lastChangedAtMs": last_changed_ms,
                    "addedChars": added_chars,
                }
                continue
            resolved_app_id = str(rust_res.get("appId") or "") or infer_app_id(title_str, body)
            target_prio = -1 if _is_urgent_note(title_str, body) else int(rust_res.get("priority") if rust_res.get("priority") is not None else 1)
            if reason in ("recover_stalled_dispatch", "recover_interrupted_dispatch"):
                item_id, next_retry = _next_unused_retry_id(default_item_id, retry_count + 1, inbox_statuses)
                orig_ib_st = str((inbox_entries.get(lookup_key) or {}).get("status") or "").lower()
                consumes_budget = retry_meta.get("consumesRetryBudget")
                if is_pre_fix or not already_dispatched_same_hash:
                    next_transient_retry = 0
                elif consumes_budget is False:
                    next_transient_retry = eff_transient_retry
                elif orig_ib_st in ("blocked", "failed"):
                    next_transient_retry = eff_transient_retry + 1
                else:
                    next_transient_retry = eff_transient_retry
            else:
                next_retry = 0
                next_transient_retry = 0
                item_id = default_item_id
        else:
            if already_dispatched_same_hash and not never_ingested:
                if prev.get("pendingCandidate"):
                    cleared_pending_ids.append(nid)
                continue
            dual_status = evaluate_dual_os_status(title_str, body)
            os_already_done = (
                dual_status["macDone"]
                if _is_mac_platform(plat)
                else (dual_status["windowsDone"] if plat.startswith("win") else False)
            )
            if os_already_done:
                baseline_updates[nid] = {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": updated_chunks,
                    "skippedHash": body_hash,
                    "syncedAt": now_ms,
                }
                continue
            actionable = detect_new_actionable_lines(
                clean_prev_body if (dispatched_hash is not None and not never_ingested) else "",
                clean_body or body,
                min_chars=min_chars,
            )
            if not actionable:
                baseline_updates[nid] = {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": updated_chunks,
                    "skippedHash": body_hash,
                    "syncedAt": now_ms,
                }
                continue
            idle_ready = actionable["immediate"] or idle_seconds <= 0 or idle_elapsed_ms >= (idle_seconds * 1000)
            if not idle_ready:
                pending_updates[nid] = {
                    "candidateHash": body_hash,
                    "firstSeenAtMs": first_seen_ms,
                    "lastChangedAtMs": last_changed_ms,
                    "addedChars": actionable["addedChars"],
                }
                continue
            reason = "backlog" if (dispatched_hash is None or never_ingested) else "new_requirement"
            resolved_app_id = infer_app_id(title_str, body)
            if _is_urgent_note(title_str, body):
                target_prio = -1
            else:
                target_prio = 0 if (
                    (_is_mac_platform(plat) and dual_status["category"] == "mac_todo")
                    or (plat.startswith("win") and dual_status["category"] == "windows_todo")
                ) else 1
            item_id = default_item_id
            next_transient_retry = 0

        transient_retries_by_note[nid] = next_transient_retry
        pending_snapshots[nid] = updated_chunks
        src_os = str(n.get("lastModifiedByPlatform") or plat)[:32]
        summary_line = ", ".join(
            f"§{c['index'] + 1}({c['start']}-{c['end']} {c['status']})" for c in changed_chunks[:6]
        )
        is_mac_plat = _is_mac_platform(plat)
        has_stage1_marker = bool(_STAGE1_PRESENT_RE.search(body))
        is_bug_note = _is_bug_report_note(title_str, body)
        dispatch_body = _extract_local_os_stage1_body(
            _strip_footer_keep_stage1(body),
            is_mac_plat,
            max_tasks=None if is_bug_note else 3,
        )
        added_preview = "" if has_stage1_marker else "\n".join(actionable["addedLines"][:20])
        is_backlog = (dispatched_hash is None) or never_ingested
        has_checklist = bool(re.search(r"^\s*[-*]\s*\[[ xX]\]", dispatch_body, re.MULTILINE))
        project_line = f"[대상 프로젝트] {resolved_app_id}"
        if reason in ("recover_stalled_dispatch", "recover_interrupted_dispatch"):
            prefix_tag = f"[중단 작업 자동 복구 재시도 #{next_retry}]\n{project_line}"
        elif not has_checklist:
            structuring_guide = (
                "[원문 보존 · 1회 구조화 후 순차 실행]\n"
                "아래 해야 할 핵심 내용만 바로 실행하세요(완료/중복 내용은 제외됨)."
            )
            prefix_tag = (
                f"[미완료 백로그 · Win✓ Mac 할일]\n{project_line}\n{structuring_guide}"
                if (is_backlog and dual_status["category"] == "mac_todo")
                else (f"[미완료 백로그]\n{project_line}\n{structuring_guide}" if is_backlog else f"[신규 추가 요구]\n{project_line}\n{structuring_guide}")
            )
        else:
            prefix_tag = (
                f"[미완료 백로그 · Win✓ Mac 할일]\n{project_line}"
                if (is_backlog and dual_status["category"] == "mac_todo")
                else (f"[미완료 백로그]\n{project_line}" if is_backlog else f"[신규 추가 요구]\n{project_line}")
            )
        if has_stage1_marker or has_checklist:
            focused_body = dispatch_body
        elif added_preview:
            focused_body = added_preview
        else:
            seen_lines = set()
            deduped = []
            for ln in dispatch_body.splitlines():
                s = ln.strip()
                if not s or re.match(r"^[-*]\s*\[[xX]\]", s):
                    continue
                if s not in seen_lines:
                    seen_lines.add(s)
                    deduped.append(s)
            focused_body = "\n".join(deduped)[:4000]
        ctx_images = _extract_contextual_images(body, focused_body, n)
        image_section = ""
        if ctx_images:
            img_lines = [f"[관련 첨부 이미지 ({len(ctx_images)}장 · 요청 블록/인접 맥락)]"]
            for idx, im in enumerate(ctx_images, 1):
                loc = im.get("localPath") or im.get("ref")
                ctx_desc = f" (요청: {im['contextLine']})" if im.get("contextLine") else ""
                drive_hint = f" · driveFileId={im['driveFileId']}" if im.get("driveFileId") else ""
                img_lines.append(f"- 사진#{idx}{ctx_desc}: `{loc}`{drive_hint}")
            img_lines.append("위 로컬 이미지 경로가 있으면 `read_file`로 직접 열어 시각 맥락(UI/에러/캡처)을 확인한 뒤 작업하세요.")
            image_section = "\n\n" + "\n".join(img_lines)
        full_text = f"{prefix_tag}\n\n{focused_body}{image_section}".strip()
        note_items.append({
            "id": item_id,
            "noteId": nid[:120],
            "title": title_str[:180],
            "appId": resolved_app_id,
            "text": full_text[:8000],
            "addedLines": actionable["addedLines"][:30],
            "attachedImages": ctx_images,
            "lastBody": body[:16384],
            "sourceOs": src_os,
            "targetOs": plat,
            "parityStatus": "needs_verification" if src_os != plat else "implemented",
            "dualOsStatus": dual_status["category"],
            "autoForAiFooter": dual_status["footer"],
            "changedCharDelta": actionable["addedChars"],
            "_priority": target_prio,
            "_noteUpdatedMs": note_updated_ms or now_ms,
            "changedChunks": [
                {
                    "index": c["index"],
                    "start": c["start"],
                    "end": c["end"],
                    "heading": c["heading"],
                    "sha256": c["sha256"],
                    "status": c["status"],
                    "updatedAt": c["updatedAt"],
                    "preview": c["preview"],
                }
                for c in changed_chunks[:24]
            ],
            "createdAt": now_ms,
            "updatedAt": now_ms,
        })

    note_items.sort(key=lambda x: (x.get("_priority", 1), -(x.get("_noteUpdatedMs") or 0)))
    combined = handoff_items + note_items
    has_more_backlog = max_batch > 0 and len(combined) > max_batch
    selected = combined[:max_batch] if max_batch > 0 else combined

    selected_note_ids = {it["noteId"] for it in selected if not it["id"].startswith("hof-")}
    filtered_snapshots = {nid: snaps for nid, snaps in pending_snapshots.items() if nid in selected_note_ids}
    for it in selected:
        it.pop("_priority", None)
        it.pop("_noteUpdatedMs", None)
        apply_default_app_routing(it)

    if out_meta is not None:
        out_meta["baselineUpdates"] = baseline_updates
        out_meta["pendingUpdates"] = pending_updates
        out_meta["clearedPendingIds"] = cleared_pending_ids
        out_meta["transientRetryCounts"] = {
            nid: transient_retries_by_note.get(nid, 0) for nid in filtered_snapshots
        }
        out_meta["hasMoreBacklog"] = has_more_backlog
        out_meta["totalEligible"] = len(combined)
    return selected, filtered_snapshots


def _item_to_legacy_feedback(item: Dict[str, Any]) -> Dict[str, Any]:
    raw_id = str(item.get("id") or item.get("noteId") or "").strip()
    raw_proj = str(item.get("appId") or "for_ai").strip() or "for_ai"
    allowed_legacy = {
        "for_ai", "detox", "errand_radar", "pomodoro", "everytime_reminder",
        "focus_fence", "risesync", "threef_browser", "only_chat", "secom",
    }
    project = raw_proj if raw_proj in allowed_legacy else "for_ai"
    tag = f" [App: {raw_proj}]" if project != raw_proj else ""
    title = str(item.get("title") or item.get("noteId") or "For AI 노트").strip()
    message = f"[For AI 자동 감지 · {title}{tag}]\n{str(item.get('text') or '').strip()}"[:19500]
    if re.match(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", raw_id, re.I):
        feedback_id = raw_id.lower()
    else:
        msg_digest = hashlib.sha256(message.encode("utf-8")).hexdigest()[:12]
        seed = f"{raw_id}|{project}|{msg_digest}" if raw_id else json.dumps(item, sort_keys=True)
        hex_digest = hashlib.sha256(seed.encode("utf-8")).hexdigest()
        feedback_id = f"{hex_digest[:8]}-{hex_digest[8:12]}-4{hex_digest[13:16]}-8{hex_digest[17:20]}-{hex_digest[20:32]}"
    payload: Dict[str, Any] = {"feedbackId": feedback_id, "project": project, "message": message}
    if isinstance(item.get("accountRouterModelSelection"), str) and item["accountRouterModelSelection"].strip():
        payload["accountRouterModelSelection"] = item["accountRouterModelSelection"].strip()
    if isinstance(item.get("selectedAccountId"), str) and item["selectedAccountId"].strip():
        payload["selectedAccountId"] = item["selectedAccountId"].strip()
    if isinstance(item.get("routingProfile"), dict):
        payload["routingProfile"] = item["routingProfile"]
    if isinstance(item.get("selectedRoute"), dict):
        payload["selectedRoute"] = item["selectedRoute"]
    if isinstance(item.get("taskRouting"), dict):
        payload["taskRouting"] = item["taskRouting"]
    if isinstance(item.get("accountPriorityOrder"), list):
        cleaned_order = [str(v).strip() for v in item["accountPriorityOrder"] if str(v).strip()]
        if cleaned_order:
            payload["accountPriorityOrder"] = cleaned_order
    return payload


def _sanitize_ingest_item(item: Dict[str, Any]) -> Dict[str, Any]:
    return {
        k: v
        for k, v in item.items()
        if k != "lastBody" and not str(k).startswith("_")
    }


def _plan_ingest_batches(items: List[Dict[str, Any]], max_batch_bytes: int = INGEST_MAX_BATCH_BYTES) -> List[List[Dict[str, Any]]]:
    if not items:
        return []
    sanitized = [_sanitize_ingest_item(it) for it in items]
    sizes = [len(json.dumps(it, ensure_ascii=False).encode("utf-8")) for it in sanitized]
    groups = plan_batch_splits_rust(sizes, max_batch_bytes)
    if groups:
        return [[sanitized[i] for i in grp if 0 <= i < len(sanitized)] for grp in groups if grp]
    batches: List[List[Dict[str, Any]]] = []
    cur: List[Dict[str, Any]] = []
    cur_bytes = 128
    for it, sz in zip(sanitized, sizes):
        cost = sz + 64
        if cur and cur_bytes + cost > max_batch_bytes:
            batches.append(cur)
            cur = []
            cur_bytes = 128
        cur.append(it)
        cur_bytes += cost
    if cur:
        batches.append(cur)
    return batches


def _is_local_ipc_endpoint(endpoint: str) -> bool:
    lower = (endpoint or "").strip().lower()
    return (
        lower.startswith("unix://")
        or lower.startswith("http://127.0.0.1")
        or lower.startswith("http://localhost")
    )


def _is_urlopen_mocked() -> bool:
    return getattr(urllib.request.urlopen, "__module__", "") != "urllib.request"


def _post_ingest_chunk(endpoint: str, token: str, chunk: List[Dict[str, Any]]) -> Dict[str, Any]:
    payload = {"source": f"forai-bluecloud-{current_platform()}", "items": chunk}
    if _is_local_ipc_endpoint(endpoint) and not _is_urlopen_mocked():
        rust_resp = post_ipc_json_rust(
            endpoint,
            "/api/forai-feedback/ingest",
            token,
            payload,
            timeout_ms=15000,
        )
        if isinstance(rust_resp, dict) and int(rust_resp.get("statusCode") or 0) > 0:
            code = int(rust_resp.get("statusCode") or 0)
            body = rust_resp.get("body")
            if 200 <= code < 300 and isinstance(body, dict):
                return body
            if code == 413 and len(chunk) > 1:
                mid = len(chunk) // 2
                left = _post_ingest_chunk(endpoint, token, chunk[:mid])
                right = _post_ingest_chunk(endpoint, token, chunk[mid:])
                return {
                    "ok": bool(left.get("ok", True) and right.get("ok", True)),
                    "added": int(left.get("added") or 0) + int(right.get("added") or 0),
                    "coalesced": int(left.get("coalesced") or 0) + int(right.get("coalesced") or 0),
                    "skipped": int(left.get("skipped") or 0) + int(right.get("skipped") or 0),
                    "pendingCount": int(right.get("pendingCount") or left.get("pendingCount") or 0),
                }
            if code == 404:
                raise urllib.error.HTTPError(
                    f"{endpoint}/api/forai-feedback/ingest",
                    404,
                    "Not Found",
                    {},
                    None,
                )
            raw_err = json.dumps(body, ensure_ascii=False) if not isinstance(body, str) else body
            raise RuntimeError(f"OnlyChat HTTP {code}: {raw_err[:240]}")

    req = urllib.request.Request(
        f"{endpoint}/api/forai-feedback/ingest",
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        if e.code == 413 and len(chunk) > 1:
            mid = len(chunk) // 2
            left = _post_ingest_chunk(endpoint, token, chunk[:mid])
            right = _post_ingest_chunk(endpoint, token, chunk[mid:])
            return {
                "ok": bool(left.get("ok", True) and right.get("ok", True)),
                "added": int(left.get("added") or 0) + int(right.get("added") or 0),
                "coalesced": int(left.get("coalesced") or 0) + int(right.get("coalesced") or 0),
                "skipped": int(left.get("skipped") or 0) + int(right.get("skipped") or 0),
                "pendingCount": int(right.get("pendingCount") or left.get("pendingCount") or 0),
            }
        if e.code != 404:
            raise RuntimeError(f"OnlyChat HTTP {e.code}: {raw[:240]}")
        raise


def _to_float_or_none(value: Any) -> Optional[float]:
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str) and value.strip():
        try:
            return float(value.strip())
        except ValueError:
            return None
    return None


def _is_valid_account_chain_payload(decoded: Any) -> bool:
    if not isinstance(decoded, dict):
        return False
    if isinstance(decoded.get("accounts"), list) or isinstance(decoded.get("chain"), list):
        return True
    ar = decoded.get("accountRouter")
    return isinstance(ar, dict) and isinstance(ar.get("accounts"), list)


def fetch_account_chain_payload(
    onlychat_endpoint: Optional[str] = None,
    router_endpoint: Optional[str] = None,
    token: Optional[str] = None,
) -> Optional[Dict[str, Any]]:
    candidates: List[str] = []
    for raw in (
        router_endpoint,
        os.environ.get("FOR_AI_AIEB_API"),
        _AIEB_DEFAULT_ENDPOINT,
        onlychat_endpoint,
    ):
        if isinstance(raw, str) and raw.strip():
            clean = raw.strip().rstrip("/")
            if clean and clean not in candidates:
                candidates.append(clean)

    headers: Dict[str, str] = {}
    if isinstance(token, str) and token.strip():
        headers["Authorization"] = f"Bearer {token.strip()}"

    for base_url in candidates:
        try:
            req = urllib.request.Request(f"{base_url}/api/v1/account-chain", headers=headers, method="GET")
            with urllib.request.urlopen(req, timeout=2) as resp:
                decoded = json.loads(resp.read().decode("utf-8"))
                if _is_valid_account_chain_payload(decoded):
                    return decoded
        except Exception:
            continue

    if isinstance(onlychat_endpoint, str) and onlychat_endpoint.strip():
        clean_oc = onlychat_endpoint.strip().rstrip("/")
        try:
            req = urllib.request.Request(f"{clean_oc}/api/status", headers=headers, method="GET")
            with urllib.request.urlopen(req, timeout=2) as resp:
                decoded = json.loads(resp.read().decode("utf-8"))
                ar = decoded.get("accountRouter") if isinstance(decoded, dict) else None
                if isinstance(ar, dict) and isinstance(ar.get("accounts"), list):
                    return ar
        except Exception:
            pass
    return None


def _extract_account_models(raw_acc: Dict[str, Any]) -> List[str]:
    out: List[str] = []
    for key in ("model", "defaultModel", "selectedModel"):
        val = raw_acc.get(key)
        if isinstance(val, str) and val.strip():
            out.append(val.strip())
    models = raw_acc.get("models")
    if isinstance(models, list):
        for m in models:
            if isinstance(m, str) and m.strip():
                out.append(m.strip())
            elif isinstance(m, dict):
                mid = str(m.get("id") or m.get("model") or m.get("name") or "").strip()
                if mid:
                    out.append(mid)
    return out


def _account_matches_model(raw_acc: Dict[str, Any], model_name: str) -> bool:
    target = model_name.strip().lower()
    return bool(target) and any(m.lower() == target for m in _extract_account_models(raw_acc))


def _pick_account_model(raw_acc: Dict[str, Any], preferred_model: Optional[str] = None) -> Optional[str]:
    models = _extract_account_models(raw_acc)
    if preferred_model:
        target = preferred_model.strip().lower()
        for m in models:
            if m.lower() == target:
                return m
    return models[0] if models else None


def _evaluate_account_availability(
    raw_acc: Dict[str, Any],
    threshold_percent: Optional[float],
    now_ms: int,
) -> Dict[str, Any]:
    if raw_acc.get("enabled") is False:
        return {"eligible": False, "reason": "disabled", "availability": "disabled"}
    raw_avail = str(raw_acc.get("availability") or raw_acc.get("status") or "").strip().lower()
    if raw_acc.get("authenticated") is False or raw_avail in (
        "authentication_required",
        "auth_required",
        "unauthenticated",
        "token_expired",
        "login_required",
    ):
        return {"eligible": False, "reason": "authentication_required", "availability": "authentication_required"}
    cooldown_ms = _to_float_or_none(raw_acc.get("cooldownUntilMs"))
    if cooldown_ms is None and raw_acc.get("cooldownUntil"):
        try:
            iso = str(raw_acc["cooldownUntil"]).replace("Z", "+00:00")
            cooldown_ms = datetime.fromisoformat(iso).timestamp() * 1000.0
        except Exception:
            cooldown_ms = None
    if cooldown_ms is not None and cooldown_ms > now_ms:
        return {"eligible": False, "reason": "cooldown", "availability": "cooldown"}
    if raw_acc.get("quotaThrottled") is True or raw_avail in (
        "quota_limited",
        "quota_exhausted",
        "rate_limited",
    ):
        return {"eligible": False, "reason": "quota_limited", "availability": "quota_limited"}
    remaining = _to_float_or_none(raw_acc.get("remainingPercent"))
    if remaining is None:
        remaining = _to_float_or_none(raw_acc.get("quotaPercent"))
    if remaining is not None:
        if (threshold_percent is not None and remaining <= threshold_percent) or remaining <= 0:
            return {"eligible": False, "reason": "quota_below_threshold", "availability": "quota_limited"}
    if raw_avail and raw_avail not in ("available", "ready", "ok", "healthy"):
        return {"eligible": False, "reason": raw_avail, "availability": raw_avail}
    return {"eligible": True, "reason": "available", "availability": raw_avail or "available"}


def resolve_account_chain_model(
    chain_payload: Optional[Dict[str, Any]],
    *,
    preferred_model: Optional[str] = None,
    previous_resolution: Optional[Dict[str, Any]] = None,
    account_priority_order: Optional[List[str]] = None,
    allow_fallback: bool = True,
    auto_recover: bool = True,
    now_ms: Optional[int] = None,
) -> Dict[str, Any]:
    raw_pref = preferred_model.strip() if isinstance(preferred_model, str) else ""
    norm_pref = None if (not raw_pref or raw_pref == _AUTOMATIC_ROUTER_MODEL) else raw_pref
    if not isinstance(chain_payload, dict):
        return {"hasChainData": False, "selectedModel": norm_pref, "preferredModel": norm_pref, "reason": "no_account_chain_data"}

    root: Optional[Dict[str, Any]] = None
    if isinstance(chain_payload.get("accounts"), list):
        root = chain_payload
    elif isinstance(chain_payload.get("accountRouter"), dict) and isinstance(chain_payload["accountRouter"].get("accounts"), list):
        root = chain_payload["accountRouter"]
    elif isinstance(chain_payload.get("chain"), list):
        root = {**chain_payload, "accounts": chain_payload["chain"]}
    if root is None:
        return {"hasChainData": False, "selectedModel": norm_pref, "preferredModel": norm_pref, "reason": "no_account_chain_accounts"}

    raw_accounts = [a for a in root["accounts"] if isinstance(a, dict)]
    revision = root.get("revision") if isinstance(root.get("revision"), int) else None
    if not raw_accounts:
        return {"hasChainData": False, "selectedModel": norm_pref, "preferredModel": norm_pref, "revision": revision, "reason": "empty_account_chain"}

    threshold = _to_float_or_none(root.get("thresholdPercent") if root.get("thresholdPercent") is not None else root.get("threshold"))
    eff_now_ms = int(time.time() * 1000) if now_ms is None else now_ms
    prio_index: Dict[str, int] = {}
    for raw_id in (account_priority_order or []):
        aid = str(raw_id or "").strip()
        if aid and aid not in prio_index:
            prio_index[aid] = len(prio_index)

    def _sort_key(pair: Tuple[int, Dict[str, Any]]) -> Tuple[int, int, int]:
        idx, acc = pair
        aid = str(acc.get("id") or "").strip()
        if prio_index:
            if aid in prio_index:
                return (0, prio_index[aid], idx)
            return (1, int(acc.get("rank") or acc.get("priority") or (idx + 1)), idx)
        return (0, int(acc.get("rank") or acc.get("priority") or (idx + 1)), idx)

    evaluated = []
    for idx, acc in sorted(enumerate(raw_accounts), key=_sort_key):
        aid = str(acc.get("id") or "").strip()
        rank = (prio_index[aid] + 1) if aid in prio_index else int(acc.get("rank") or acc.get("priority") or (idx + 1))
        ev = _evaluate_account_availability(acc, threshold, eff_now_ms)
        evaluated.append({"acc": acc, "id": aid, "rank": rank, "ev": ev})

    def _make_skipped(entry: Dict[str, Any]) -> Dict[str, Any]:
        return {
            "accountId": entry["id"],
            "rank": entry["rank"],
            "model": _pick_account_model(entry["acc"]),
            "reason": entry["ev"]["reason"],
        }

    if (
        not auto_recover
        and isinstance(previous_resolution, dict)
        and previous_resolution.get("isFallback") is True
        and (not norm_pref or str(previous_resolution.get("preferredModel") or "").lower() == norm_pref.lower())
    ):
        prev_id = str(previous_resolution.get("accountId") or "").strip()
        prev_model = str(previous_resolution.get("selectedModel") or "").strip()
        for entry in evaluated:
            if not entry["ev"]["eligible"]:
                continue
            matched = (entry["id"] == prev_id) if prev_id else (bool(prev_model) and _account_matches_model(entry["acc"], prev_model))
            if not matched:
                continue
            model_id = (_pick_account_model(entry["acc"], prev_model) or _pick_account_model(entry["acc"])) if prev_model else _pick_account_model(entry["acc"])
            if model_id:
                return {
                    "hasChainData": True,
                    "selectedModel": model_id,
                    "provider": str(entry["acc"].get("provider") or "account-router"),
                    "accountId": entry["id"] or None,
                    "selectedRank": entry["rank"],
                    "preferredModel": norm_pref,
                    "isFallback": True,
                    "recovered": False,
                    "allUnavailable": False,
                    "reason": "fallback_sticky_auto_recover_disabled",
                    "revision": revision,
                    "skippedAccounts": previous_resolution.get("skippedAccounts") or [],
                }

    skipped_all: List[Dict[str, Any]] = []
    if norm_pref:
        skipped_pref: List[Dict[str, Any]] = []
        for entry in evaluated:
            if not _account_matches_model(entry["acc"], norm_pref):
                continue
            if entry["ev"]["eligible"]:
                model_id = _pick_account_model(entry["acc"], norm_pref)
                is_fb = len(skipped_pref) > 0
                recovered = (not is_fb) and isinstance(previous_resolution, dict) and bool(previous_resolution.get("isFallback") or previous_resolution.get("allUnavailable"))
                return {
                    "hasChainData": True,
                    "selectedModel": model_id,
                    "provider": str(entry["acc"].get("provider") or "account-router"),
                    "accountId": entry["id"] or None,
                    "selectedRank": entry["rank"],
                    "preferredModel": norm_pref,
                    "isFallback": is_fb,
                    "recovered": recovered,
                    "allUnavailable": False,
                    "reason": f"fallback_after_{skipped_pref[0]['reason']}" if is_fb else ("recovered_to_primary_rank" if recovered else "preferred_model_available"),
                    "revision": revision,
                    "skippedAccounts": skipped_pref,
                }
            skipped_pref.append(_make_skipped(entry))
        if allow_fallback:
            for entry in evaluated:
                if not entry["ev"]["eligible"]:
                    skipped_all.append(_make_skipped(entry))
                    continue
                model_id = _pick_account_model(entry["acc"])
                if not model_id:
                    continue
                first_reason = (skipped_pref[0] if skipped_pref else skipped_all[0])["reason"] if (skipped_pref or skipped_all) else "unavailable"
                return {
                    "hasChainData": True,
                    "selectedModel": model_id,
                    "provider": str(entry["acc"].get("provider") or "account-router"),
                    "accountId": entry["id"] or None,
                    "selectedRank": entry["rank"],
                    "preferredModel": norm_pref,
                    "isFallback": True,
                    "recovered": False,
                    "allUnavailable": False,
                    "reason": f"fallback_after_{first_reason}",
                    "revision": revision,
                    "skippedAccounts": skipped_pref or skipped_all,
                }
        elif skipped_pref:
            return {
                "hasChainData": True,
                "selectedModel": norm_pref,
                "preferredModel": norm_pref,
                "isFallback": False,
                "recovered": False,
                "allUnavailable": True,
                "reason": f"fallback_disabled_{skipped_pref[0]['reason']}",
                "revision": revision,
                "skippedAccounts": skipped_pref,
            }
        return {
            "hasChainData": True,
            "selectedModel": norm_pref,
            "preferredModel": norm_pref,
            "isFallback": False,
            "recovered": False,
            "allUnavailable": True,
            "reason": "all_accounts_unavailable",
            "revision": revision,
            "skippedAccounts": skipped_pref or [_make_skipped(e) for e in evaluated if not e["ev"]["eligible"]],
        }

    for entry in evaluated:
        if not entry["ev"]["eligible"]:
            if not allow_fallback and entry["rank"] == 1:
                return {
                    "hasChainData": True,
                    "selectedModel": _pick_account_model(entry["acc"]),
                    "preferredModel": None,
                    "isFallback": False,
                    "recovered": False,
                    "allUnavailable": True,
                    "reason": f"fallback_disabled_{entry['ev']['reason']}",
                    "revision": revision,
                    "skippedAccounts": [_make_skipped(entry)],
                }
            skipped_all.append(_make_skipped(entry))
            continue
        model_id = _pick_account_model(entry["acc"])
        if not model_id:
            continue
        is_fb = len(skipped_all) > 0
        recovered = (not is_fb) and isinstance(previous_resolution, dict) and bool(previous_resolution.get("isFallback") or previous_resolution.get("allUnavailable"))
        return {
            "hasChainData": True,
            "selectedModel": model_id,
            "provider": str(entry["acc"].get("provider") or "account-router"),
            "accountId": entry["id"] or None,
            "selectedRank": entry["rank"],
            "preferredModel": None,
            "isFallback": is_fb,
            "recovered": recovered,
            "allUnavailable": False,
            "reason": f"fallback_after_{skipped_all[0]['reason']}" if is_fb else ("recovered_to_primary_rank" if recovered else "primary_rank_available"),
            "revision": revision,
            "skippedAccounts": skipped_all,
        }
    return {
        "hasChainData": True,
        "selectedModel": None,
        "preferredModel": None,
        "isFallback": False,
        "recovered": False,
        "allUnavailable": True,
        "reason": "all_accounts_unavailable",
        "revision": revision,
        "skippedAccounts": skipped_all,
    }


def _load_account_chain_resolutions() -> Dict[str, Any]:
    try:
        if _ACCOUNT_CHAIN_RESOLUTIONS_PATH.exists():
            data = json.loads(_ACCOUNT_CHAIN_RESOLUTIONS_PATH.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                return data
    except Exception:
        pass
    return {}


def _save_account_chain_resolution(scope_key: str, resolution: Dict[str, Any]) -> None:
    if not resolution.get("hasChainData"):
        return
    try:
        all_res = _load_account_chain_resolutions()
        all_res[scope_key] = resolution
        _ACCOUNT_CHAIN_RESOLUTIONS_PATH.parent.mkdir(parents=True, exist_ok=True)
        _ACCOUNT_CHAIN_RESOLUTIONS_PATH.write_text(json.dumps(all_res, ensure_ascii=False, indent=2), encoding="utf-8")
    except Exception:
        pass


def _apply_fresh_account_chain_to_items(endpoint: str, token: str, items: List[Dict[str, Any]]) -> None:
    if not items:
        return
    chain_payload = fetch_account_chain_payload(onlychat_endpoint=endpoint, token=token)
    if not chain_payload:
        return
    saved = _load_account_chain_resolutions()
    for item in items:
        if not isinstance(item, dict):
            continue
        task_routing = dict(item["taskRouting"]) if isinstance(item.get("taskRouting"), dict) else None
        raw_order = item.get("accountPriorityOrder") if isinstance(item.get("accountPriorityOrder"), list) else (task_routing.get("accountPriorityOrder") if task_routing else [])
        priority_order = [str(v).strip() for v in (raw_order or []) if str(v).strip()]
        allow_fallback = bool(task_routing.get("enableAccountFallback")) if (task_routing and isinstance(task_routing.get("enableAccountFallback"), bool)) else True
        auto_recover = bool(task_routing.get("autoRecoverPrimaryAccount")) if (task_routing and isinstance(task_routing.get("autoRecoverPrimaryAccount"), bool)) else True
        preferred_model: Optional[str] = None
        if not (task_routing and task_routing.get("selectedModelLabel") == _AUTOMATIC_ROUTER_MODEL):
            cand = str(
                (task_routing or {}).get("configuredAccountRouterModelSelection")
                or (task_routing or {}).get("accountRouterModelSelection")
                or item.get("accountRouterModelSelection")
                or ""
            ).strip()
            if cand and cand != _AUTOMATIC_ROUTER_MODEL:
                preferred_model = cand
        if item.get("appId") == "plover_steno" and not preferred_model:
            continue
        scope_key = str(item.get("appId") or "for_ai").strip() or "for_ai"
        prev = saved.get(scope_key) if isinstance(saved.get(scope_key), dict) else None
        res = resolve_account_chain_model(
            chain_payload,
            preferred_model=preferred_model,
            previous_resolution=prev,
            account_priority_order=priority_order,
            allow_fallback=allow_fallback,
            auto_recover=auto_recover,
        )
        if not res.get("hasChainData"):
            continue
        _save_account_chain_resolution(scope_key, res)
        saved[scope_key] = res
        item["selectedRoute"] = res
        if not res.get("allUnavailable") and res.get("selectedModel"):
            item["accountRouterModelSelection"] = res["selectedModel"]
        selected_account_id = str(res.get("accountId") or "").strip()
        if selected_account_id:
            item["selectedAccountId"] = selected_account_id
        if task_routing is not None:
            task_routing["selectedRoute"] = res
            if preferred_model:
                task_routing["configuredAccountRouterModelSelection"] = preferred_model
            if not res.get("allUnavailable") and res.get("selectedModel"):
                task_routing["accountRouterModelSelection"] = res["selectedModel"]
            if selected_account_id:
                task_routing["selectedAccountId"] = selected_account_id
            if priority_order:
                task_routing["accountPriorityOrder"] = priority_order
            task_routing["enableAccountFallback"] = allow_fallback
            task_routing["autoRecoverPrimaryAccount"] = auto_recover
            item["taskRouting"] = task_routing


def post_to_onlychat(endpoint: str, token: str, items: List[Dict[str, Any]]) -> Dict[str, Any]:
    _apply_fresh_account_chain_to_items(endpoint, token, items)
    batches = _plan_ingest_batches(items)
    if batches:
        try:
            agg = {"ok": True, "added": 0, "coalesced": 0, "skipped": 0, "pendingCount": 0}
            for batch in batches:
                part = _post_ingest_chunk(endpoint, token, batch)
                agg["added"] += int(part.get("added") or 0)
                agg["coalesced"] += int(part.get("coalesced") or 0)
                agg["skipped"] += int(part.get("skipped") or 0)
                agg["pendingCount"] = int(part.get("pendingCount") or agg["pendingCount"])
            return agg
        except urllib.error.HTTPError as e:
            if e.code != 404:
                raw = e.read().decode("utf-8", "replace")
                raise RuntimeError(f"OnlyChat HTTP {e.code}: {raw[:240]}")

    # Fallback for running OnlyChat instances exposing /api/integrations/for-ai/feedback.
    added = 0
    coalesced = 0
    for item in items:
        payload = _item_to_legacy_feedback(item)
        fb_req = urllib.request.Request(
            f"{endpoint}/api/integrations/for-ai/feedback",
            data=json.dumps(payload).encode("utf-8"),
            headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(fb_req, timeout=15) as fb_resp:
                fb_data = json.loads(fb_resp.read().decode("utf-8"))
                if fb_data.get("duplicate"):
                    coalesced += 1
                else:
                    added += 1
        except urllib.error.HTTPError as fb_err:
            fb_raw = fb_err.read().decode("utf-8", "replace")
            if fb_err.code == 409:
                coalesced += 1
            elif fb_err.code == 403 and payload.get("project") != "for_ai":
                # Older in-memory OnlyChat instance without new project scope yet -> fall back to for_ai.
                fb_msg = f"[App: {payload['project']}]\n{payload['message']}"[:19500]
                fb_hex = hashlib.sha256(f"{payload['feedbackId']}|for_ai|{fb_msg}".encode("utf-8")).hexdigest()
                fb_payload_fallback = {
                    "feedbackId": f"{fb_hex[:8]}-{fb_hex[8:12]}-4{fb_hex[13:16]}-8{fb_hex[17:20]}-{fb_hex[20:32]}",
                    "project": "for_ai",
                    "message": fb_msg,
                }
                retry_req = urllib.request.Request(
                    f"{endpoint}/api/integrations/for-ai/feedback",
                    data=json.dumps(fb_payload_fallback).encode("utf-8"),
                    headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
                    method="POST",
                )
                try:
                    with urllib.request.urlopen(retry_req, timeout=15) as r_resp:
                        r_data = json.loads(r_resp.read().decode("utf-8"))
                        if r_data.get("duplicate"):
                            coalesced += 1
                        else:
                            added += 1
                except urllib.error.HTTPError as retry_err:
                    if retry_err.code == 409:
                        coalesced += 1
                    else:
                        raise RuntimeError(f"OnlyChat HTTP {retry_err.code}: {retry_err.read().decode('utf-8', 'replace')[:240]}")
            else:
                raise RuntimeError(f"OnlyChat HTTP {fb_err.code}: {fb_raw[:240]}")
    return {"ok": True, "added": added, "coalesced": coalesced, "fallback": "legacy_feedback"}


def _has_pending_candidates(state: Dict[str, Any]) -> bool:
    return any(isinstance(v, dict) and v.get("pendingCandidate") for v in (state.get("notes") or {}).values())


def _has_unacked_target_handoffs(
    handoffs_resp: Dict[str, Any],
    state: Dict[str, Any],
    provider_ready: Optional[bool] = None,
) -> bool:
    plat = current_platform()
    plat_aliases = ("mac", "darwin", "macos", "any") if plat in ("mac", "darwin", "macos") else (plat, "any")
    acked = set(state.get("ackedHandoffs") or [])
    handoff_meta = state.get("handoffMeta") or {}
    inbox_entries = _load_inbox_entries()
    inbox_statuses = _load_inbox_statuses()
    now_ms = int(time.time() * 1000)
    for h in handoffs_resp.get("handoffs") or []:
        hid = str(h.get("id") or "").strip()
        if not hid or _is_noise_status_handoff(h):
            continue
        if str(h.get("status") or "pending") not in ("pending", "in_progress"):
            continue
        tgt_os = (str(h.get("targetPlatform") or plat).strip().lower()) or plat
        if tgt_os not in plat_aliases:
            continue
        if hid not in acked:
            return True
        hm = handoff_meta.get(hid) or {}
        h_retry = int(hm.get("retryCount") or 0)
        h_transient_retry = int(hm.get("transientRetryCount") or 0)
        h_key = str(hm.get("lastFeedbackKey") or "") or _ingest_inbox_key(f"hof-{hid}")
        h_retry_meta: Dict[str, Any] = {}
        h_ib, h_pre_fix = _effective_inbox_status(
            h_key,
            inbox_statuses,
            inbox_entries,
            now_ms=now_ms,
            transient_retry_count=h_transient_retry,
            synced_at_ms=hm.get("syncedAt"),
            out_retry_meta=h_retry_meta,
            provider_ready=provider_ready,
        )
        eff_h_retry = 0 if h_pre_fix else h_retry
        h_consumes_budget = bool(h_retry_meta.get("consumesRetryBudget", True))
        if ((not h_consumes_budget) or eff_h_retry < 5) and h_ib == "interrupted":
            return True
    return False


def _is_verified_implementation_completed(entry: Optional[Dict[str, Any]]) -> bool:
    if not isinstance(entry, dict):
        return False
    if str(entry.get("status") or "").strip().lower() != "completed":
        return False
    if entry.get("analysisOnly") is True:
        return False
    if entry.get("implementationCompleted") is True or entry.get("hasImplementationEvidence") is True:
        return True
    outcome = str(entry.get("outcomeCode") or "").strip()
    return outcome not in ("", "result_available_in_only_chat_session")


def _sync_completed_handoffs_upstream(
    handoffs_resp: Dict[str, Any],
    state: Dict[str, Any],
    blue_token: str,
    inbox_statuses: Dict[str, str],
    inbox_entries: Optional[Dict[str, Dict[str, Any]]] = None,
) -> int:
    if not inbox_statuses:
        return 0
    resolved_entries = inbox_entries if inbox_entries is not None else _load_inbox_entries()
    plat = current_platform()
    plat_aliases = ("mac", "darwin", "macos", "any") if plat in ("mac", "darwin", "macos") else (plat, "any")
    handoff_meta = state.get("handoffMeta") or {}
    synced = 0
    for h in handoffs_resp.get("handoffs") or []:
        hid = str(h.get("id") or "").strip()
        if not hid or str(h.get("status") or "pending") not in ("pending", "in_progress"):
            continue
        tgt_os = (str(h.get("targetPlatform") or plat).strip().lower()) or plat
        if tgt_os not in plat_aliases:
            continue
        hm = handoff_meta.get(hid) or {}
        h_key = str(hm.get("lastFeedbackKey") or "") or _ingest_inbox_key(f"hof-{hid}")
        if inbox_statuses.get(h_key) == "completed":
            entry = resolved_entries.get(h_key)
            if entry is not None and not _is_verified_implementation_completed(entry):
                continue
            try:
                api_request(
                    "PATCH",
                    f"/api/for-ai/handoffs/{hid}",
                    blue_token,
                    payload={"status": "completed", "resultSummary": "OnlyChat 자동 실행 완료 확인"},
                )
                h["status"] = "completed"
                synced += 1
            except Exception:
                pass
    return synced


STAGE1_STATE_KEYS = (
    "stage1RawHash",
    "stage1PostHash",
    "stage1Summary",
    "stage1WinHandoffHash",
    "stage1MacHandoffHash",
)


def _preserve_stage1_fields(prev_entry: Optional[Dict[str, Any]], new_entry: Dict[str, Any]) -> Dict[str, Any]:
    if isinstance(prev_entry, dict):
        for k in STAGE1_STATE_KEYS:
            if k in prev_entry and k not in new_entry:
                new_entry[k] = prev_entry[k]
    return new_entry


def _load_stage1_module():
    bridge_dir = str(Path(__file__).resolve().parent)
    if bridge_dir not in sys.path:
        sys.path.insert(0, bridge_dir)
    import for_ai_stage1_structurer  # type: ignore
    return for_ai_stage1_structurer


def _has_notes_needing_stage1(notes_resp: Dict[str, Any], state: Optional[Dict[str, Any]] = None) -> bool:
    try:
        s1 = _load_stage1_module()
    except Exception:
        return False
    note_state = (state or {}).get("notes") or {}
    for n in notes_resp.get("notes") or []:
        nid = str(n.get("id") or "").strip()
        if not nid:
            continue
        raw_body = str(n.get("body") or "")
        if not s1.needs_stage1_structuring(str(n.get("title") or nid), raw_body):
            continue
        raw_clean = s1.strip_transient_footers(raw_body)
        raw_source = s1.extract_raw_source_for_stage1(raw_clean)
        raw_hash = s1.sha256_text(raw_source)
        prev = note_state.get(nid) or {}
        if prev.get("stage1RawHash") == raw_hash and s1.STAGE1_MARKER_RE.search(raw_body):
            continue
        return True
    return False


def _apply_non_dispatch_state(state: Dict[str, Any], meta: Dict[str, Any], revision: Any) -> bool:
    changed = False
    for nid, entry in (meta.get("baselineUpdates") or {}).items():
        state["notes"][nid] = _preserve_stage1_fields(state["notes"].get(nid), dict(entry))
        changed = True
    for nid, cand in (meta.get("pendingUpdates") or {}).items():
        cur = dict(state["notes"].get(nid) or {})
        if cur.get("pendingCandidate") != cand:
            cur["pendingCandidate"] = cand
            state["notes"][nid] = cur
            changed = True
    for nid in meta.get("clearedPendingIds") or []:
        cur = state["notes"].get(nid)
        if isinstance(cur, dict) and "pendingCandidate" in cur:
            cur.pop("pendingCandidate", None)
            changed = True
    if revision is not None and state.get("lastRevision") != revision and not meta.get("pendingUpdates") and not meta.get("hasMoreBacklog"):
        state["lastRevision"] = revision
        changed = True
    return changed


def _has_undispatched_notes(notes_resp: Dict[str, Any], state: Dict[str, Any]) -> bool:
    note_state = state.get("notes") or {}
    for n in notes_resp.get("notes") or []:
        nid = str(n.get("id") or "").strip()
        body = str(n.get("body") or "").strip()
        if not nid or not body:
            continue
        body_hash = hashlib.sha256(body.encode("utf-8")).hexdigest()
        prev = note_state.get(nid) or {}
        if prev.get("dispatchedHash") != body_hash:
            return True
    return False


def _has_recoverable_interrupted_notes(
    notes_resp: Dict[str, Any],
    state: Dict[str, Any],
    provider_ready: Optional[bool] = None,
) -> bool:
    inbox_entries = _load_inbox_entries()
    inbox_statuses = _load_inbox_statuses()
    if not inbox_statuses:
        return False
    note_state = state.get("notes") or {}
    now_ms = int(time.time() * 1000)
    plat = current_platform()
    is_mac_plat = _is_mac_platform(plat)
    for n in notes_resp.get("notes") or []:
        nid = str(n.get("id") or "").strip()
        body = str(n.get("body") or "").strip()
        if not nid or not body:
            continue
        prev = note_state.get(nid) or {}
        dispatched_hash = prev.get("dispatchedHash")
        body_hash = hashlib.sha256(body.encode("utf-8")).hexdigest()
        default_item_id = f"note-{nid}-{body_hash[:10]}"
        prev_disp_key = _ingest_inbox_key(f"note-{nid}-{str(dispatched_hash or '')[:10]}") if dispatched_hash else ""
        lookup_key = str(prev.get("lastFeedbackKey") or "") or (prev_disp_key if prev_disp_key in inbox_statuses else "") or _ingest_inbox_key(default_item_id)
        eff_st, is_pre_fix = _effective_inbox_status(
            lookup_key,
            inbox_statuses,
            inbox_entries,
            now_ms=now_ms,
            transient_retry_count=int(prev.get("transientRetryCount") or 0),
            synced_at_ms=prev.get("syncedAt"),
            is_stage1_mac_todo=(is_mac_plat and _has_stage1_mac_or_ios_unchecked(body)),
            provider_ready=provider_ready,
        )
        retry_count = 0 if is_pre_fix else int(prev.get("retryCount") or 0)
        if retry_count >= 30:
            continue
        if eff_st == "interrupted":
            return True
    return False


def run_sync(args: argparse.Namespace) -> int:
    if not args.dry_run:
        config = auto_state_mod.read_auto_for_ai_config()
        execution_mode = str(config.get("executionMode") or "agent")
        if execution_mode != "onlychat":
            print(json.dumps({
                "ok": True,
                "added": 0,
                "coalesced": 0,
                "skipped": True,
                "executionMode": execution_mode,
                "skippedReason": "onlychat_disabled_in_agent_mode",
                "message": "Auto For AI가 MCP(agent) 모드로 설정되어 있어 OnlyChat/Omnichat 동기화를 실행하지 않습니다.",
            }, ensure_ascii=False))
            return 0
        pause_state = auto_state_mod.read_auto_for_ai_state()
        if pause_state.get("onlychatPaused", True):
            print(json.dumps({
                "ok": True,
                "added": 0,
                "coalesced": 0,
                "skipped": True,
                "paused": True,
                "onlyChatPaused": True,
                "skippedReason": "onlychat_paused",
                "pauseState": pause_state,
                "message": "OnlyChat/Omnichat Auto For AI가 일시중지(onlychatPaused) 상태입니다. MCP 재개와 독립적으로 유지됩니다.",
            }, ensure_ascii=False))
            return 0
        if getattr(args, "require_onlychat", False) and not getattr(args, "boot_onlychat", False):
            if not discover_onlychat_endpoint(args.onlychat_url):
                print(json.dumps({
                    "ok": True,
                    "added": 0,
                    "coalesced": 0,
                    "skipped": True,
                    "onlyChatRunning": False,
                    "skippedReason": "onlychat_not_running",
                    "message": "유저가 OnlyChat을 백그라운드에서 실행하지 않아 Auto For AI를 시작하지 않습니다.",
                }, ensure_ascii=False))
                return 0

    blue_token = discover_bluecloud_token()
    state_file = Path(args.state_file).expanduser().resolve() if args.state_file else default_state_file()
    state = load_state(state_file)

    notes_resp = api_request("GET", "/api/user/notes-sync", blue_token)
    if not (notes_resp.get("notes") or []) and (notes_resp.get("revision") or 0) == 0:
        # Handle Blue Cloud Render legacy-git cold-hydration read once.
        time.sleep(1.5)
        notes_resp = api_request("GET", "/api/user/notes-sync", blue_token)
    handoffs_resp = api_request("GET", "/api/for-ai/handoffs", blue_token)
    if not args.dry_run:
        _sync_completed_handoffs_upstream(handoffs_resp, state, blue_token, _load_inbox_statuses(), _load_inbox_entries())
    revision = notes_resp.get("revision")

    skip_stage1 = bool(getattr(args, "skip_stage1", False) or os.environ.get("FOR_AI_DISABLE_STAGE1") == "1")
    provider_ready = _check_onlychat_provider_ready(discover_onlychat_endpoint(args.onlychat_url))

    if (
        not args.dry_run
        and not args.force
        and revision is not None
        and state.get("lastRevision") == revision
        and not _has_pending_candidates(state)
        and not _has_unacked_target_handoffs(handoffs_resp, state, provider_ready=provider_ready)
        and not _has_undispatched_notes(notes_resp, state)
        and not _has_recoverable_interrupted_notes(notes_resp, state, provider_ready=provider_ready)
        and (skip_stage1 or not _has_notes_needing_stage1(notes_resp, state))
    ):
        print(json.dumps({"ok": True, "added": 0, "skippedReason": "revision_unchanged", "revision": revision}, ensure_ascii=False))
        return 0

    stage1_dirty = False
    stage1_summary: Optional[Dict[str, Any]] = None
    if not args.dry_run and not skip_stage1:
        try:
            s1 = _load_stage1_module()
            stage1_res = s1.run_stage1_pass(
                notes_resp,
                state,
                blue_token,
                max_per_tick=2,
                existing_handoffs=handoffs_resp.get("handoffs") or [],
            )
            stage1_summary = stage1_res
            if stage1_res.get("updatedNotes") or stage1_res.get("dispatchedHandoffs"):
                stage1_dirty = True
                revision = notes_resp.get("revision")
        except Exception as exc:
            stage1_summary = {"ok": False, "error": str(exc)}

    remote_peer_handoffs: List[Dict[str, Any]] = []
    meta: Dict[str, Any] = {}
    items, snapshots = collect_candidates(
        notes_resp,
        handoffs_resp,
        state,
        min_chars=args.min_chars,
        remote_peer_handoffs=remote_peer_handoffs,
        idle_seconds=args.idle_seconds,
        include_initial=not args.baseline_only,
        max_batch=args.max_batch,
        out_meta=meta,
        provider_ready=provider_ready,
    )

    if args.dry_run:
        endpoint = discover_onlychat_endpoint(args.onlychat_url)
        try:
            s1 = _load_stage1_module()
            stage1_dry = s1.run_stage1_pass(notes_resp, state, blue_token, max_per_tick=25, dry_run=True)
        except Exception as exc:
            stage1_dry = {"ok": False, "error": str(exc)}
        summary = {
            "ok": True,
            "mode": "dry-run",
            "engine": "rust_for_ai_core" if rust_engine_available() else "python_fallback",
            "account": notes_resp.get("username"),
            "revision": revision,
            "notesScanned": len(notes_resp.get("notes") or []),
            "handoffsScanned": len(handoffs_resp.get("handoffs") or []),
            "stage1PendingCount": stage1_dry.get("candidateCount", 0),
            "stage1Candidates": stage1_dry.get("candidates", []),
            "eligibleCount": meta.get("totalEligible", len(items)),
            "batchCount": len(items),
            "hasMoreBacklog": bool(meta.get("hasMoreBacklog")),
            "pendingIdleCount": len(meta.get("pendingUpdates") or {}),
            "baselineUpdateCount": len(meta.get("baselineUpdates") or {}),
            "eligiblePreview": [
                {
                    "id": i["id"],
                    "title": i["title"],
                    "appId": i.get("appId"),
                    "dualOsStatus": i.get("dualOsStatus"),
                    "sourceOs": i.get("sourceOs"),
                    "targetOs": i.get("targetOs"),
                    "changedChunks": len(i.get("changedChunks") or []),
                }
                for i in items
            ],
            "remotePeerHandoffCount": len(remote_peer_handoffs),
            "remotePeerHandoffs": remote_peer_handoffs[:10],
            "onlyChatEndpoint": endpoint,
            "hasOnlyChatToken": bool(discover_onlychat_token()),
        }
        print(json.dumps(summary, ensure_ascii=False, indent=2))
        return 0

    state_dirty = _apply_non_dispatch_state(state, meta, revision if not items else None) or stage1_dirty

    if not items:
        if state_dirty:
            save_state(state_file, state)
        print(json.dumps({
            "ok": True,
            "added": 0,
            "coalesced": 0,
            "pendingIdleCount": len(meta.get("pendingUpdates") or {}),
            "message": "전송할 새 변경이나 전달함이 없습니다.",
        }, ensure_ascii=False))
        return 0

    oc_token = discover_onlychat_token()
    if not oc_token:
        if state_dirty:
            save_state(state_file, state)
        raise RuntimeError("ONLY_CHAT_FORAI_TOKEN 또는 ~/.my-codex/for-ai-connector.json 토큰을 찾지 못했습니다.")

    endpoint = ensure_onlychat_running(
        args.onlychat_url,
        boot_if_down=args.boot_onlychat,
        wait_seconds=20,
    )
    if not endpoint:
        if state_dirty:
            save_state(state_file, state)
        if not getattr(args, "boot_onlychat", False):
            print(json.dumps({
                "ok": True,
                "added": 0,
                "coalesced": 0,
                "skipped": True,
                "onlyChatRunning": False,
                "skippedReason": "onlychat_not_running",
                "message": "유저가 OnlyChat을 백그라운드에서 실행하지 않아 Auto For AI를 시작하지 않습니다.",
            }, ensure_ascii=False))
            return 0
        raise RuntimeError("실행 중인 로컬 OnlyChat runtime/endpoint.json을 찾지 못했습니다.")

    receipt = post_to_onlychat(endpoint, oc_token, items)
    now_ms = int(time.time() * 1000)
    dispatched_items_by_note = {
        str(it.get("noteId") or ""): it
        for it in items
        if not str(it.get("id") or "").startswith("hof-")
    }
    used_legacy_fallback = receipt.get("fallback") == "legacy_feedback"
    # Record dispatchedHash ONLY for notes included in this dispatched batch.
    for n in notes_resp.get("notes") or []:
        nid = str(n.get("id") or "")
        body = str(n.get("body") or "")
        if nid in snapshots:
            body_hash = hashlib.sha256(body.encode("utf-8")).hexdigest()
            dispatched_it = dispatched_items_by_note.get(nid[:120]) or dispatched_items_by_note.get(nid)
            last_fb_key = ""
            retry_count = 0
            if dispatched_it:
                it_id = str(dispatched_it.get("id") or "")
                m_retry = re.search(r"-r(\d+)$", it_id)
                retry_count = int(m_retry.group(1)) if m_retry else 0
                if used_legacy_fallback:
                    fb = _item_to_legacy_feedback(dispatched_it)
                    last_fb_key = hashlib.sha256(fb["feedbackId"].encode("utf-8")).hexdigest()
                else:
                    last_fb_key = _ingest_inbox_key(it_id)
            state["notes"][nid] = _preserve_stage1_fields(
                state["notes"].get(nid),
                {
                    "bodyHash": body_hash,
                    "dispatchedHash": body_hash,
                    "lastBody": body,
                    "chunks": snapshots[nid],
                    "lastFeedbackKey": last_fb_key,
                    "retryCount": retry_count,
                    "transientRetryCount": int((meta.get("transientRetryCounts") or {}).get(nid) or 0),
                    "syncedAt": now_ms,
                },
            )
    handoff_meta_state = state.setdefault("handoffMeta", {})
    for it in items:
        it_id = str(it.get("id") or "")
        if it_id.startswith("hof-"):
            raw_hof = it_id[4:]
            m_retry = re.search(r"-r(\d+)$", raw_hof)
            base_hid = raw_hof[:m_retry.start()] if m_retry else raw_hof
            h_retry = int(m_retry.group(1)) if m_retry else 0
            if base_hid not in state["ackedHandoffs"]:
                state["ackedHandoffs"].append(base_hid)
            fb_key = (
                hashlib.sha256(_item_to_legacy_feedback(it)["feedbackId"].encode("utf-8")).hexdigest()
                if used_legacy_fallback
                else _ingest_inbox_key(it_id)
            )
            handoff_meta_state[base_hid] = {
                "lastFeedbackKey": fb_key,
                "retryCount": h_retry,
                "syncedAt": now_ms,
            }
    state["ackedHandoffs"] = state["ackedHandoffs"][-500:]
    if revision is not None and not meta.get("pendingUpdates") and not meta.get("hasMoreBacklog"):
        state["lastRevision"] = revision
    save_state(state_file, state)
    print(json.dumps(receipt, ensure_ascii=False, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Sync Blue Cloud For AI notes/handoffs into local OnlyChat")
    parser.add_argument("--dry-run", action="store_true", help="Inspect live Blue Cloud feed and print diff summary without posting")
    parser.add_argument("--once", action="store_true", help="Sync once and update local cursor on receipt")
    parser.add_argument("--onlychat-url", help="Override loopback OnlyChat URL (http://127.0.0.1:<port>)")
    parser.add_argument("--state-file", help="Path to local chunk/cursor JSON state")
    parser.add_argument("--min-chars", type=int, default=15, help="Minimum meaningful added chars for existing notes")
    parser.add_argument("--idle-seconds", type=int, default=180, help="Seconds of no edits before dispatching new requirements")
    parser.add_argument("--max-batch", type=int, default=5, help="Max items to dispatch per poll tick (drains backlog cleanly)")
    parser.add_argument("--boot-onlychat", action="store_true", help="Boot Only Chat app on-demand when actionable requirements are ready")
    parser.add_argument("--baseline-only", action="store_true", help="Treat first-seen notes as baseline-only instead of queueing uncompleted backlog")
    parser.add_argument("--force", action="store_true", help="Bypass cached Blue Cloud revision short-circuit")
    parser.add_argument("--skip-stage1", action="store_true", help="Skip automatic Stage 1 raw-to-structured pass")
    args = parser.parse_args()
    if not args.dry_run and not args.once:
        args.dry_run = True
    args.require_onlychat = not args.boot_onlychat
    try:
        return run_sync(args)
    except Exception as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
