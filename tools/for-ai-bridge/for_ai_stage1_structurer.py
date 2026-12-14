#!/usr/bin/env python3
"""
Stage 1 ("1단계") For AI Raw Colloquial Note Structurer & Cross-OS Handoff Router.

Shared identically across Mac and Windows:
1. Detects Blue Cloud For AI notes still containing unstructured colloquial ("평상어") text.
2. Uses AI (`agy --print`, with local Ollama fallback) + app-ecosystem context to rewrite
   colloquial requests into clear technical specifications and OS-classified checklists
   (Mac / Windows / iOS) while preserving original raw text under `## 📝 원문 (보존)`.
3. Pushes the structured note back to Blue Cloud (`/api/user/notes-sync` in UTC) so Windows,
   Mac, and iOS For AI apps all display the organized checklists and accurate Win/Mac flags.
4. Automatically creates peer-OS Blue Cloud handoffs (`/api/for-ai/handoffs`) for the other
   desktop OS when relevant tasks exist (Mac -> Windows for `windowsTasks`, Windows -> Mac for
   `macTasks`/`iosTasks`).
"""

import argparse
import ctypes
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
import re
import selectors
import shutil
import socket
import subprocess
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from for_ai_handoff import api_request, current_platform, discover_bluecloud_token, time_now_iso

_AUDIT_LOG_PATH = Path.home() / "Library" / "Application Support" / "For_AI" / "note_mutation_audit.jsonl"
_AGY_AUTH_COOLDOWN_PATH = Path.home() / "Library" / "Application Support" / "For_AI" / "agy_stage1_auth_cooldown.json"
_AGY_AUTH_COOLDOWN_SEC = 600
_AGY_AUTH_REQUIRED_RE = re.compile(
    r"(?:Authentication required|Please visit the URL to log in|paste the authorization code)",
    re.IGNORECASE,
)
_RUST_SANITIZER_FN = None
_RUST_FREE_FN = None


def _load_rust_sanitizer():
    global _RUST_SANITIZER_FN, _RUST_FREE_FN
    if _RUST_SANITIZER_FN is not None:
        return _RUST_SANITIZER_FN, _RUST_FREE_FN
    dylib_path = Path(__file__).resolve().parent / "bin" / "libfor_ai_core.dylib"
    if not dylib_path.exists():
        _RUST_SANITIZER_FN = False
        return False, None
    try:
        lib = ctypes.CDLL(str(dylib_path))
        fn = lib.for_ai_sanitize_note_body_json
        fn.argtypes = [
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_int64,
            ctypes.c_char_p,
        ]
        fn.restype = ctypes.c_void_p
        free_fn = lib.for_ai_free_string
        free_fn.argtypes = [ctypes.c_void_p]
        free_fn.restype = None
        _RUST_SANITIZER_FN = fn
        _RUST_FREE_FN = free_fn
    except Exception:
        _RUST_SANITIZER_FN = False
    return _RUST_SANITIZER_FN, _RUST_FREE_FN


def rust_sanitize_note_body(
    raw: str,
    *,
    writer: str = "for_ai_stage1_structurer",
    os_name: str = "",
    note_id: str = "",
    audit: bool = True,
) -> Tuple[str, Optional[Dict[str, Any]]]:
    fn, free_fn = _load_rust_sanitizer()
    if not fn:
        return raw, None
    audit_path = str(_AUDIT_LOG_PATH) if audit else ""
    ts_ms = int(time.time() * 1000)
    ptr = fn(
        raw.encode("utf-8"),
        writer.encode("utf-8"),
        (os_name or current_platform()).encode("utf-8"),
        note_id.encode("utf-8"),
        ts_ms,
        audit_path.encode("utf-8"),
    )
    if not ptr:
        return raw, None
    try:
        payload = json.loads(ctypes.string_at(ptr).decode("utf-8"))
        return str(payload.get("sanitized") or raw), payload
    except Exception:
        return raw, None
    finally:
        if free_fn is not None:
            free_fn(ptr)

STAGE1_MARKER_RE = re.compile(r"<!--\s*for_ai_stage1_structured:v1(?:\s+raw_hash=([0-9a-f]+))?\s*-->", re.I)
STAGE1_END_RE = re.compile(r"<!--\s*for_ai_stage1_end\s*-->", re.I)
DUP_STAGE1_END_RE = re.compile(r"(?:<!--\s*for_ai_stage1_end\s*-->[ \t]*){2,}", re.I)
OS_STATUS_TAG_RE = re.compile(r"<!--\s*for_ai_os_status:\s*win=(true|false)\s*,\s*mac=(true|false)\s*-->", re.I)
EXECUTION_MODE_TAG_RE = re.compile(r"<!--\s*for_ai_execution_mode:\s*(auto|human_guided_ready)\s*-->", re.I)
HUMAN_CONFIRM_TRIGGER_RE = re.compile(r"(컨펌\s*완료|승인\s*완료|진행해|실행해|착수해|\bapproved\b|\bproceed\b)", re.I)
STATUS_FOOTER_LINE_RE = re.compile(r"\[Auto FOR AI 상태\][^\n]*")
INLINE_END_STATUS_RE = re.compile(
    r"(<!--\s*for_ai_stage1_end\s*-->)\s*(?:상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]|모델/실행\s*:|비고\s*:|마지막\s*업데이트\s*:|처리\s*시각\s*:)[^\n]*",
    re.I,
)
SPLICED_DASH_SEPARATOR_RE = re.compile(r"─{10,}[^\n]*")
ORPHAN_AUTO_META_LINE_RE = re.compile(
    r"^\s*(?:[-*]\s*\[[ xX]\]\s*)?(?:상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]|모델/실행\s*:|비고\s*:|마지막\s*업데이트\s*:|처리\s*시각\s*:|─{10,})\s*.*$",
    re.M,
)
AUTO_FOOTER_RE = re.compile(
    r"\n*(?:[-*]\s*\[[ xX]\]\s*)?─── 🤖 Auto FOR AI 처리 현황 ───[\s\S]*?(?:─{10,}[^\n]*|\Z)",
)
RAW_SECTION_RE = re.compile(r"^##\s*📝\s*원문[^\n]*\n[\s\S]*", re.M)
RAW_CODE_BLOCK_RE = re.compile(r"##\s*📝\s*원문[^\n]*\n+```(?:text)?\n([\s\S]*?)\n```", re.M)
CHECKBOX_LINE_RE = re.compile(r"^\s*[-*]\s*\[([ xX])\]\s+(.+)$")

