# Focus Fence ↔ BlueCloud Cross-Device Data Exchange Contract

> **Single Source of Truth (SSOT)** — Mac(`VeliMac`), Windows(`FocusFense`), iOS(`Detox`), For AI(`22appmemosquare`), OnlyChat(`my-codex`)가 **동일 BlueCloud 계정**에서 상태를 주고받을 때 키 이름·헤더·슬롯·병합 규칙을 헷갈리지 않기 위한 공식 규약 문서입니다.
> **앞으로 새로운 크로스-디바이스 동기화 기능을 설계·구현할 때는 반드시 이 문서를 먼저 확인하고, 새 키/엔드를 추가하기 전에 여기에 등록하세요.**

---

## 1. 공통 규약 & 헤더 주의사항

- **Base URL**: `https://brainwire-f2gf.onrender.com`
- **인증 헤더**: `Authorization: Bearer <access-token>` (응답 헤더의 토큰 갱신 자동 반영)
- **`x-cloud-app` 및 앱 ID 철자 혼동 금지**:
  - `focus-fense` vs `focus-fence` vs `4vpn` 이 경로/기능마다 다르게 쓰이고 있으므로 임의로 바꾸지 말고 아래 표를 그대로 따릅니다.

| 용도 | HTTP 경로 | `x-cloud-app` 헤더 | 비고 |
| --- | --- | --- | --- |
| FF 차단 규칙·예산 통합 문서 | `GET/PUT api/cloud-state/focus-fense` | `4vpn` (`focusFenseSyncV1`) / `focus-fense` (예산 키들) | 경로는 하이픈 **s**(`focus-fense`) |
| 포모도로 · 잠금 · 휴식 동기화 | `GET/PUT api/cloud-state/pomodoroCloud` | `focus-fence` | `_rev` CAS 적용 |
| 수면·기상 이벤트/설정 | `GET/PUT api/cloud-state/pomodoroWake` | `risesync` / `focus-fence` / `isle` | 이벤트 계약은 아래 B-1; 소비자별 읽기 경로 확인 필요 |
| YouTube 실시간 임대(Lease)/사용량 | `POST api/youtube-budget/grant`, `report`, `api/cloud-state/youtubeUsage/events` | `focus-fense` | `focusFenceYoutubeLeaseDeviceIdV1` |
| For AI 노트 & OS 핸드오프 | `GET/POST /api/user/notes-sync`, `GET/POST/PATCH /api/for-ai/handoffs` | — | UTC ISO 타임스탬프, Rust `sanitizer` 통과 |
| For AI Router 계정 우선순위 | `GET/PUT /api/cloud-state/for_ai_router_priority_v1` | `for-ai` | JWT 계정별 순서 목록; 현재 Brainwire 일반 PUT은 CAS를 보장하지 않아 쓰기 금지 |

---

## 2. 엔드포인트 · JSON 키 레지스트리

### A. `api/cloud-state/focus-fense` (공유 문서 내 Top-Level 키)

한 문서 안에 여러 도메인 키가 공존하므로 **반드시 `GET` 후 자기 도메인 키만 갱신해 `PUT` 해야 하며 다른 키를 덮어쓰면 안 됩니다.**

1. **`focusFenseSyncV1`**
   - **역할**: 차단 규칙, 스케줄, 예외, 허용/차단 목록 동기화 컬렉션
   - **작성/소비**: Windows FocusFense, Mac VeliMac (`MoaCloudRulesSyncService`), iOS Detox
   - **안전 규칙**: 쓰기 후 동일 엔드포인트 Readback으로 `focusFenseSyncV1` 반영 검증

2. **`focusFenseYoutubeBudgetPolicyV1`**
   - **역할**: YouTube 시청 한도 및 제목 허용 정책(`youtubeTitlePolicy` 등)
   - **안전 규칙**: 정책 변경 시 `GET` → 해당 키만 머지 → `PUT` → Readback 검증

