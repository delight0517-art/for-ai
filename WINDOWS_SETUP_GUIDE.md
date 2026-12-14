# 1 for AI · Windows Edition 동기화 및 실행 가이드

> **생성 일시**: 2026-11-20 (KST)  
> **동기화 경로**: `Google Drive/For AI Mac Handoff/GPT-Shared-Work/handoffs/For_AI_Windows_Edition/`  
> **대상 장치**: Windows 10/11 Desktop (`desktop-ufapdep-zero-halo` 등)

---

## 🚀 1. Windows에서 바로 실행하기 (One-Click)

1. 구글 드라이브 동기화 폴더(`G:\내 드라이브\For AI Mac Handoff\GPT-Shared-Work\handoffs\For_AI_Windows_Edition`)로 이동합니다.
2. **`run_for_ai_windows.bat`** 파일을 더블 클릭합니다.
   - 자동으로 Flutter 종속성을 검사하고(`flutter pub get`),
   - Windows 네이티브 데스크톱 창으로 **1 for AI**가 실행됩니다!
3. 또는 PowerShell / CMD에서 직접 실행:
   ```cmd
   flutter run -d windows -t lib/for_ai_windows_main.dart
   ```

---

## 🔄 2. Mac ↔ Windows 실시간 동기화 원리

### A. Google Drive 실시간 노트 동기화 (`GoogleDriveSyncService`)
* Mac과 Windows의 1 for AI 앱 모두 Google Drive v3 클라우드 동기화 엔진이 내장되어 있습니다.
* 상단 구글 드라이브 아이콘을 누르면 `for_ai_ideas_drive_latest.json` 단일 출처로 양방향 동기화(Push / Pull)됩니다.
* Mac에서 작성한 아이디어 노트, 할 일 체크리스트, 완료/미완료 목록이 Windows에서도 100% 동일하게 열립니다.

### B. Blue Cloud 백그라운드 초안 자동 머지
* 블루 클라우드 계정(`rogan-verified`)으로 연결되어 있어, 타이핑 중인 초안이 버전 리비전(`rev`) 기반으로 안전하게 충돌 없이 보존됩니다.

### C. OnlyChat & Mac for AI 자율 실행 연동
* Windows의 1 for AI에서 **`작업 요청 보내기`**를 누르면:
  1. OnlyChat이 작업을 수신하여 `TaskClarityEngine`으로 명확도를 즉시 판별합니다.
  2. 요구사항이 명확한 작업은 사용자 개입 없이 **자동으로 작업을 시작**합니다.
  3. 세부 선택이나 확인이 필요한 작업은 **GPT 알리미(Telegram 봇 & Mac 알림)**를 통해 사용자에게 질문을 보내고, 답변 시 자동으로 이어집니다.

---

## 🎨 3. Windows 에디션에 탑재된 기능
- **✨ AI 스마트 정리**: 많은 내용을 두서없이 적어두어도 제목, 미완료 To-Do, 완료 목록, 핵심 메모로 자동 정돈
- **📋 Ctrl+V (붙여넣기)**: 클립보드에 복사된 내용을 하단에 손쉽게 누적 추가
- **📂 드래그 앤 드롭 (Desktop Drop)**: 사진(PNG, JPG) 및 텍스트/코드 파일을 앱 창 위로 드래그하면 자동 첨부
- **🖥️ 윈도우 네이티브 UI**: Segoe UI 폰트 및 윈도우 11 다크/라이트 테마 최적화
