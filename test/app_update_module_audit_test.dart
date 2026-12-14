import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/app_update_module_audit.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'detects a removed build 204 module on the first upgrade without a snapshot',
    () async {
      final currentModules = List<String>.from(kForAiBuild204ModuleIds)
        ..remove('for_ai.request_editor');

      final result = await AppUpdateModuleAudit.recordBuildTransition(
        version: '1.2.0',
        buildNumber: '205',
        currentModuleIds: currentModules,
        now: DateTime.utc(2026, 12, 6),
      );

      expect(result.upgraded, isTrue);
      expect(result.removedModuleIds, ['for_ai.request_editor']);
      expect(result.noteWritten, isTrue);
    },
  );

  test(
    'records retired modules once and preserves existing For AI notes',
    () async {
      final existing = ForAiNote(
        id: 'existing-user-note',
        title: '사용자 메모',
        body: '기존 내용',
        updatedAt: DateTime.utc(2026, 12, 5),
        createdAt: DateTime.utc(2026, 12, 4),
      );
      await ForAiNoteStore.saveNotes([existing]);
      final now = DateTime.utc(2026, 12, 6, 3, 30);

      final first = await AppUpdateModuleAudit.recordBuildTransition(
        version: '1.2.0',
        buildNumber: '205',
        currentModuleIds: const ['for_ai.mac_notes'],
        seedBuildNumber: '204',
        seedModuleIds: const ['for_ai.mac_notes', 'for_ai.old_editor'],
        now: now,
      );

      expect(first.upgraded, isTrue);
      expect(first.removedModuleIds, ['for_ai.old_editor']);
      expect(first.noteWritten, isTrue);

      final notes = await ForAiNoteStore.loadNotes();
      expect(notes, hasLength(2));
      expect(notes.singleWhere((note) => note.id == existing.id).body, '기존 내용');
      final audit = notes.singleWhere(
        (note) => note.id == ForAiNoteStore.updateAuditNoteId,
      );
      expect(audit.body, contains('<!-- for-ai-update:204->205 -->'));
      expect(audit.body, contains(now.toLocal().toIso8601String()));
      expect(audit.body, contains('for_ai.old_editor'));
      expect(audit.body, contains('기존 TODO 완료 상태는 자동 변경하지 않았습니다.'));

      final second = await AppUpdateModuleAudit.recordBuildTransition(
        version: '1.2.0',
        buildNumber: '205',
        currentModuleIds: const ['for_ai.mac_notes'],
        seedBuildNumber: '204',
        seedModuleIds: const ['for_ai.mac_notes', 'for_ai.old_editor'],
        now: now.add(const Duration(minutes: 1)),
      );
      expect(second.upgraded, isFalse);
      expect(
        (await ForAiNoteStore.loadNotes())
            .singleWhere((note) => note.id == ForAiNoteStore.updateAuditNoteId)
            .body,
        audit.body,
      );
    },
  );

  test(
    'does not create a retirement note when no module was removed',
    () async {
      final result = await AppUpdateModuleAudit.recordBuildTransition(
        version: '1.2.0',
        buildNumber: '205',
        currentModuleIds: const ['for_ai.mac_notes', 'for_ai.new_feature'],
        seedBuildNumber: '204',
        seedModuleIds: const ['for_ai.mac_notes'],
        now: DateTime.utc(2026, 12, 6),
      );

      expect(result.upgraded, isTrue);
      expect(result.removedModuleIds, isEmpty);
      expect(result.noteWritten, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('for_ai_feature_module_snapshot_v1'), isNotNull);
      expect(prefs.getString('for_ai_multi_notes_v1'), isNull);
    },
  );

  test(
    'seeds the build 204 inventory without reporting a false update',
    () async {
      final result = await AppUpdateModuleAudit.recordBuildTransition(
        version: '1.2.0',
        buildNumber: '204',
        currentModuleIds: const ['for_ai.mac_notes'],
        seedBuildNumber: '204',
        seedModuleIds: const ['for_ai.mac_notes'],
        now: DateTime.utc(2026, 12, 6),
      );

      expect(result.upgraded, isFalse);
      expect(result.removedModuleIds, isEmpty);
      expect(result.noteWritten, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('for_ai_feature_module_snapshot_v1'), isNotNull);
    },
  );

  test(
    'leaves malformed note data intact and does not advance the baseline',
    () async {
      SharedPreferences.setMockInitialValues({'for_ai_multi_notes_v1': '{bad'});
      final prefs = await SharedPreferences.getInstance();
      final result = await AppUpdateModuleAudit.recordBuildTransition(
        version: '1.2.0',
        buildNumber: '205',
        currentModuleIds: const ['for_ai.mac_notes'],
        seedBuildNumber: '204',
        seedModuleIds: const ['for_ai.mac_notes', 'for_ai.old_editor'],
        now: DateTime.utc(2026, 12, 6),
      );

      expect(result.upgraded, isTrue);
      expect(result.removedModuleIds, ['for_ai.old_editor']);
      expect(result.noteWritten, isFalse);
      expect(prefs.getString('for_ai_multi_notes_v1'), '{bad');
      expect(prefs.getString('for_ai_feature_module_snapshot_v1'), isNull);
    },
  );
}
