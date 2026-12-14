import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';
import 'package:memo_squares/services/for_ai_rust_core_ffi.dart';
import 'package:memo_squares/ui/for_ai_mac_notes_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory supportDirectory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    supportDirectory =
        await Directory.systemTemp.createTemp('for-ai-typing-protection-');
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') {
        return supportDirectory.path;
      }
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    if (await supportDirectory.exists()) {
      await supportDirectory.delete(recursive: true);
    }
  });

  group('ForAiRustCoreFfi typing & anti-resurrection protection', () {
    test('defers remote overwrite during active typing and quiet window', () {
      final active = ForAiRustCoreFfi.reconcileFallbackPureDart(
        base: '초기 메모',
        local: '초기 메모 방금 입력',
        remote: '초기 메모',
        cursorUtf16: 11,
        isTypingActive: true,
        lastLocalEditAgeMs: 200,
        typingQuietWindowMs: 3000,
        localEditEpoch: 2,
        syncedEditEpoch: 1,
      );
      expect(active.shouldApplyToEditor, isFalse);
      expect(active.mergedText, '초기 메모 방금 입력');
      expect(active.needsPush, isTrue);

      final quiet = ForAiRustCoreFfi.reconcileFallbackPureDart(
        base: '초기 메모',
        local: '초기 메모 방금 입력',
        remote: '초기 메모 원격 변경',
        cursorUtf16: 11,
        isTypingActive: false,
        lastLocalEditAgeMs: 1500,
        typingQuietWindowMs: 3000,
        localEditEpoch: 2,
        syncedEditEpoch: 1,
      );
      expect(quiet.action, EditorSyncAction.deferRemote);
      expect(quiet.shouldApplyToEditor, isFalse);
      expect(quiet.mergedText, '초기 메모 방금 입력');
      expect(quiet.needsPush, isTrue);
    });

    test('does not resurrect deleted characters when base is empty with unsynced edits', () {
      final decision = ForAiRustCoreFfi.reconcileFallbackPureDart(
        base: '',
        local: 'hello',
        remote: 'hello world',
        cursorUtf16: 5,
        isTypingActive: false,
        lastLocalEditAgeMs: 5000,
        typingQuietWindowMs: 3000,
        localEditEpoch: 3,
        syncedEditEpoch: 1,
      );
      expect(decision.action, EditorSyncAction.keepLocal);
      expect(decision.mergedText, 'hello');
      expect(decision.needsPush, isTrue);
      expect(decision.reason, 'anti_resurrect_deleted_unsynced_local');
    });

    test('preserves local deletion while merging remote suffix when base exists', () {
      final decision = ForAiRustCoreFfi.reconcileFallbackPureDart(
        base: 'hello world',
        local: 'hello',
        remote: 'hello world!',
        cursorUtf16: 5,
        isTypingActive: false,
        lastLocalEditAgeMs: 5000,
        typingQuietWindowMs: 3000,
        localEditEpoch: 2,
        syncedEditEpoch: 1,
      );
      expect(decision.mergedText, 'hello!');
    });
  });

  testWidgets(
    'startup delayed Blue Cloud sync does not reset active mobile block typing or resurrect deletions',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final initialNote = {
        'id': 'note-startup-1',
        'title': '시작 타이핑 보호 테스트',
        'body': '원래 있던 문장입니다',
        'createdAt': '2026-12-14T00:00:00.000Z',
        'updatedAt': '2026-12-14T00:00:00.000Z',
        'imagePaths': <String>[],
      };

      SharedPreferences.setMockInitialValues({
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_username': 'rogan',
        'bluecloud_cloud_user_id': 'u1',
        'for_ai_multi_notes_v1': jsonEncode([initialNote]),
      });
      await ForAiNoteStore.saveBlueCloudCommonBase([
        ForAiNote.fromJson(initialNote),
      ]);

      final getStarted = Completer<void>();
      final releaseGet = Completer<void>();
      final syncService = BlueCloudSyncService(
        client: MockClient((request) async {
          if (request.url.path.endsWith('/api/user/notes-sync') &&
              request.method == 'GET') {
            if (!getStarted.isCompleted) getStarted.complete();
            await releaseGet.future;
            return http.Response(
              jsonEncode({
                'revision': 5,
                'updatedAt': '2026-12-14T00:00:00.000Z',
                'notes': [initialNote],
                'deletedIds': <dynamic>[],
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/api/user/notes-sync') &&
              request.method == 'POST') {
            return http.Response(
              jsonEncode({
                'revision': 6,
                'updatedAt': '2026-12-14T00:01:00.000Z',
                'notes': [initialNote],
                'deletedIds': <dynamic>[],
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/api/user/me')) {
            return http.Response(
              jsonEncode({
                'user': {'id': 'u1', 'username': 'rogan'},
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ForAiMacNotesScreen(syncService: syncService),
        ),
      );

      // Wait until the note list renders and startup sync GET is in flight.
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('시작 타이핑 보호 테스트').evaluate().isNotEmpty) {
          break;
        }
      }
      expect(find.text('시작 타이핑 보호 테스트'), findsOneWidget);

      // Open the note on iPhone viewport and start typing + deleting immediately.
      await tester.tap(find.text('시작 타이핑 보호 테스트'));
      await tester.pump(const Duration(milliseconds: 100));

      final bodyField = find.widgetWithText(TextField, '원래 있던 문장입니다');
      expect(bodyField, findsOneWidget);
      await tester.enterText(bodyField, '방금 수정한 문장');
      await tester.pump(const Duration(milliseconds: 100));

      // Release the delayed startup sync response from the server.
      if (!releaseGet.isCompleted) releaseGet.complete();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump(const Duration(milliseconds: 200));

      // Active typing & deletions must remain intact (never reset to '원래 있던 문장입니다').
      expect(find.text('방금 수정한 문장'), findsOneWidget);
      expect(find.text('원래 있던 문장입니다'), findsNothing);
    },
  );
}
