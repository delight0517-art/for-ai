# `plover_steno` OnlyChat(8899) + `aieb` 저가형 튜터 라우팅 연동 규격

## 1. 목적
초보자용 속기 키보드(`plover_steno`) 체크포인트 학습 중 발생하는 Q&A 질의를 `only_chat`(루프백 포트 `8899`)과 `aieb`(AI Account Router)로 전달할 때, 고비용 모델 소모를 방지하고 가성비/로컬 저비용 모델을 기본 선택하도록 라우팅 프로파일과 연동 규격을 정의합니다.

## 2. 기본 라우팅 프로파일 (`plover_steno_tutor_low_cost`)
- `profileId`: `plover_steno_tutor_low_cost`
- `appId`: `plover_steno`
- `onlyChatEndpoint`: `http://127.0.0.1:8899` (`onlyChatPort`: `8899`)
- `routerTarget`: `aieb`
- `costTier`: `low_cost`
- `taskScope`: `steno_tutor_qa`
- **선호 모델 우선순위 (`preferredModels`)**:
  1. `qwen2.5:3b` (로컬 Ollama `ollama-local`, 무과금/저비용 우선)
  2. `gemini-4-hydrogen-low`
  3. `gemini-4-neon-low`
  4. `gemini-4-carbon-low`
  5. `gpt-5.6-luna`
- **기본 제외 고비용 모델 (`excludedExpensiveModels`)**:
  - `claude-opus-5-5-high`, `claude-opus-5-5-medium`, `gemini-4-hydrogen-xhigh`, `gemini-4-neon-xhigh`
- **예산 정책 (`budgetPolicy`)**:
  - `maxTokens`: `1024`, `temperature`: `0.2`
  - `preferLocalWhenHealthy`: `true`
  - `autoFallbackOnQuotaLimit`: `true`
  - `escalateOnlyOnExplicitRequest`: `true`

## 3. OnlyChat(8899) + `aieb` 연동 엔드포인트 및 페이로드
- **상태 조회**: `GET http://127.0.0.1:8899/api/status`
  - `accountRouter.accounts` 및 `tiers`의 `enabled`, `quotaThrottled`, `availability`, `localAi.cooldownUntil`을 검사해 비차단 저비용 모델을 선택합니다.
- **질의/피드백 수신**:
  - 기본: `POST http://127.0.0.1:8899/api/forai-feedback/ingest`
  - 레거시 폴백: `POST http://127.0.0.1:8899/api/integrations/for-ai/feedback`
- **IPC/HTTP 봉투 규격 (`build_plover_tutor_query_envelope`)**:
  - `v`: `1`, `source`: `"plover_steno"`, `target`: `"only_chat"`, `router`: `"aieb"`, `action`: `"tutor_query"`
  - `payload`: `appId`, `taskScope`, `checkpointId`, `question`, `context`, `routingProfile`, `selectedRoute`

## 4. CLI 및 Dart 브리지
- **Python CLI (`tools/for-ai-bridge/plover_steno_sync.py`)**:
  - 프로파일/라이브 모델 확인: `python3 tools/for-ai-bridge/plover_steno_sync.py tutor-spec --probe`
  - 튜터 질의 드라이런: `python3 tools/for-ai-bridge/plover_steno_sync.py tutor-ask --checkpoint cp-01 --question "첫 자음 입력 방법" --dry-run`
- **Dart 브리지 (`lib/services/for_ai_onlychat_bridge.dart`)**:
  - `ForAiOnlyChatBridge.ploverTutorRoutingProfile` 및 `ForAiOnlyChatBridge.defaultRoutingProfileForApp('plover_steno')`