3. **`focusFenseYoutubeBudgetV1`**
   - **역할**: YouTube 일별/구간 사용 분(minute intervals) 합산 문서
   - **병합 규칙**: 디바이스별 사용 분 구간을 합집합(Union)으로 합쳐 카운트 누락·역행 방지

4. **`focusFenseAiBudgetV1`**
   - **역할**: AI 사용량(예: 2시간 윈도우 / 20분·90분 제한 등) 분 단위 구간 동기화
   - **병합 규칙**: 로컬 `local` 분 구간 + 리모트 `foreign` 분 구간 합집합 병합 (`PomodoroCoreService` / Windows `AiCrossDeviceSyncService`)

5. **`focusFenseGameBudgetV1`**
   - **역할**: 게임 일일/구간 사용 예산 및 사용 기록 동기화

> **주의 (Google Drive 보조 파일)**: AI 스크린타임 상세 문서는 Google Drive `FocusFense/ai_usage_sync.json` (`mac`/`windows` 슬롯 분리)와 병행 동기화됩니다.

---

### B. `api/cloud-state/pomodoroCloud` (멀티 슬롯 포모도로 문서)

하나의 문서 안에 OS별 스냅샷 슬롯을 분리 보관합니다 (`_rev` CAS 동시성 제어 필수).

- **슬롯 키**:
  - `windowsSnapshot` (레거시 별칭: `winSnapshot`, `pcSnapshot`) — Windows 전용
  - `macSnapshot` — macOS Focus Fence / Auto Pomodoro 전용
  - `iosSnapshot` — iOS Detox 전용
  - `pomodoroCloud` / `snapshot` — 최신 공통 포인터
- **필수 필드** (`shared/pomodoro_core/src/sync.rs` 규약):
  - `deviceId`, `updatedAt`, `timerLogicalUpdatedAtMs`, `timerLogicalUpdatedBy`
  - `timer`: `{ mode ("focus"|"break"|"longBreak"|"idle"), running, startsAt, endsAt, ... }`
  - `settings`: `{ focusMin, breakMin, longBreakMin, sessionsUntilLongBreak, wakeLockEnabled, wakeLockMinutes, wakeLockCutoffMinute, strictLockMode, forcedModeEnabled, lockSchedule, updatedAt }`
- **충돌 해소 우선순위 (`candidate_beats`)**:
  1. **Staleness 가드**: `running == true` 이면서 `now_ms - endsAt > 5분`인 만료 타이머는 무시(채택 금지).
  2. **활성 쉬는 시간 잠금 우선 규칙 (`is_active_break_lock`)**: 어느 한쪽 OS에서 `running == true` 이고 `mode`가 `break`/`longBreak`이며 `endsAt > now_ms`인 **활성 휴식 잠금**이 돌고 있으면, 상대 OS의 `focus`/`idle` 타임스탬프가 더 최근이더라도 **활성 휴식 잠금이 항상 우선 적용**됩니다.
  3. **논리 시계 비교**: 그 외에는 `timerLogicalUpdatedAtMs` → `running` → `startsAt` 순으로 승자 결정.
- **불변식**: `wakeLockEnabled = true`, `autoTimerEnabled = true`, `strictLockMode = true`는 테스트나 리팩토링에서도 절대 `false`로 덮어쓰지 않습니다.

---

### B-1. `api/cloud-state/pomodoroWake` (수면·기상 이벤트)