APP_ECOSYSTEM_CONTEXT = """
[Rogan 앱 생태계 및 상호 관계]
- for_ai (MemoSquare, 22appmemosquare): Windows/Mac/iOS 크로스 플랫폼 For AI 요청·메모 앱 (Blue Cloud 동기화, 5GB 첨부, Rust Core, OnlyChat 연동).
- only_chat (my-codex): 로컬 AI 자동화 오케스트레이터/실행 데몬(포트 8899). AI Account Router, Antigravity CLI, Ollama를 묶어 For AI 작업을 자동 분할·실행.
- focus_fence (FF, 4vpnBlocker): Windows/Mac 앱·웹·유튜브·키워드 차단 및 허용 시간 관리 앱 (Chrome/Firefox 확장 포함). detox 및 pomodoro 스케줄과 연동.
- detox (Isle, 11Isle_SNS_contorl/isle): Windows/Mac/iOS SNS/유튜브/웹툰 절제 앱. focus_fence와 디톡스 모드/허용 키워드/취침·기상 시간 연동.
- pomodoro (Auto Pomodoro, PomodoroCage): Windows/Mac/iOS 포모도로 및 기상 후 잠금 보호(`wake_lock`) 타이머. focus_fence·detox에 기상/취침 금지 스케줄 제공.
- risesync (45Auto_Alarm): Mac/iOS 알람·기상 인증 앱. everytime_reminder·errand_radar와 연동.
- everytime_reminder (수업 알리미, 40Evrytime_Reminder): 에브리타임 시간표 연동 수업 알림 (Mac/Windows/iOS).
- errand_radar (챙겨줘, 50Errand_Radar): 일정·심부름·할일 알림 앱.
- threef_browser (3F 브라우저): 집중 전용 브라우저 (유튜브 전체화면, FF 연동).
- secom (세콤): Windows 전용 알바/공고 감시·자동화 앱 (Mac/iOS 미개발).
- plover_steno (속기 키보드): Windows 전용 속기/한글 입력 연동 (Mac 미개발).
- aieb (AIEB / AI Account Router): 계정/모델 라우터(Mac Auto Router = Google Auth형 통합 라우터) 및 브라우저 AI 연동.
- selah (Selah): 성경 앱.
- BlueCloud 크로스-디바이스 동기화 표준 계약(SSOT): Focus Fence · Pomodoro · Detox · For AI 간 계정 동기화/키 명세는 `for_ai` 저장소의 `docs/FF_BLUECLOUD_SYNC_CONTRACT.md`를 정본으로 삼으며, 다른 앱(`detox`/`focus_fence`/`pomodoro`) 작업에서도 해당 문서를 참고합니다.
""".strip()


def sha256_text(text: str) -> str:
    return hashlib.sha256((text or "").encode("utf-8")).hexdigest()


def strip_transient_footers(body: str) -> str:
    cleaned = AUTO_FOOTER_RE.sub("", body or "")
    cleaned = INLINE_END_STATUS_RE.sub(r"\1", cleaned)
    cleaned = STATUS_FOOTER_LINE_RE.sub("", cleaned)
    cleaned = SPLICED_DASH_SEPARATOR_RE.sub("", cleaned)
    cleaned = DUP_STAGE1_END_RE.sub("<!-- for_ai_stage1_end -->", cleaned)
    cleaned = ORPHAN_AUTO_META_LINE_RE.sub("", cleaned)
    cleaned = OS_STATUS_TAG_RE.sub("", cleaned)
    cleaned = re.sub(r"(?:<!--\s*for_ai_stage1_end\s*-->\s*){2,}", "<!-- for_ai_stage1_end -->", cleaned, flags=re.I)
    return cleaned.strip()


def _parse_iso_utc(value: Any) -> Optional[datetime]:
    raw = str(value or "").strip()
    if not raw:
        return None
    try:
        if raw.endswith("Z"):
            raw = raw[:-1] + "+00:00"
        dt = datetime.fromisoformat(raw)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)
    except Exception:
        return None


def _monotonic_utc_iso(existing_iso: Any, now_iso: Optional[str] = None) -> str:
    """Return a UTC ISO timestamp strictly newer than existing_iso (guards +9h naive timestamps)."""
    now_str = now_iso or time_now_iso()
    now_dt = _parse_iso_utc(now_str) or datetime.now(timezone.utc)
    prev_dt = _parse_iso_utc(existing_iso)
    if prev_dt is not None and prev_dt >= now_dt:
        target = prev_dt + timedelta(seconds=1)
    else:
        target = now_dt
    return target.strftime("%Y-%m-%dT%H:%M:%SZ")


