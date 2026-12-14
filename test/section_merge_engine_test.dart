import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/section_merge_engine.dart';

void main() {
  group('SectionMergeEngine Tests (Notion-style non-destructive merge)', () {
    test('merges top memo edited on device A and bottom checklist edited on device B', () {
      // 디바이스 A (Mac): 상단 메모 및 아이디어 내용을 업데이트
      const localMacText = '''
📌 앱: For AI 프로젝트
• Mac에서 상단 아이디어 핵심 메모를 추가함
• 디바이스 간 실시간 5초 동기화 구상

--- ⏳ 진행해야 할 작업 (To-Do) ---
- [ ] OnlyChat 연결하기
- [ ] 윈도우 버전 빌드하기
''';

      // 디바이스 B (Windows): 하단 To-Do 체크리스트를 하나 완료하고 새로운 체크리스트 추가
      const remoteWindowsText = '''
📌 앱: For AI 프로젝트

--- ⏳ 진행해야 할 작업 (To-Do) ---
- [x] OnlyChat 연결하기
- [ ] 윈도우 버전 빌드하기
- [ ] 블루클라우드 로그인 동기화 검증

--- ✅ 완료된 사항 (Completed) ---
- [x] Mac 2단 애플 메모 UI 구현
''';

      // 두 디바이스의 변경사항 병합 (노션 스타일 섹션/블록 합집합 병합)
      final merged = SectionMergeEngine.mergeTexts(
        localText: localMacText,
        remoteText: remoteWindowsText,
      );

      // 검증: Mac의 상단 아이디어 메모와 Windows의 하단 변경사항이 모두 소실 없이 보존되는지 확인
      expect(merged, contains('Mac에서 상단 아이디어 핵심 메모를 추가함'));
      expect(merged, contains('디바이스 간 실시간 5초 동기화 구상'));
      expect(merged, contains('- [x] OnlyChat 연결하기'));
      expect(merged, contains('- [ ] 윈도우 버전 빌드하기'));
      expect(merged, contains('- [ ] 블루클라우드 로그인 동기화 검증'));
      expect(merged, contains('Mac 2단 애플 메모 UI 구현'));
    });

    test('retains empty remote or local smoothly', () {
      const local = '단일 메모 내용';
      expect(SectionMergeEngine.mergeTexts(localText: local, remoteText: ''), equals(local));
      expect(SectionMergeEngine.mergeTexts(localText: '', remoteText: local), equals(local));
    });
  });
}
