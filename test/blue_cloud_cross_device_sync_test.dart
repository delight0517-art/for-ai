import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';

void main() {
  group('Blue Cloud Multi-Device Non-Overwriting & Cloudflare 429 Header Tests', () {
    test('Mac and Windows notes maintain separate identities and merge non-destructively', () {
      final macNote = ForAiNote(
        id: 'mac-note-uuid-001',
        title: 'Mac 메모 1',
        body: '맥에서 작성한 원본 내용',
        updatedAt: DateTime(2026, 11, 20, 10, 0),
        createdAt: DateTime(2026, 11, 20, 10, 0),
      );

      final windowsNote = ForAiNote(
        id: 'win-note-uuid-001',
        title: 'Windows 메모 1',
        body: '윈도우에서 별도로 작성한 독립적인 메모 내용',
        updatedAt: DateTime(2026, 11, 20, 11, 0),
        createdAt: DateTime(2026, 11, 20, 11, 0),
      );

      final merged = ForAiNoteStore.mergeNotes(
        localNotes: [windowsNote],
        remoteNotes: [macNote],
      );

      expect(merged.length, 2);
      expect(merged.any((n) => n.id == 'mac-note-uuid-001' && n.body == '맥에서 작성한 원본 내용'), isTrue);
      expect(
        merged.any((n) => n.id == 'win-note-uuid-001' && n.body == '윈도우에서 별도로 작성한 독립적인 메모 내용'),
        isTrue,
      );
    });

    test('pruneUntouchedWelcomeNotesWhenRealExist strips only unmodified onboarding notes', () {
      final t = DateTime(2026, 11, 20, 12, 0);
      final untouchedWelcome = ForAiNote(
        id: 'welcome-dummy',
        title: ForAiNoteStore.defaultWelcomeTitle,
        body: ForAiNoteStore.defaultWelcomeBody,
        updatedAt: t,
        createdAt: t,
      );
      final modifiedWelcome = ForAiNote(
        id: 'welcome-edited',
        title: ForAiNoteStore.defaultWelcomeTitle,
        body: '${ForAiNoteStore.defaultWelcomeBody}\n사용자 직접 추가 메모',
        updatedAt: t,
        createdAt: t,
      );
      final userNote = ForAiNote(
        id: 'user-real-1',
        title: '실제 노트',
        body: '보존되어야 하는 사용자 노트',
        updatedAt: t,
        createdAt: t,
      );

      final cleaned = ForAiNoteStore.pruneUntouchedWelcomeNotesWhenRealExist([
        untouchedWelcome,
        modifiedWelcome,
        userNote,
      ]);

      expect(cleaned.any((n) => n.id == 'welcome-dummy'), isFalse);
      expect(cleaned.any((n) => n.id == 'welcome-edited'), isTrue);
      expect(cleaned.any((n) => n.id == 'user-real-1'), isTrue);
    });

    test('BlueCloudSyncService.buildHeaders includes browser User-Agent and X-Cloud-App without hardcoded tokens', () {
      final anonHeaders = BlueCloudSyncService.buildHeaders(isJson: true);
      expect(anonHeaders['User-Agent'], contains('Mozilla/5.0'));
      expect(anonHeaders['Accept'], 'application/json');
      expect(anonHeaders['X-Cloud-App'], 'for-ai');
      expect(anonHeaders['Content-Type'], 'application/json');
      expect(anonHeaders.containsKey('Authorization'), isFalse);

      final authed = BlueCloudSyncService.buildHeaders(token: 'sample-session-token');
      expect(authed['Authorization'], 'Bearer sample-session-token');
      expect(authed['User-Agent'], contains('Mozilla/5.0'));
      expect(authed.containsKey('Content-Type'), isFalse);
    });

    // Regression: simultaneous Mac/Windows note creation with identical timestamps.
    test('concurrent Mac and Windows notes with identical timestamps are both preserved', () {
      final t = DateTime.utc(2026, 12, 6, 12, 0);
      final macNote = ForAiNote(
        id: 'mac-concurrent-1',
        title: 'Mac Note',
        body: 'Created on Mac',
        updatedAt: t,
        createdAt: t,
      );
      final winNote = ForAiNote(
        id: 'win-concurrent-1',
        title: 'Windows Note',
        body: 'Created on Windows',
        updatedAt: t,
        createdAt: t,
      );

      final merged = ForAiNoteStore.mergeNotes(
        localNotes: [macNote],
        remoteNotes: [winNote],
      );

      expect(merged.length, 2);
      expect(merged.any((n) => n.id == 'mac-concurrent-1'), isTrue);
      expect(merged.any((n) => n.id == 'win-concurrent-1'), isTrue);
    });
  });
}