def extract_raw_source_for_stage1(clean_body: str) -> str:
    """Extract pure user raw text, avoiding nested Stage-1 headers when re-structuring."""
    marker = STAGE1_MARKER_RE.search(clean_body)
    if not marker:
        return clean_body.strip()

    parts: List[str] = []
    before_marker = clean_body[:marker.start()].strip()
    if before_marker:
        parts.append(before_marker)

    raw_block = RAW_CODE_BLOCK_RE.search(clean_body, marker.end())
    if raw_block:
        inner = raw_block.group(1).strip()
        if inner:
            parts.append(inner)

    end_matches = list(STAGE1_END_RE.finditer(clean_body, marker.end()))
    end_marker = end_matches[-1] if end_matches else None
    if end_marker:
        after_end = clean_body[end_marker.end():].strip()
        if after_end:
            parts.append(after_end)

    joined = "\n\n".join(parts).strip() if parts else clean_body.strip()
    joined = STAGE1_END_RE.sub("", joined)
    joined = re.sub(r"(?:\n*'''\s*)+$", "", joined).strip()
    return joined


def needs_stage1_structuring(title: str, body: str) -> bool:
    """Return True if a note still needs Stage 1 rewriting into clear OS checklists."""
    clean = strip_transient_footers(body)
    non_ws = re.sub(r"\s+", "", clean)
    if len(non_ws) < 12:
        return False

    # Check if already Stage-1 marked and not appended above or below the structured note.
    marker = STAGE1_MARKER_RE.search(clean)
    if marker:
        before_marker = clean[:marker.start()].strip()
        if before_marker:
            # User added new raw lines above our marker -> needs re-structuring.
            return True
        end_matches = list(STAGE1_END_RE.finditer(clean, marker.end()))
        if end_matches:
            after_end = clean[end_matches[-1].end():].strip()
            # Ignore stray escaped fence artifacts (`'''` / ````) left behind by footers.
            after_end_meaningful = re.sub(r"[`'\s]+", "", after_end)
            if len(after_end_meaningful) >= 12:
                # User appended new raw lines below the preserved raw block -> needs re-structuring.
                return True
        return False

    # Already cleanly formatted markdown (starts with `# ` heading and has checklists, no raw prose outside lists).
    lines = [ln.strip() for ln in clean.splitlines() if ln.strip()]
    if lines and lines[0].startswith("#") and any(CHECKBOX_LINE_RE.match(ln) for ln in lines):
        raw_prose_lines = [
            ln for ln in lines
            if not ln.startswith("#")
            and not ln.startswith("-")
            and not ln.startswith("*")
            and not ln.startswith("---")
            and not ln.startswith("<!--")
        ]
        # Allow up to 2 short subtitle lines in already-structured spec notes.
        if len(raw_prose_lines) <= 2 and sum(len(x) for x in raw_prose_lines) <= 120:
            return False

    return True


def _extract_json_object(raw_text: str) -> Optional[Dict[str, Any]]:
    text = (raw_text or "").strip()
    if not text:
        return None
    # Strip markdown code fences if present.
    fence = re.search(r"```(?:json)?\s*(\{[\s\S]*\})\s*```", text)
    if fence:
        text = fence.group(1).strip()
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except Exception:
        start = text.find("{")
        end = text.rfind("}")
        if start >= 0 and end > start:
            try:
                obj = json.loads(text[start : end + 1])
                return obj if isinstance(obj, dict) else None
            except Exception:
                return None
        return None


def _compact_raw_for_stage1(raw_clean_body: str, max_chars: int = 6000) -> str:
    """Deduplicate repeated lines and drop already-completed [x] items before Stage 1,
    while preserving Notion-style block headers and inline image markers."""
    seen = set()
    kept: List[str] = []
    skip_completed_images = False
    for ln in (raw_clean_body or "").splitlines():
        s = ln.strip()
        if not s:
            skip_completed_images = False
            continue
        if re.match(r"^[-*]\s*\[[xX]\]", s):
            skip_completed_images = True
            continue
        if re.match(r"^!\[[^\]]*\]\([^)]+\)$", s):
            if skip_completed_images:
                continue
            kept.append(s)
            continue
        if re.match(r"^<!--\s*for_ai_block:[A-Za-z0-9_-]+\s*-->$", s, re.I):
            skip_completed_images = False
            kept.append(s)
            continue
        skip_completed_images = False
        key = re.sub(r"\s+", " ", s)
        if key in seen:
            continue
        seen.add(key)
        kept.append(s)
    return "\n".join(kept)[:max_chars]


