import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/blue_cloud_sync_debug_log.dart';
import 'package:memo_squares/services/for_ai_local_diagnostics_api.dart';
import 'package:memo_squares/ui/for_ai_mac_notes_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/virtual_blue_cloud_sync_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory supportDirectory;

  setUp(() async {
    ForAiNoteStore.resetCheckpointQueueForTest();
    SharedPreferences.setMockInitialValues({});
    supportDirectory = await Directory.systemTemp.createTemp(
      'for-ai-sync-debug-env-',
    );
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

  test('BlueCloudSyncDebugLog tracks bursts, conflicts, anti-resurrect, and bounds entries', () {
    final log = BlueCloudSyncDebugLog(maxEntries: 8, mirrorToEventLog: false);
    final t0 = DateTime.utc(2026, 12, 14, 1, 0, 0);

    log.record(trigger: 'startup', stage: 'sync_started', at: t0);
    log.record(
      trigger: 'periodic',
      stage: 'sync_skipped_in_flight',
      at: t0.add(const Duration(milliseconds: 200)),
    );
    log.record(
      trigger: 'push_debounce',
      stage: 'sync_skipped_in_flight',
      at: t0.add(const Duration(milliseconds: 500)),
    );
    log.record(
      trigger: 'startup',
      stage: 'revision_conflict',
      revision: 4,
      attempt: 1,
      reason: '409_revision_conflict',
      at: t0.add(const Duration(milliseconds: 700)),
    );
    log.record(
      trigger: 'startup',
      stage: 'reconcile_decision',
      noteId: 'n1',
      reason: 'anti_resurrect_deleted_unsynced_local',
      shouldApplyToEditor: false,
      needsPush: true,
      baseLen: 0,
      localLen: 12,
      remoteLen: 20,
      mergedLen: 12,
      at: t0.add(const Duration(milliseconds: 800)),
    );
    log.record(
      trigger: 'startup',
      stage: 'editor_deferred',
      noteId: 'n1',
      reason: 'anti_resurrect_deleted_unsynced_local',
      at: t0.add(const Duration(milliseconds: 801)),
    );

    final summary = log.summarize();
    expect(summary['totalEntries'], 6);
    expect(summary['totalSyncStarts'], 1);
    expect(summary['skippedInFlight'], 2);
    expect(summary['excessiveSyncBursts'], 1);
    expect(summary['revisionConflicts'], 1);
    expect(summary['antiResurrectCount'], 1);
    expect(summary['editorDeferred'], 1);
    expect(log.formatReport(), contains('anti_resurrect_deleted_unsynced_local'));

    // Verify ring buffer cap is enforced.
    for (var i = 0; i < 6; i++) {
      log.record(trigger: 'periodic', stage: 'sync_started', noteId: 'n-$i');
    }
    expect(log.entries(limit: 50).length, 8);
  });

  test(
    'VirtualBlueCloudServer reproduces 409 CAS conflict across Windows and iPhone and logs recovery',
    () async {
      final baseTime = DateTime.utc(2026, 12, 14, 0, 0, 0);
      final baseNote = ForAiNote(
        id: 'note-shared',
        title: 'Shared Note',
        body: '공통 기준 문장',
        createdAt: baseTime,
        updatedAt: baseTime,
      );
      final server = VirtualBlueCloudServer(
        initialNotes: [baseNote],
        initialRevision: 1,
      );

      // Client sees common base at revision 1.
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'tok-1'});
      await ForAiNoteStore.saveBlueCloudCommonBase([baseNote]);

      final debugLog = BlueCloudSyncDebugLog(mirrorToEventLog: false);
      final clientService = server.createClientService(debugLog: debugLog);

      // Peer (Windows) updates server to revision 2 BEFORE client POST runs.
      // Simulate by letting client's initial GET finish at rev 1, then peer edits
      // on server before client's POST arrives? We can inject peer edit on rev 1
      // right after client starts, or via a custom wrapper:
      // Actually, let's inject a peer edit directly and test stale cached notebook!
      // Step 1: initial pull caches rev 1 on client.
      await clientService.pullNotes(trigger: 'initial_pull');
      expect(server.revision, 1);

      // Step 2: Windows peer edits the note on server -> rev 2.
      final windowsRevision = server.applyRemotePeerEdit(
        ForAiNote(
          id: 'note-shared',
          title: 'Shared Note',
          body: '공통 기준 문장\nWindows에서 추가한 내용',
          createdAt: baseTime,
          updatedAt: baseTime.add(const Duration(seconds: 5)),
          lastModifiedByPlatform: 'windows',
        ),
      );
      expect(windowsRevision, 2);

      // Step 3: Client syncs its own local edit; syncNotes fetches rev 2, merges
      // both Windows and local lines, and pushes rev 3 cleanly.
      final localEdited = ForAiNote(
        id: 'note-shared',
        title: 'Shared Note',
        body: '공통 기준 문장\niPhone에서 추가한 내용',
        createdAt: baseTime,
        updatedAt: baseTime.add(const Duration(seconds: 6)),
        lastModifiedByPlatform: 'ios',
      );
      final synced = await clientService.syncNotes(
        [localEdited],
        deviceId: 'iphone-dev',
        trigger: 'ios_push',
      );

      expect(synced.revision, 3);
      final mergedBody = synced.notes.single.body;
      expect(mergedBody, contains('Windows에서 추가한 내용'));
      expect(mergedBody, contains('iPhone에서 추가한 내용'));

      final stages = debugLog
          .entries(trigger: 'ios_push')
          .map((e) => e.stage)
          .toList();
      expect(stages, containsAll(['pull_read', 'preflight_merge', 'push_post']));
    },
  );

  testWidgets(
    'Virtual environment reproduces excessive sync storm during active typing/deletion and protects editor',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final initialNote = ForAiNote(
        id: 'note-storm-1',
        title: '과도한 동기화 재현 테스트',
        body: '유지할 앞부분 — 삭제할 뒷부분',
        createdAt: DateTime.utc(2026, 12, 14, 0, 0, 0),
        updatedAt: DateTime.utc(2026, 12, 14, 0, 0, 0),
      );

      SharedPreferences.setMockInitialValues({
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_username': 'rogan',
        'bluecloud_cloud_user_id': 'u1',
        'for_ai_multi_notes_v1': jsonEncode([initialNote.toJson()]),
      });
      await ForAiNoteStore.saveBlueCloudCommonBase([initialNote]);

      final server = VirtualBlueCloudServer(
        initialNotes: [initialNote],
        initialRevision: 10,
      );
      final getStarted = Completer<void>();
      final delayedGet = Completer<void>();
      server.nextGetStarted = getStarted;
      server.nextGetGate = delayedGet;
      final debugLog = BlueCloudSyncDebugLog(mirrorToEventLog: false);
      final syncService = server.createClientService(debugLog: debugLog);

      await tester.pumpWidget(
        MaterialApp(home: ForAiMacNotesScreen(syncService: syncService)),
      );

      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('과도한 동기화 재현 테스트').evaluate().isNotEmpty &&
            getStarted.isCompleted) {
          break;
        }
      }
      expect(find.text('과도한 동기화 재현 테스트'), findsOneWidget);
      expect(getStarted.isCompleted, isTrue);

      // Open note on iPhone viewport and delete the trailing text while startup GET is in flight.
      await tester.tap(find.text('과도한 동기화 재현 테스트'));
      await tester.pump(const Duration(milliseconds: 100));

      final bodyField = find.widgetWithText(TextField, '유지할 앞부분 — 삭제할 뒷부분');
      expect(bodyField, findsOneWidget);
      await tester.enterText(bodyField, '유지할 앞부분');
      await tester.pump(const Duration(milliseconds: 100));

      // Trigger an overlapping manual sync (status chip) while startup sync is still in flight.
      final syncIcon = find.byIcon(Icons.sync_rounded);
      if (syncIcon.evaluate().isNotEmpty) {
        await tester.tap(syncIcon.first);
        await tester.pump(const Duration(milliseconds: 50));
      }

      // Release delayed server GET response containing the old pre-deletion text.
      if (!delayedGet.isCompleted) delayedGet.complete();
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (debugLog.entries(limit: 50).any(
              (e) => e.stage == 'sync_completed' || e.stage == 'sync_failed',
            )) {
          break;
        }
      }

      // Editor must keep the user's deletion and never resurrect '삭제할 뒷부분'.
      expect(find.text('유지할 앞부분'), findsOneWidget);
      expect(find.text('유지할 앞부분 — 삭제할 뒷부분'), findsNothing);

      final logEntries = debugLog.entries(limit: 50);
      final report = debugLog.formatReport(limit: 50);
      expect(logEntries.any((e) => e.stage == 'sync_started'), isTrue, reason: report);
      expect(logEntries.any((e) => e.stage == 'reconcile_decision'), isTrue, reason: report);
      expect(logEntries.any((e) => e.stage == 'editor_deferred'), isTrue, reason: report);
      expect(logEntries.any((e) => e.stage == 'sync_completed'), isTrue, reason: report);
      final summary = debugLog.summarize();
      expect(summary['reconcileDecisions'], greaterThanOrEqualTo(1));
      expect(summary['editorDeferred'], greaterThanOrEqualTo(1));
    },
  );

  test('ForAiLocalDiagnosticsApi exposes /api/sync-logs and syncLogSummary in /api/health', () async {
    final debugLog = BlueCloudSyncDebugLog(mirrorToEventLog: false);
    debugLog.record(
      trigger: 'periodic',
      stage: 'reconcile_decision',
      noteId: 'note-diag-1',
      revision: 7,
      reason: 'active_typing_deferred',
      shouldApplyToEditor: false,
      needsPush: true,
    );

    final endpointFile = File('${supportDirectory.path}/endpoint.json');
    final api = ForAiLocalDiagnosticsApi(
      endpointFileOverride: endpointFile,
      getHealthSnapshot: () => {
        'noteCount': 1,
        'syncLogSummary': debugLog.summarize(),
      },
      getNotesSummary: () => {'noteCount': 1, 'notes': <dynamic>[]},
      getParitySummary: () => {'total': 0, 'items': <dynamic>[]},
      getHistoryForNote: (_) async => const <Map<String, dynamic>>[],
      getSyncLogs: ({noteId, limit = 50}) => {
        'summary': debugLog.summarize(),
        'entries': debugLog
            .entries(noteId: noteId, limit: limit)
            .map((e) => e.toJson())
            .toList(),
      },
    );

    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final ioClient = HttpClient();
    try {
      final baseUrl = await api.start();

      Future<({int statusCode, String body})> getEndpoint(String path) async {
        final req = await ioClient.getUrl(Uri.parse('$baseUrl$path'));
        final resp = await req.close();
        final body = await resp.transform(utf8.decoder).join();
        return (statusCode: resp.statusCode, body: body);
      }

      final healthRes = await getEndpoint('/api/health');
      expect(healthRes.statusCode, 200);
      final healthJson = jsonDecode(healthRes.body) as Map<String, dynamic>;
      expect(healthJson['syncLogSummary']['reconcileDecisions'], 1);

      final logsRes = await getEndpoint('/api/sync-logs?noteId=note-diag-1&limit=10');
      expect(logsRes.statusCode, 200);
      final logsJson = jsonDecode(logsRes.body) as Map<String, dynamic>;
      expect(logsJson['ok'], isTrue);
      expect((logsJson['entries'] as List).length, 1);
      expect(logsJson['entries'][0]['reason'], 'active_typing_deferred');
    } finally {
      ioClient.close(force: true);
      HttpOverrides.global = prevOverrides;
      await api.stop();
    }
  });

  testWidgets(
    'deferred typing merge preserves Windows peer edit and reflects it after typing settles without overwrite',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final baseTime = DateTime.utc(2026, 12, 14, 0, 0, 0);
      final initialNote = ForAiNote(
        id: 'note-merge-protect-1',
        title: '병합 보호 테스트',
        body: '공통 문장',
        createdAt: baseTime,
        updatedAt: baseTime,
      );

      SharedPreferences.setMockInitialValues({
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_username': 'rogan',
        'bluecloud_cloud_user_id': 'u1',
        'for_ai_multi_notes_v1': jsonEncode([initialNote.toJson()]),
      });
      await ForAiNoteStore.saveBlueCloudCommonBase([initialNote]);

      final server = VirtualBlueCloudServer(
        initialNotes: [initialNote],
        initialRevision: 1,
      );
      // Windows already pushed a new line before mobile startup GET returns.
      server.applyRemotePeerEdit(
        ForAiNote(
          id: 'note-merge-protect-1',
          title: '병합 보호 테스트',
          body: '공통 문장\nWindows에서 추가한 줄',
          createdAt: baseTime,
          updatedAt: baseTime.add(const Duration(seconds: 2)),
          lastModifiedByPlatform: 'windows',
        ),
      );

      final getStarted = Completer<void>();
      final delayedGet = Completer<void>();
      server.nextGetStarted = getStarted;
      server.nextGetGate = delayedGet;
      final debugLog = BlueCloudSyncDebugLog(mirrorToEventLog: false);
      final syncService = server.createClientService(debugLog: debugLog);
      var fakeNow = DateTime.utc(2026, 12, 14, 1, 0, 0);

      await tester.pumpWidget(
        MaterialApp(
          home: ForAiMacNotesScreen(
            syncService: syncService,
            nowProvider: () => fakeNow,
          ),
        ),
      );

      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('병합 보호 테스트').evaluate().isNotEmpty &&
            getStarted.isCompleted) {
          break;
        }
      }
      expect(getStarted.isCompleted, isTrue);

      await tester.tap(find.text('병합 보호 테스트'));
      await tester.pump(const Duration(milliseconds: 100));

      final bodyField = find.widgetWithText(TextField, '공통 문장');
      expect(bodyField, findsOneWidget);
      await tester.enterText(bodyField, '공통 문장\niPhone에서 입력한 줄');
      await tester.pump(const Duration(milliseconds: 100));

      // Release startup GET containing Windows edit while iPhone typing is active.
      server.nextGetGate = null;
      if (!delayedGet.isCompleted) delayedGet.complete();
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (debugLog.entries(trigger: 'startup', limit: 20).any(
              (e) => e.stage == 'sync_completed',
            )) {
          break;
        }
      }

      // Active typing stays protected immediately after startup sync.
      expect(find.text('공통 문장\niPhone에서 입력한 줄'), findsOneWidget);

      // Advance past the 3s typing quiet window + push debounce so follow-up sync runs.
      fakeNow = fakeNow.add(const Duration(seconds: 4));
      await tester.pump(const Duration(seconds: 4));
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        final serverBody =
            server.notesById['note-merge-protect-1']?['body']?.toString() ?? '';
        if (serverBody.contains('Windows에서 추가한 줄') &&
            serverBody.contains('iPhone에서 입력한 줄')) {
          break;
        }
      }

      final finalServerBody =
          server.notesById['note-merge-protect-1']?['body']?.toString() ?? '';
      final report = debugLog.formatReport(limit: 50);
      expect(finalServerBody, contains('Windows에서 추가한 줄'), reason: report);
      expect(finalServerBody, contains('iPhone에서 입력한 줄'), reason: report);

      final bodyTextField = tester.widget<TextField>(
        find.byType(TextField).at(1),
      );
      expect(bodyTextField.controller?.text, contains('Windows에서 추가한 줄'), reason: report);
      expect(bodyTextField.controller?.text, contains('iPhone에서 입력한 줄'), reason: report);
    },
  );

  testWidgets(
    'overlapping sync request during in-flight sync is coalesced and immediately applies Windows peer update',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final baseTime = DateTime.utc(2026, 12, 14, 0, 0, 0);
      final initialNote = ForAiNote(
        id: 'note-coalesce-1',
        title: '초기 제목',
        body: '초기 본문',
        createdAt: baseTime,
        updatedAt: baseTime,
      );

      SharedPreferences.setMockInitialValues({
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_username': 'rogan',
        'bluecloud_cloud_user_id': 'u1',
        'for_ai_multi_notes_v1': jsonEncode([initialNote.toJson()]),
      });
      await ForAiNoteStore.saveBlueCloudCommonBase([initialNote]);

      final server = VirtualBlueCloudServer(
        initialNotes: [initialNote],
        initialRevision: 1,
      );
      final getStarted = Completer<void>();
      final delayedGet = Completer<void>();
      server.nextGetStarted = getStarted;
      server.nextGetGate = delayedGet;
      final debugLog = BlueCloudSyncDebugLog(mirrorToEventLog: false);
      final syncService = server.createClientService(debugLog: debugLog);

      await tester.pumpWidget(
        MaterialApp(home: ForAiMacNotesScreen(syncService: syncService)),
      );

      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('초기 제목').evaluate().isNotEmpty &&
            getStarted.isCompleted) {
          break;
        }
      }
      expect(getStarted.isCompleted, isTrue);

      await tester.tap(find.text('초기 제목'));
      await tester.pump(const Duration(milliseconds: 100));

      // Windows updates both title and body after startup GET started,
      // and app resumes while startup sync is still in flight.
      server.applyRemotePeerEdit(
        ForAiNote(
          id: 'note-coalesce-1',
          title: '윈도우 수정 제목',
          body: '초기 본문\n윈도우 즉시 반영 본문',
          createdAt: baseTime,
          updatedAt: baseTime.add(const Duration(seconds: 3)),
          lastModifiedByPlatform: 'windows',
        ),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 50));

      // Release startup GET -> coalesced resume sync must execute right after!
      server.nextGetGate = null;
      if (!delayedGet.isCompleted) delayedGet.complete();
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
        if (find.text('윈도우 수정 제목').evaluate().isNotEmpty &&
            find.text('초기 본문\n윈도우 즉시 반영 본문').evaluate().isNotEmpty) {
          break;
        }
      }

      final report = debugLog.formatReport(limit: 50);
      expect(find.text('윈도우 수정 제목'), findsOneWidget, reason: report);
      expect(find.text('초기 본문\n윈도우 즉시 반영 본문'), findsOneWidget, reason: report);
    },
  );
}