- **Endpoint**: `GET/PUT /api/cloud-state/pomodoroWake`; payload is account-scoped Blue Cloud state. The source clients currently use distinct `x-cloud-app` values (`risesync`, `focus-fence`, `isle`); preserve each registered client value instead of normalizing the header.
- **Observed event shape**: `wakeEvent` carries an event/correlation ID, `source`, and either `wakeAt` or `sleepAt` as Unix milliseconds. `wakeHistory` retains transitions; Detox and Focus Fence also understand a versioned `wakeCandidate` with a bounded protection projection. Location coordinates are not part of the event shape described by these producers.
- **Settings are currently split across two records**: RiseSync publishes `wakeSettings = { enabled, blockMinutes, updatedAt }` in `pomodoroWake`; consumers may also receive `pomodoroCloud.settings` (`wakeLockEnabled`, `wakeLockMinutes`, `wakeLockCutoffMinute`). Keep the records distinct and never write one record back into the other. For the Detox and macOS Focus Fence consumers, a typed `pomodoroCloud.settings.wakeLockEnabled` is authoritative (including explicit `false`); use `wakeSettings.enabled` only when that field is absent or malformed. Likewise, use numeric `pomodoroCloud.settings.wakeLockMinutes` when present, otherwise use numeric `wakeSettings.blockMinutes`. Other Pomodoro settings and the device's local cutoff policy remain unchanged. This is a read-time compatibility fallback, not a server migration or cross-app write. Cached/offline Detox evaluation must apply the same rule to its cached `settings` and `wakeState`. Focus Fence source now implements the same fallback (`VeliMac/VeliMac/Services/PomodoroWakeLockEnforcementService.swift`, commit `440ed39`); its regression tests were compiled but have not completed because the XCTest runner could not materialize workers.
- **Source boundaries**: RiseSync queues events/settings for later send; Detox fetches the shared event on resume and applies its local lock; Focus Fence reads the event and Pomodoro settings to project local restrictions. Source paths: `RiseSync/Core/WakeSyncService.swift`, `isle/lib/core/block_schedule/pomodoro_wake_lock_sync.dart`, and `VeliMac/VeliMac/Services/PomodoroWakeLockEnforcementService.swift`.
- **Verification boundary**: these source paths do not prove Windows publishes the same baseline, production Blue Cloud durability, push latency, or Mac/iPhone receiver behavior. Record each separately after a fresh readback.

### C. For AI 노트 · 핸드오프 (`api/user/notes-sync`, `api/for-ai/handoffs`)

#### Router 계정 우선순위

- **Endpoint**: `GET/PUT /api/cloud-state/for_ai_router_priority_v1` with `X-Cloud-App: for-ai` and the authenticated Blue Cloud bearer token.
- **Account scope**: the server's authenticated `cloudUserId` scopes the record. The payload contains no credentials, provider status, quota, or user identity.
- **State**: `{ "_rev": 0, "accountIds": [], "deviceId": "...", "updatedAt": "UTC ISO-8601" }`. `accountIds` is the ordered list of Router account IDs (maximum 32, unique, non-empty, at most 160 characters each).
- **Write rule**: GET first, then PUT the complete dedicated record with the returned `_rev`; never reuse a revision after a 409. Keep the local account-scoped copy on network failure. On 409, retain the local order and present the server order for explicit merge/retry.
- **Readback**: a 200 PUT response must include the stored state/revision; the client caches that response by Blue Cloud account. A successful local test is not production durability proof.
- **Current server gate**: the generic Brainwire `cloud-state/:appId` PUT currently increments the stored `_rev` without comparing the caller's `_rev`. Until a dedicated server CAS implementation is deployed and read back, For AI must not send priority PUT requests; its client method fails closed.

#### 작성 중인 For AI 초안

- **Endpoint**: `GET/PUT /api/cloud-state/for_ai_draft_v1` (Bearer token + `X-Cloud-App: for-ai`). This is separate from the note collection and handoff endpoints below.
- **GET** returns `{ state: null }` when no cloud draft exists, or the account-scoped draft with `_rev`.
- **PUT** sends `_rev`, `title`, `body`, `images` (up to 20 image objects with `mimeType` and base64 `dataUri`), and optional `deviceId` / `updatedAt`. Keep the body at or below 4 MiB.
- Successful PUT returns the saved `rev` and `state`. A stale `_rev` returns HTTP 409 with the current server state; retain both drafts and let the user choose before retrying with the returned revision. A missing durable draft worker returns HTTP 503; keep the local draft and do not retry by writing to a different app-state key.
- Do not infer production write/read-after-write from source support or a successful GET.

- **상태 마커 (SSOT)**:
  - 상단 헤더: `<!-- for_ai_stage1_structured:v1 raw_hash=<10hex> -->` (1회만)
  - OS 완료 플래그: `<!-- for_ai_os_status: win=(true|false), mac=(true|false) -->`
  - 하단 종료 마커: `<!-- for_ai_stage1_end -->` (문서 맨 끝 1회만)