def _build_stage1_prompt(title: str, raw_clean_body: str) -> str:
    trimmed = _compact_raw_for_stage1(raw_clean_body, max_chars=6000)
    return f"""다음은 사용자가 For AI 메모 앱에 평상어로 자유롭게 적은 요청사항입니다.
오타·구어체·생략된 맥락을 앱 생태계와 관계를 바탕으로 정확히 해석해 **명료한 개발 요구사항**으로 정리하고, 실행해야 할 작업을 **OS별(`windowsTasks`, `macTasks`, `iosTasks`) 체크리스트**로 분류하세요.

{APP_ECOSYSTEM_CONTEXT}

판별 규칙:
1. **기능 기획 우선 (평상어 -> 명확한 기능 명세)**:
   - 평상어/오타를 그대로 체크리스트로 쪼개지 말고, 먼저 **"무슨 기능을 왜, 어떻게 만들 것인지"**를 `featureGoal`과 `featureSpecs`로 명확히 기획·정의하세요.
   - `featureSpecs`에는 구현할 기능의 구체적 동작, 입력/출력 또는 사용자 흐름, 완료 기준(Acceptance Criteria)을 담으세요.
2. **작업 순서 분류 및 정렬 (효율·정확성 기준)**:
   - 각 OS별 할 일(`windowsTasks`, `macTasks`, `iosTasks`)의 모든 항목은 반드시 아래 4단계 접두사 중 하나를 붙여 **선행 의존성 순서대로** 정렬하세요:
     - `[1. 기반/데이터]` 스키마, 모델, 설정, API 계약, 공통 상태 (가장 먼저)
     - `[2. 핵심 로직]` 서비스, 백엔드, 동기화, CLI/MCP 핵심 구현
     - `[3. UI/연동]` 화면(UI), 클라이언트 연동, 타 앱 훅
     - `[4. 검증/배포]` 단위/통합 테스트, 빌드/린트, 배포 및 동작 확인 (가장 마지막)
   - `executionOrder`에는 전체 작업의 권장 실행 순서(병렬 가능 구간 포함)를 단계별로 요약하세요.
   - 각 항목은 개발 에이전트가 바로 코드 수정에 착수할 수 있는 명확하고 구체적인 한국어 문장으로 작성하세요(한 항목 = 한 실행 단위, 1~2줄).
3. 앱 관계("FF x detox", "포모도로와 디톡스 연동", "Mac Auto router ~ google auth처럼")를 명확히 풀어서 설명하세요.
4. OS 귀속 (효율화 원칙):
   - Mac/iOS에서 작업할 항목은 `macTasks`/`iosTasks`에만 넣고, **노트에서 명시적으로 Windows 작업(`윈도우`, `Windows`, `크로스 OS`, `양쪽 다`, `secom`, `plover_steno`)을 요구한 경우에만** `windowsTasks`에 배치하세요. 불필요하게 Mac 작업을 Windows로 중복 동기화하지 마세요.
   - "ios도", "아이폰에서도" 또는 iOS 전용 기능이면 `iosTasks`에도 명확히 넣으세요.
   - `secom`, `속기 키보드(plover_steno)` 또는 노트에서 명시적으로 "맥은 안함/윈도우만"이라고 한 작업은 `windowsTasks`에만 넣고 `macTasks`에는 넣지 마세요.
   - 이미 `[x]`로 완료 체크된 기존 항목이 있으면 해당 항목은 중복 미완료로 다시 만들지 마세요.
5. `primaryApp`은 `for_ai`, `only_chat`, `focus_fence`, `detox`, `pomodoro`, `risesync`, `everytime_reminder`, `errand_radar`, `threef_browser`, `secom`, `plover_steno`, `aieb`, `selah` 중 가장 핵심 앱 1개를 고르세요.
6. 노트에 `<!-- for_ai_block:... -->` 블록 또는 특정 요청 줄 아래/근처에 `![사진](파일명)` 등 이미지 마커가 있으면 해당 작업 항목 문자열 안에 `![사진](파일명)`을 그대로 함께 포함해 이미지 맥락이 유지되게 하세요.
7. `executionMode` 판별 (사람 개입 & 블루프린트 준비 모드):
   - 명확한 단일 버그 수정·로컬 코드 수정·설정 조정 등 Auto FOR AI가 추가 확인 없이 단독으로 완수할 수 있는 작업이면 `"executionMode": "auto"`.
   - 반면 기획/UX 방향 결정, 외부 로그인·결제·앱심사 등 수동 개입, 대규모 구조 설계·리팩토링, 또는 피드백을 바탕으로 계획을 세우고 인간이 AI를 돌리며 단계별로 컨펌해야 하는 작업(Auto FOR AI 단독 완수가 어렵거나 위험한 작업)이면 `"executionMode": "human_guided"`로 분류하세요.
   - `"human_guided"`일 때는 사람이 바로 컨펌하며 착수할 수 있도록 `"humanInterventionReason"`, `"feedbackPlan"`, `"blueprint"`, `"confirmQuestions"`를 충실하게 작성하세요.

노트 제목: {title}
노트 원문:
\"\"\"
{trimmed}
\"\"\"

반드시 아래 JSON 스키마만 출력하세요(설명·코드블록 밖 텍스트 금지):
{{
  "summaryTitle": "명확히 정리된 한 줄 제목",
  "primaryApp": "대표 앱 id",
  "relatedApps": ["연관 앱 id 목록"],
  "appRelationSummary": "앱 간 관계 및 전체 핵심 목표 1~2문장 요약",
  "featureGoal": "이 작업으로 구현할 핵심 기능과 해결하려는 문제 1~2문장",
  "featureSpecs": ["구체적 기능 명세 1 (동작/흐름/완료기준)", "..."],
  "executionOrder": ["1단계: [1. 기반/데이터] ...", "2단계: [2. 핵심 로직] ..."],
  "executionMode": "auto | human_guided",
  "humanInterventionReason": "자동 실행 대신 사람 개입/컨펌이 필요한 이유 1문장 (auto면 빈 문자열)",
  "feedbackPlan": ["피드백을 반영한 앞으로의 단계별 계획 1", "..."],
  "blueprint": ["핵심 아키텍처·영향 모듈·구현 블루프린트 1", "..."],
  "confirmQuestions": ["인간이 AI를 돌리며 컨펌할 핵심 확인/결정 사항 1", "..."],
  "windowsTasks": ["[1. 기반/데이터] 명시적으로 Windows가 필요한 할 일만 (불필요하면 빈 배열)"],
  "macTasks": ["[1. 기반/데이터] Mac에서 구현/수정할 명확한 할 일 1", "..."],
  "iosTasks": ["[2. 핵심 로직] iOS에서 구현/수정할 명확한 할 일 1", "..."]
}}"""


def _resolve_agy_bin() -> Optional[str]:
    for name in ("agy", "agy.cmd"):
        found = shutil.which(name)
        if found:
            return found
    local_agy = Path.home() / ".local/bin/agy"
    if local_agy.exists():
        return str(local_agy)
    return None


def _is_agy_auth_cooldown_active(cooldown_path: Path = _AGY_AUTH_COOLDOWN_PATH) -> bool:
    try:
        if not cooldown_path.exists():
            return False
        data = json.loads(cooldown_path.read_text(encoding="utf-8"))
        until = float(data.get("cooldownUntil") or 0)
        return time.time() < until
    except Exception:
        return False


