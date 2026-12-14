import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/for_ai_dual_os_status.dart';

void main() {
  group('ForAiDualOsStatusHelper', () {
    test('detects single-OS completion without false bothCompleted', () {
      const body = '''
### Windows
- [x] Windows UI 적용
### Mac
- [ ] Mac UI 적용
''';
      final status = ForAiDualOsStatusHelper.analyze('테스트 노트', body);
      expect(status.windowsDone, isTrue);
      expect(status.macDone, isFalse);
      expect(status.category, DualOsCategory.macTodo);
      expect(status.isBothCompleted, isFalse);
    });

    test('detects Mac done / Windows pending footer', () {
      final status = ForAiDualOsStatusHelper.analyze(
        '노트',
        '본문\n[Auto FOR AI 상태] Mac 완료 (Windows 대기)',
      );
      expect(status.macDone, isTrue);
      expect(status.windowsDone, isFalse);
      expect(status.category, DualOsCategory.windowsTodo);
    });

    test('unchecked Windows work overrides a stale completed status tag', () {
      const body = '''
<!-- for_ai_os_status: win=true,mac=true -->
- [ ] Windows 동기화 확인
''';
      final status = ForAiDualOsStatusHelper.analyze('윈도우 작업', body);
      expect(status.windowsDone, isFalse);
      expect(status.isBothCompleted, isFalse);
    });

    test('uses the latest status tag when no checklist is present', () {
      const body = '''
<!-- for_ai_os_status: win=false,mac=false -->
<!-- for_ai_os_status: win=true,mac=true -->
''';
      final status = ForAiDualOsStatusHelper.analyze('작업', body);
      expect(status.isBothCompleted, isTrue);
    });

    test('detects bothCompleted when both Win and Mac are done', () {
      final updated = ForAiDualOsStatusHelper.setOsDone(
        '작업 내용',
        os: 'mac',
        done: true,
      );
      final afterMac = ForAiDualOsStatusHelper.analyze('작업', updated);
      expect(afterMac.category, DualOsCategory.windowsTodo);

      final updatedBoth = ForAiDualOsStatusHelper.setOsDone(
        updated,
        os: 'windows',
        done: true,
      );
      final afterBoth = ForAiDualOsStatusHelper.analyze('작업', updatedBoth);
      expect(afterBoth.category, DualOsCategory.bothCompleted);
      expect(afterBoth.isBothCompleted, isTrue);
    });

    test('defaults plain text to bothPending', () {
      final status = ForAiDualOsStatusHelper.analyze('일반 메모', '아직 작업 전입니다.');
      expect(status.category, DualOsCategory.bothPending);
    });

    test('OS scope is explicit, persisted in note text, and blocks non-target completion', () {
      final macOnlyBody = ForAiDualOsStatusHelper.setScope(
        '3F 브라우저의 macOS OAuth 보호 흐름',
        ForAiOsScope.macOnly,
      );
      final macOnly = ForAiDualOsStatusHelper.analyze('3F 인증', macOnlyBody);
      expect(macOnly.scope, ForAiOsScope.macOnly);
      expect(macOnly.windowsApplicable, isFalse);
      expect(macOnly.macApplicable, isTrue);
      expect(macOnly.scopeLabel, 'Mac 전용');

      final unchanged = ForAiDualOsStatusHelper.setOsDone(
        macOnlyBody,
        os: 'windows',
        done: true,
      );
      expect(unchanged, macOnlyBody);
      final completedOnMac = ForAiDualOsStatusHelper.setOsDone(
        macOnlyBody,
        os: 'mac',
        done: true,
      );
      expect(ForAiDualOsStatusHelper.analyze('3F 인증', completedOnMac).macDone, isTrue);

      final windowsOnlyBody = ForAiDualOsStatusHelper.setScope(
        'Windows 전용 설정',
        ForAiOsScope.windowsOnly,
      );
      final windowsOnly = ForAiDualOsStatusHelper.analyze('설정', windowsOnlyBody);
      expect(windowsOnly.windowsApplicable, isTrue);
      expect(windowsOnly.macApplicable, isFalse);
      expect(
        ForAiDualOsStatusHelper.setOsDone(windowsOnlyBody, os: 'mac', done: true),
        windowsOnlyBody,
      );
    });

    test('ignores Auto FOR AI status footer even when prefixed with a checkbox', () {
      const body = '''
## Windows
- [x] 윈도우 완료
## Mac
- [x] 맥 완료

- [ ] 상태: ⚠️ 검토필요 | 프로젝트: only_chat
- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───
상태: 🔄 진행중
- [ ] 남은 요약: 1건
───────────────────────────────
''';
      final status = ForAiDualOsStatusHelper.analyze('테스트', body);
      expect(status.windowsDone, isTrue);
      expect(status.macDone, isTrue);
      expect(status.category, DualOsCategory.bothCompleted);
    });
  });
}