- **중복 폭주 방지 & 출처 추적**:
  - 모든 3-Way 병합 및 Stage 1 푸시는 Rust `for_ai_core::sanitizer`를 통과해 중복 줄/문단/마커를 제거하고, `~/Library/Application Support/For_AI/note_mutation_audit.jsonl`에 `writer`, `os`, `noteId`, `anomaly`를 기록합니다.
- **핸드오프 완료 판정 규칙**:
  - OnlyChat의 읽기 전용 분석(`outcomeCode: "result_available_in_only_chat_session"`, `implementationEvidence` 없음)만 끝난 항목은 절대 핸드오프 `status: "completed"`로 올리지 않습니다 (`_is_verified_implementation_completed`).

### D. Doctor AI workout history (`api/cloud-state/doctor-ai-workouts-v1`)

- **Endpoint**: `GET/PUT /api/cloud-state/doctor-ai-workouts-v1` with the Doctor AI BlueCloud bearer token and `x-cloud-app: doctor_food`.
- **Account scope**: private workout history for the authenticated Doctor AI account. iOS Apple Health imports and Mac Doctor AI readers must use this same endpoint/account; do not copy rows into `focus-fense` or `pomodoroCloud`.
- **State**: `{ "_rev": number, "workoutSessions": [...], "focusFenceRewards": {...}, "workoutClan": {...} }`. Each session has a stable `id`, UTC ISO `startedAt`, positive `durationSeconds`, `kind`, and optional `mode`, `title`, `caloriesKcal`, `avgHeartRate`, `distanceKm`, `avgSpeedKmh`, `source`, and supported guided-workout details. Keep `id` stable across retries; clients merge by ID and verify the stored rows with a fresh GET after PUT.
- **Conflict handling**: send the `_rev` returned by GET; on HTTP 409, fetch the new state, merge only new IDs, and retry with the fresh revision, with a bounded retry count. Never replace the whole document from a stale snapshot.
- **HealthKit import**: import only after the user taps the Apple Health action and grants read access. Send normalized workout summaries (date, duration, type, active energy, cycling distance when present); do not send raw HealthKit samples or health profile fields. A missing BlueCloud session keeps the workout local until the user connects their account.
- **Media boundary**: this workout endpoint is not a photo upload contract. Keep food/body images local unless a separately documented, size-bounded media endpoint with explicit user consent is implemented. Do not place base64 photos in `workoutSessions`.
- **Verification boundary**: source support and a successful PUT response do not prove cross-device delivery; verify the exact saved IDs with read-after-write, then verify the Mac consumer separately.

---

## 3. 신규 크로스-디바이스 동기화 추가 시 필수 체크리스트

1. **문서 선등록**: 새 BlueCloud 키나 슬롯을 코드에 쓰기 전에 이 문서(`docs/FF_BLUECLOUD_SYNC_CONTRACT.md`)에 엔드포인트·키 이름·OS별 슬롯·병합 규칙을 먼저 정의한다.
2. **슬롯 격리 + Readback**: 기존 공용 문서(`focus-fense`, `pomodoroCloud`)에 쓸 때는 반드시 `GET` → 자기 키/슬롯만 수정 → `_rev` 유지 `PUT` → 필요 시 Readback 검증을 지키고, 타 OS 슬롯을 통째로 덮어쓰지 않는다.
3. **양 플랫폼 동기화 계약 일치**: Windows(`FocusFense`), Mac(`VeliMac`), iOS(`Detox`)가 동일한 키 문자열(예: `focusFense*`의 `s` 철자 vs `focus-fence`의 `c` 철자)과 타임스탬프 단위(Unix ms vs ISO UTC)를 사용하는지 확인한다.
4. **모호한 추측 금지**: 이미 존재하는 키와 기능이 겹치면 새 키를 임의로 만들지 말고 본 문서의 기존 키를 재사용하거나 확장한다.