def _set_agy_auth_cooldown(active: bool, cooldown_path: Path = _AGY_AUTH_COOLDOWN_PATH) -> None:
    try:
        if not active:
            if cooldown_path.exists():
                cooldown_path.unlink()
            return
        cooldown_path.parent.mkdir(parents=True, exist_ok=True)
        cooldown_path.write_text(
            json.dumps({"cooldownUntil": time.time() + _AGY_AUTH_COOLDOWN_SEC, "reason": "authentication_required"}),
            encoding="utf-8",
        )
    except Exception:
        pass


def _call_agy_text(prompt: str, timeout_s: int = 60) -> Optional[str]:
    if _is_agy_auth_cooldown_active():
        return None
    agy_bin = _resolve_agy_bin()
    if not agy_bin:
        return None
    settings_json = json.dumps({
        "permissions": {
            "deny": ["command(*)", "read_file(*)", "write_file(*)", "edit_file(*)", "read_url(*)", "execute_url(*)", "mcp(*)"]
        }
    })
    cmd = [
        agy_bin,
        "--output-format", "text",
        "--model", os.environ.get("FOR_AI_STAGE1_MODEL", "gemini-4-hydrogen-medium"),
        "--disable-slash-commands",
        "--print-timeout", f"{timeout_s}s",
        "--settings", settings_json,
        f"--print={prompt}",
    ]
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    chunks: List[str] = []
    deadline = time.monotonic() + timeout_s + 10
    sel = selectors.DefaultSelector()
    try:
        if proc.stdout is not None:
            sel.register(proc.stdout, selectors.EVENT_READ)
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    proc.kill()
                    proc.wait(timeout=5)
                    return None
                events = sel.select(timeout=min(remaining, 1.0))
                if not events:
                    if proc.poll() is not None:
                        break
                    continue
                chunk = proc.stdout.readline()
                if not chunk:
                    if proc.poll() is not None:
                        break
                    continue
                chunks.append(chunk)
                if _AGY_AUTH_REQUIRED_RE.search(chunk):
                    _set_agy_auth_cooldown(True)
                    proc.terminate()
                    try:
                        proc.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait(timeout=3)
                    return None
        rc = proc.wait(timeout=max(1, int(deadline - time.monotonic())))
    except Exception:
        try:
            proc.kill()
            proc.wait(timeout=3)
        except Exception:
            pass
        return None
    finally:
        sel.close()
    if rc != 0:
        return None
    _set_agy_auth_cooldown(False)
    return "".join(chunks)


def _call_ollama_text(prompt: str, timeout_s: int = 60) -> Optional[str]:
    model = os.environ.get("FOR_AI_STAGE1_OLLAMA_MODEL", "mistral:7b")
    try:
        req = urllib.request.Request(
            "http://127.0.0.1:11434/api/generate",
            data=json.dumps({"model": model, "prompt": prompt, "stream": False, "format": "json"}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout_s) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
        return str(payload.get("response") or "")
    except Exception:
        return None


def _clean_task_list(items: Any) -> List[str]:
    if not isinstance(items, list):
        return []
    out: List[str] = []
    seen = set()
    for raw in items:
        s = re.sub(r"^\s*[-*]\s*\[[ xX]\]\s*", "", str(raw or "")).strip()
        s = re.sub(r"\s+", " ", s)
        if not s or s.lower() in seen:
            continue
        seen.add(s.lower())
        out.append(s)
    return out[:15]


_PHASE_PREFIX_RE = re.compile(r"^\[([1-4])\.\s*([^\]]+)\]")


def _sort_tasks_by_phase(tasks: List[str]) -> List[str]:
    """Sort tasks stably by execution phase [1..4] so dependencies run first."""
    def _phase_key(item: str) -> int:
        m = _PHASE_PREFIX_RE.match(item.strip())
        if m:
            return int(m.group(1))
        return 2
    return sorted(tasks, key=_phase_key)


def structure_note_with_ai(title: str, raw_clean_body: str, timeout_s: int = 60) -> Optional[Dict[str, Any]]:
    prompt = _build_stage1_prompt(title, raw_clean_body)
    for caller in (_call_agy_text, _call_ollama_text):
        try:
            raw_out = caller(prompt, timeout_s=timeout_s)
        except Exception:
            raw_out = None
        parsed = _extract_json_object(raw_out or "")
        if not parsed:
            continue
        win_tasks = _sort_tasks_by_phase(_clean_task_list(parsed.get("windowsTasks")))
        mac_tasks = _sort_tasks_by_phase(_clean_task_list(parsed.get("macTasks")))
        ios_tasks = _sort_tasks_by_phase(_clean_task_list(parsed.get("iosTasks")))
        feature_goal = str(parsed.get("featureGoal") or "").strip()[:500]
        feature_specs = _clean_task_list(parsed.get("featureSpecs"))[:8]
        execution_order = _clean_task_list(parsed.get("executionOrder"))[:8]
        raw_mode = str(parsed.get("executionMode") or "auto").strip().lower()
        human_reason = str(parsed.get("humanInterventionReason") or "").strip()[:300]
        feedback_plan = _clean_task_list(parsed.get("feedbackPlan"))[:6]
        blueprint = _clean_task_list(parsed.get("blueprint"))[:6]
        confirm_questions = _clean_task_list(parsed.get("confirmQuestions"))[:5]
        is_human_guided = (
            raw_mode in ("human_guided", "human", "manual", "confirm", "blueprint_only")
            or (raw_mode != "auto" and bool(human_reason or confirm_questions))
        )
        execution_mode = "human_guided" if is_human_guided else "auto"
        has_prep_content = bool(feedback_plan or blueprint or confirm_questions)
        if not (win_tasks or mac_tasks or ios_tasks or (execution_mode == "human_guided" and has_prep_content)):
            continue
        return {
            "summaryTitle": str(parsed.get("summaryTitle") or title).strip()[:120] or title,
            "primaryApp": str(parsed.get("primaryApp") or "for_ai").strip().lower()[:40],
            "relatedApps": [str(x).strip().lower()[:40] for x in (parsed.get("relatedApps") or []) if str(x).strip()][:8],
            "appRelationSummary": str(parsed.get("appRelationSummary") or "").strip()[:500],
            "featureGoal": feature_goal,
            "featureSpecs": feature_specs,
            "executionOrder": execution_order,
            "executionMode": execution_mode,
            "humanInterventionReason": human_reason,
            "feedbackPlan": feedback_plan,
            "blueprint": blueprint,
            "confirmQuestions": confirm_questions,
            "windowsTasks": win_tasks,
            "macTasks": mac_tasks,
            "iosTasks": ios_tasks,
        }
    return None


def render_structured_note(
    raw_clean_body: str,
    structured: Dict[str, Any],
    raw_hash: str,
    prior_body: str = "",
) -> str:
    win_tasks: List[str] = structured.get("windowsTasks") or []
    mac_tasks: List[str] = structured.get("macTasks") or []
    ios_tasks: List[str] = structured.get("iosTasks") or []

    # Preserve existing checked items (`- [x] ...`) from prior_body/raw_clean_body if any.
    existing_done: List[str] = []
    seen_done = set()
    for ln in (prior_body or raw_clean_body).splitlines():
        m = CHECKBOX_LINE_RE.match(ln)
        if m and m.group(1).lower() == "x":
            item = m.group(2).strip()
            if (
                item.startswith("─── 🤖 Auto FOR AI")
                or item.startswith("[Auto FOR AI 상태]")
                or ORPHAN_AUTO_META_LINE_RE.match(item)
                or re.match(r"^─{3,}\s*$", item)
            ):
                continue
            if item.lower() not in seen_done:
                seen_done.add(item.lower())
                existing_done.append(item)

    has_win = len(win_tasks) > 0
    has_mac_work = len(mac_tasks) > 0 or len(ios_tasks) > 0
    win_done_flag = "false" if has_win else "true"
    mac_done_flag = "false" if has_mac_work else "true"

    primary_app = structured.get("primaryApp") or "for_ai"
    related = [a for a in (structured.get("relatedApps") or []) if a != primary_app]
    rel_line = f"`{primary_app}`" + (f" (연관: {', '.join(f'`{r}`' for r in related)})" if related else "")

    execution_mode = str(structured.get("executionMode") or "auto").strip().lower()
    is_human_guided = execution_mode == "human_guided"
    human_reason = str(structured.get("humanInterventionReason") or "").strip()
    feedback_plan: List[str] = structured.get("feedbackPlan") or []
    blueprint: List[str] = structured.get("blueprint") or []
    confirm_questions: List[str] = structured.get("confirmQuestions") or []

    lines: List[str] = [
        f"<!-- for_ai_stage1_structured:v1 raw_hash={raw_hash[:10]} -->",
        f"<!-- for_ai_os_status: win={win_done_flag}, mac={mac_done_flag} -->",
        *(["<!-- for_ai_execution_mode: human_guided_ready -->"] if is_human_guided else []),
        f"# 📋 {structured.get('summaryTitle') or '요구사항 정리'}",
        "",
        *(
            [
                "> 🧭 **작업 착수 준비 완료!** (인간 컨펌 대기 · Auto FOR AI 자동 실행 보류 — 아래 블루프린트/계획 확인 후 '컨펌 완료, 진행해'를 남기거나 직접 AI와 진행하세요)",
                "",
            ]
            if is_human_guided
            else []
        ),
        f"- **대상 앱**: {rel_line}",
    ]
    if structured.get("appRelationSummary"):
        lines.append(f"- **핵심 의도**: {structured['appRelationSummary']}")
    lines.append("")

    feature_goal = str(structured.get("featureGoal") or "").strip()
    feature_specs: List[str] = structured.get("featureSpecs") or []
    execution_order: List[str] = structured.get("executionOrder") or []

    if feature_goal or feature_specs:
        lines.append("## 🎯 기능 기획 명세 (Feature Spec)")
        if feature_goal:
            lines.append(f"- **기획 목표**: {feature_goal}")
        for spec in feature_specs:
            lines.append(f"- {spec}")
        lines.append("")

    if execution_order:
        lines.append("## 🔀 권장 작업 순서 (효율·정확성 기준)")
        for idx, step in enumerate(execution_order, 1):
            lines.append(f"{idx}. {step}")
        lines.append("")

    if is_human_guided:
        if human_reason:
            lines.append("## 🤝 사람 개입 필요 사유")
            lines.append(f"- {human_reason}")
            lines.append("")
        if feedback_plan:
            lines.append("## 🗺️ 앞으로의 계획 (피드백 반영)")
            for idx, item in enumerate(feedback_plan, 1):
                lines.append(f"{idx}. {item}")
            lines.append("")
        if blueprint:
            lines.append("## 📐 작업 블루프린트 (Blueprint)")
            for item in blueprint:
                lines.append(f"- {item}")
            lines.append("")
        if confirm_questions:
            lines.append("## ✅ 인간 컨펌 체크포인트")
            for item in confirm_questions:
                lines.append(f"- [ ] {item}")
            lines.append("")

    if win_tasks:
        lines.append("## 🖥️ Windows 할 일 [Windows]")
        for t in win_tasks:
            lines.append(f"- [ ] {t}")
        lines.append("")

    if mac_tasks:
        lines.append("## 🍎 Mac 할 일 [Mac]")
        for t in mac_tasks:
            lines.append(f"- [ ] {t}")
        lines.append("")

    if ios_tasks:
        lines.append("## 📱 iOS 할 일 [iOS]")
        for t in ios_tasks:
            lines.append(f"- [ ] {t}")
        lines.append("")

    if existing_done:
        lines.append("## ✅ 기존 완료 항목")
        for t in existing_done:
            lines.append(f"- [x] {t}")
        lines.append("")

    raw_safe = STAGE1_END_RE.sub("", raw_clean_body)
    raw_safe = STAGE1_MARKER_RE.sub("", raw_safe)
    raw_safe = OS_STATUS_TAG_RE.sub("", raw_safe)
    raw_safe = EXECUTION_MODE_TAG_RE.sub("", raw_safe).replace("```", "'''").strip()
    raw_safe, _ = rust_sanitize_note_body(raw_safe, writer="stage1_raw_section", audit=False)
    lines.extend([
        "---",
        "## 📝 원문 (보존)",
        "```text",
        raw_safe,
        "```",
        "<!-- for_ai_stage1_end -->",
    ])
    rendered = "\n".join(lines).strip()
    rendered, _ = rust_sanitize_note_body(rendered, writer="stage1_render", audit=False)
    return rendered


def _send_peer_handoff(
    token: str,
    note: Dict[str, Any],
    structured: Dict[str, Any],
    target_os: str,
) -> Dict[str, Any]:
    nid = str(note.get("id") or "")
    primary_app = str(structured.get("primaryApp") or "for_ai")
    summary_title = str(structured.get("summaryTitle") or note.get("title") or nid)
    if target_os == "windows":
        tasks = structured.get("windowsTasks") or []
        label = "Win"
    else:
        tasks = [*(structured.get("macTasks") or []), *(structured.get("iosTasks") or [])]
        label = "Mac/iOS"

    instructions_lines = [
        f"[1단계 AI 구조화 · {label} 전담 전달]",
        f"노트 ID: {nid}",
        f"대표 앱: {primary_app}",
    ]
    if structured.get("appRelationSummary"):
        instructions_lines.append(f"맥락 요약: {structured['appRelationSummary']}")
    instructions_lines.append("")
    instructions_lines.append(f"### {label} 실행 체크리스트")
    for t in tasks:
        instructions_lines.append(f"- [ ] {t}")

    payload = {
        "title": f"[1단계 · {label}] {summary_title}"[:160],
        "instructions": "\n".join(instructions_lines),
        "project": primary_app,
        "sourceDevice": socket.gethostname(),
        "sourcePlatform": current_platform(),
        "targetPlatform": target_os,
        "noteId": nid,
    }
    return api_request("POST", "/api/for-ai/handoffs", token, payload=payload)


def _has_open_stage1_handoff(
    handoffs: List[Dict[str, Any]],
    note_id: str,
    target_os: str,
) -> bool:
    target_norm = (target_os or "").strip().lower()
    for h in handoffs or []:
        if not isinstance(h, dict):
            continue
        if str(h.get("noteId") or "").strip() != note_id:
            continue
        if str(h.get("targetPlatform") or "").strip().lower() != target_norm:
            continue
        status = str(h.get("status") or "pending").strip().lower()
        if status not in ("pending", "in_progress", "queued", "active"):
            continue
        title = str(h.get("title") or "").strip()
        if title.startswith("[1단계"):
            return True
    return False


def run_stage1_pass(
    notes_resp: Dict[str, Any],
    state: Dict[str, Any],
    blue_token: str,
    *,
    max_per_tick: int = 2,
    dry_run: bool = False,
    only_note_prefix: str = "",
    existing_handoffs: Optional[List[Dict[str, Any]]] = None,
) -> Dict[str, Any]:
    """
    Find notes still needing Stage 1 structuring, rewrite them cleanly with OS classification,
    push updated notes to Blue Cloud, update `notes_resp` & `state` in place, and auto-send
    peer-OS handoffs (Mac -> Windows for `windowsTasks`, Windows -> Mac for `macTasks`/`iosTasks`).
    """
    plat = current_platform()
    is_mac = plat in ("mac", "darwin", "macos")
    is_win = plat.startswith("win")
    note_state = state.setdefault("notes", {})
    notes = notes_resp.get("notes") or []
    handoffs_cache: Optional[List[Dict[str, Any]]] = (
        list(existing_handoffs) if existing_handoffs is not None else None
    )

    updated_notes: List[Dict[str, Any]] = []
    dispatched_handoffs: List[Dict[str, Any]] = []
    inspected: List[Dict[str, Any]] = []

    processed = 0
    for n in notes:
        if max_per_tick > 0 and processed >= max_per_tick:
            break
        nid = str(n.get("id") or "").strip()
        if not nid:
            continue
        if only_note_prefix and not nid.startswith(only_note_prefix):
            continue
        raw_body = str(n.get("body") or "")
        title_str = str(n.get("title") or nid)
        if not needs_stage1_structuring(title_str, raw_body):
            continue

        raw_clean = strip_transient_footers(raw_body)
        raw_source = extract_raw_source_for_stage1(raw_clean)
        raw_hash = sha256_text(raw_source)
        prev = dict(note_state.get(nid) or {})
        if prev.get("stage1RawHash") == raw_hash and STAGE1_MARKER_RE.search(raw_body):
            continue

        processed += 1
        if dry_run:
            inspected.append({"noteId": nid, "title": title_str, "rawLen": len(raw_source)})
            continue

        structured = structure_note_with_ai(title_str, raw_source)
        if not structured:
            continue

        new_body = render_structured_note(raw_source, structured, raw_hash, prior_body=raw_clean)
        new_body, _ = rust_sanitize_note_body(
            new_body,
            writer="for_ai_stage1_structurer",
            os_name=plat,
            note_id=nid,
            audit=True,
        )
        new_title = title_str if str(n.get("title") or "").strip() else structured["summaryTitle"]
        now_utc = _monotonic_utc_iso(n.get("updatedAt"))

        updated_note = dict(n)
        updated_note["title"] = new_title
        updated_note["body"] = new_body
        updated_note["updatedAt"] = now_utc
        updated_note["lastModifiedByDevice"] = socket.gethostname()
        updated_note["lastModifiedByPlatform"] = plat

        push_resp = api_request(
            "POST",
            "/api/user/notes-sync",
            blue_token,
            payload={
                "notes": [updated_note],
                "deletedIds": [],
                "deviceId": socket.gethostname(),
                "platform": plat,
                "updatedAt": now_utc,
            },
        )
        if isinstance(push_resp, dict) and push_resp.get("revision") is not None:
            notes_resp["revision"] = push_resp["revision"]

        n["title"] = new_title
        n["body"] = new_body
        n["updatedAt"] = now_utc
        n["lastModifiedByPlatform"] = plat

        exec_mode = str(structured.get("executionMode") or "auto").strip().lower()
        new_post_hash = sha256_text(new_body.strip())
        prev["stage1RawHash"] = raw_hash
        prev["stage1PostHash"] = new_post_hash
        prev["stage1Summary"] = {
            "primaryApp": structured["primaryApp"],
            "executionMode": exec_mode,
            "windowsCount": len(structured["windowsTasks"]),
            "macCount": len(structured["macTasks"]),
            "iosCount": len(structured["iosTasks"]),
        }

        if exec_mode != "human_guided" and is_mac and structured["windowsTasks"] and prev.get("stage1WinHandoffHash") != raw_hash:
            if handoffs_cache is None:
                try:
                    handoffs_cache = list((api_request("GET", "/api/for-ai/handoffs", blue_token) or {}).get("handoffs") or [])
                except Exception:
                    handoffs_cache = []
            if _has_open_stage1_handoff(handoffs_cache, nid, "windows"):
                prev["stage1WinHandoffHash"] = raw_hash
            else:
                try:
                    h_res = _send_peer_handoff(blue_token, n, structured, "windows")
                    prev["stage1WinHandoffHash"] = raw_hash
                    if isinstance(h_res, dict) and isinstance(h_res.get("handoff"), dict):
                        handoffs_cache.append(h_res["handoff"])
                    dispatched_handoffs.append({
                        "noteId": nid,
                        "to": "windows",
                        "handoffId": (h_res.get("handoff") or {}).get("id") if isinstance(h_res, dict) else None,
                        "tasks": len(structured["windowsTasks"]),
                    })
                except Exception:
                    pass
        elif exec_mode != "human_guided" and is_win and (structured["macTasks"] or structured["iosTasks"]) and prev.get("stage1MacHandoffHash") != raw_hash:
            if handoffs_cache is None:
                try:
                    handoffs_cache = list((api_request("GET", "/api/for-ai/handoffs", blue_token) or {}).get("handoffs") or [])
                except Exception:
                    handoffs_cache = []
            if _has_open_stage1_handoff(handoffs_cache, nid, "mac"):
                prev["stage1MacHandoffHash"] = raw_hash
            else:
                try:
                    h_res = _send_peer_handoff(blue_token, n, structured, "mac")
                    prev["stage1MacHandoffHash"] = raw_hash
                    if isinstance(h_res, dict) and isinstance(h_res.get("handoff"), dict):
                        handoffs_cache.append(h_res["handoff"])
                    dispatched_handoffs.append({
                        "noteId": nid,
                        "to": "mac",
                        "handoffId": (h_res.get("handoff") or {}).get("id") if isinstance(h_res, dict) else None,
                        "tasks": len(structured["macTasks"]) + len(structured["iosTasks"]),
                    })
                except Exception:
                    pass

        note_state[nid] = prev
        updated_notes.append({
            "noteId": nid,
            "title": new_title,
            "summaryTitle": structured["summaryTitle"],
            "primaryApp": structured["primaryApp"],
            "executionMode": exec_mode,
            "windowsTasks": len(structured["windowsTasks"]),
            "macTasks": len(structured["macTasks"]),
            "iosTasks": len(structured["iosTasks"]),
        })

    return {
        "ok": True,
        "platform": plat,
        "dryRun": dry_run,
        "candidateCount": len(inspected) if dry_run else len(updated_notes),
        "candidates": inspected,
        "updatedNotes": updated_notes,
        "dispatchedHandoffs": dispatched_handoffs,
    }


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Stage 1: Structure raw For AI notes and dispatch peer-OS handoffs")
    parser.add_argument("--dry-run", action="store_true", help="List notes needing Stage 1 without modifying Blue Cloud")
    parser.add_argument("--apply", action="store_true", help="Structure notes and push updates to Blue Cloud")
    parser.add_argument("--limit", type=int, default=20, help="Max notes to structure per run")
    parser.add_argument("--note-id", default="", help="Optional note ID prefix filter")
    parser.add_argument("--state-file", default="", help="Override state file path")
    args = parser.parse_args(argv)

    from for_ai_onlychat_sync import default_state_file, load_state, save_state

    token = discover_bluecloud_token()
    state_path = Path(args.state_file).expanduser().resolve() if args.state_file else default_state_file()
    state = load_state(state_path)
    notes_resp = api_request("GET", "/api/user/notes-sync", token)

    dry = args.dry_run or not args.apply
    res = run_stage1_pass(
        notes_resp,
        state,
        token,
        max_per_tick=args.limit,
        dry_run=dry,
        only_note_prefix=args.note_id.strip(),
    )
    if not dry and (res["updatedNotes"] or res["dispatchedHandoffs"]):
        save_state(state_path, state)
    print(json.dumps(res, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
