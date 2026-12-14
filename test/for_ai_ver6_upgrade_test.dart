import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/for_ai_chunk_diff_service.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:memo_squares/services/for_ai_local_diagnostics_api.dart';
import 'package:memo_squares/services/for_ai_note_history_service.dart';
import 'package:memo_squares/services/for_ai_os_parity_service.dart';
import 'package:memo_squares/ui/for_ai_chart_card.dart';
import 'package:memo_squares/ui/for_ai_connector_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  test('ForAI paired link survives automatic cooldown but not manual pause', () {
    final now = DateTime.utc(2026, 12, 7, 4);
    final nowMs = now.millisecondsSinceEpoch;
    final futureRetry = nowMs + const Duration(minutes: 15).inMilliseconds;

    expect(
      ForAiOnlyChatBridge.isLocalPairAvailable(
        {'paired': true, 'enabled': true},
        now: now,
      ),
      isTrue,
    );
    expect(
      ForAiOnlyChatBridge.isLocalPairAvailable(
        {'paired': true, 'enabled': false, 'retryAt': futureRetry},
        now: now,
      ),
      isTrue,
    );
    expect(
      ForAiOnlyChatBridge.isLocalPairAvailable(
        {'paired': true, 'enabled': false},
        now: now,
      ),
      isFalse,
    );
    expect(
      ForAiOnlyChatBridge.isLocalPairAvailable(
        {'paired': true, 'enabled': false, 'retryAt': nowMs - 1},
        now: now,
      ),
      isFalse,
    );
    expect(
      ForAiOnlyChatBridge.isLocalPairAvailable(
        {'paired': false, 'enabled': true, 'retryAt': futureRetry},
        now: now,
      ),
      isFalse,
    );
  });

  test('ForAiChunkDiffService tracks partial chunk changes and meaningful delta', () {
    final sec1 = '# Early Section\n${'A' * 950}\n';
    final sec2 = '# Late Section\n${'B' * 950}\n';
    final tOld = DateTime.parse('2026-08-08T00:00:00Z');
    final tNew = DateTime.parse('2026-08-09T00:00:00Z');

    final prevChunks = ForAiChunkDiffService.splitText(
      sec1 + sec2,
      timestamp: tOld,
      platform: 'mac',
    );
    expect(prevChunks.length, greaterThanOrEqualTo(2));

    final tinyDiff = ForAiChunkDiffService.diffNoteBody(
      noteId: 'note-1',
      newBody: '${sec1 + sec2}!',
      previousChunks: prevChunks,
      now: tNew,
      platform: 'windows',
    );
    expect(tinyDiff.isMeaningfulChange(minChars: 20), isFalse);

    final updatedSec2 = '# Late Section\n${'C' * 950}\n';
    final diff = ForAiChunkDiffService.diffNoteBody(
      noteId: 'note-1',
      newBody: sec1 + updatedSec2,
      previousChunks: prevChunks,
      now: tNew,
      platform: 'windows',
    );
    expect(diff.isMeaningfulChange(minChars: 20), isTrue);
    expect(diff.unchangedChunks.length, equals(1));
    expect(diff.chunks[0].updatedAt, equals(tOld));
    expect(diff.chunks[1].status, equals('modified'));
    expect(diff.chunks[1].updatedAt, equals(tNew));
    expect(diff.summary, contains('유지'));
    expect(diff.summary, contains('최근 변경'));
    final changedText = ForAiChunkDiffService.changedTextForAgent(
      sec1 + updatedSec2,
      diff,
    );
    expect(changedText, contains(updatedSec2.trim()));
    expect(changedText, isNot(contains(sec1.trim())));
  });

  test('ForAiOsParityService extracts cross-OS parity blocks and defaults', () async {
    final svc = ForAiOsParityService();
    final baseline = await svc.loadRegistry();
    expect(baseline, isNotEmpty);
    expect(baseline.any((i) => i.featureId == 'onlychat-loopback-ingest'), isTrue);

    const noteBody = '''
요청 본문
```forai-parity
{"featureId":"mac-shortcut","title":"단축키 개선","sourceOs":"mac","targetOs":"windows","status":"pending","version":"1.2.1"}
```
''';
    final parsed = ForAiOsParityService.extractFromNoteBody(noteBody);
    expect(parsed.length, equals(1));
    expect(parsed.first.sourceOs, equals('mac'));
    expect(parsed.first.targetOs, equals('windows'));
    expect(parsed.first.status, equals('pending'));
  });

  testWidgets('ForAiChartCard parses forai-chart block and renders chart bars', (tester) async {
    const body = '''
할 일 정리
```forai-chart
{
  "type": "bar",
  "title": "플랫폼별 작업 현황",
  "unit": "건",
  "items": [
    {"label": "Windows 완료", "value": 4, "maxValue": 5},
    {"label": "Mac 대기", "value": 2, "maxValue": 5}
  ]
}
```
''';
    final specs = extractForAiCharts(body);
    expect(specs.length, equals(1));
    expect(specs.first.title, equals('플랫폼별 작업 현황'));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ForAiChartCard(spec: specs.first),
        ),
      ),
    );
    expect(find.text('플랫폼별 작업 현황'), findsOneWidget);
    expect(find.text('Windows 완료'), findsOneWidget);
    expect(find.text('Mac 대기'), findsOneWidget);
    expect(find.text('합계 6 건'), findsOneWidget);
  });

  test('ForAiOnlyChatBridge enforces loopback URL and posts authenticated envelope', () async {
    expect(ForAiOnlyChatBridge.isLoopbackUrl('http://127.0.0.1:50471'), isTrue);
    expect(ForAiOnlyChatBridge.isLoopbackUrl('https://example.com:443'), isFalse);

    late Map<String, dynamic> capturedPayload;
    late String? capturedAuth;

    final mockClient = MockClient((request) async {
      if (request.method == 'GET') {
        return http.Response(
          jsonEncode({
            'ok': true,
            'config': {'enabled': true, 'threshold': 2, 'profileId': 'router:agy-58b1589a'},
            'items': [],
            'hasIngressToken': true,
            'runtimeSlots': {'availableSlots': 2, 'maxDispatches': 2},
          }),
          200,
        );
      }
      capturedAuth = request.headers['Authorization'];
      capturedPayload = jsonDecode(request.body) as Map<String, dynamic>;
      return http.Response(
        jsonEncode({
          'ok': true,
          'added': 1,
          'coalesced': 0,
          'pendingCount': 1,
          'dispatch': {'started': true, 'runId': 'run-123'},
        }),
        202,
      );
    });

    final bridge = ForAiOnlyChatBridge(
      client: mockClient,
      overrideEndpoint: 'http://127.0.0.1:50471',
    );
    await bridge.saveIngressToken('ocf_test_token_value_for_unit_test_1234567890');

    final status = await bridge.fetchStatus();
    expect(status.reachable, isTrue);
    expect(status.enabled, isTrue);
    expect(status.availableSlots, equals(2));

    final now = DateTime.parse('2026-11-20T11:00:00Z');
    final unchanged = '# Existing Section\n${'A' * 950}\n';
    final previous = '# Updated Section\n${'B' * 950}\n';
    final changed = '# Updated Section\n${'C' * 950}\n';
    final body = unchanged + changed;
    final previousChunks = ForAiChunkDiffService.splitText(unchanged + previous);
    final diff = ForAiChunkDiffService.diffNoteBody(
      noteId: 'note-xyz',
      newBody: body,
      previousChunks: previousChunks,
    );
    final note = ForAiNote(
      id: 'note-xyz',
      title: 'Windows Parity Note',
      body: body,
      createdAt: now,
      updatedAt: now,
    );
    final receipt = await bridge.sendFeedbackNote(
      note: note,
      diff: diff,
      explicitSend: true,
      accountRouterModelSelection: 'gemini-4-neon-medium',
    );
    expect(receipt.ok, isTrue);
    expect(receipt.added, equals(1));
    expect(receipt.dispatchStarted, isTrue);
    expect(capturedAuth, equals('Bearer ocf_test_token_value_for_unit_test_1234567890'));
    expect((capturedPayload['items'] as List).length, equals(1));
    final item = (capturedPayload['items'] as List).single as Map<String, dynamic>;
    expect(item['text'], contains(changed.trim()));
    expect(item['text'], isNot(contains(unchanged.trim())));
    expect(item['text'], contains('noteId=note-xyz'));
    expect(item['accountRouterModelSelection'], 'gemini-4-neon-medium');

    const fullBody = 'No usable changed-section snapshot; send the whole note.';
    await bridge.sendFeedbackNote(
      note: ForAiNote(
        id: 'note-full',
        title: 'Full note fallback',
        body: fullBody,
        createdAt: now,
        updatedAt: now,
      ),
      explicitSend: true,
    );
    final fallbackItem =
        (capturedPayload['items'] as List).single as Map<String, dynamic>;
    expect(fallbackItem['text'], equals(fullBody));
    expect(fallbackItem.containsKey('accountRouterModelSelection'), isFalse);

    await bridge.sendFeedbackNote(
      note: ForAiNote(
        id: 'note-gpt6',
        title: 'Explicit GPT-6 Luna',
        body: 'Use the exact configured Router model id.',
        createdAt: now,
        updatedAt: now,
      ),
      explicitSend: true,
      accountRouterModelSelection: 'gpt-6-luna',
    );
    final gpt6Item =
        (capturedPayload['items'] as List).single as Map<String, dynamic>;
    expect(gpt6Item['accountRouterModelSelection'], 'gpt-6-luna');
  });

  testWidgets('ForAiConnectorScreen exposes Windows connection & OS parity UI instead of Mac-only block', (tester) async {
    final mockClient = MockClient((request) async {
      return http.Response(
        jsonEncode({
          'ok': true,
          'config': {'enabled': false, 'threshold': 3},
          'items': [],
          'hasIngressToken': true,
          'runtimeSlots': {'availableSlots': 1, 'maxDispatches': 2},
        }),
        200,
      );
    });
    final bridge = ForAiOnlyChatBridge(
      client: mockClient,
      overrideEndpoint: 'http://127.0.0.1:50471',
    );

    await tester.pumpWidget(
      MaterialApp(
        home: ForAiConnectorScreen(bridge: bridge),
      ),
    );
    await tester.pumpAndSettle();

    if (Platform.isWindows) {
      expect(find.text('Windows · Only Chat 연결'), findsOneWidget);
      expect(find.text('연결 코드는 Mac 앱에서 만듭니다'), findsNothing);
    }
    expect(find.text('Mac ↔ Windows 기능 호환 상태 (OS Parity)'), findsOneWidget);
    expect(find.text('토큰 저장'), findsOneWidget);
  });

  test('ForAiNoteHistoryService keeps up to 5 snapshots, expires >7d entries, and preserves before_restore', () async {
    final svc = ForAiNoteHistoryService();
    final t0 = DateTime.parse('2026-11-10T00:00:00Z');
    await svc.recordSnapshot(noteId: 'n1', title: 'T', body: 'Old > 7 days body', reason: 'auto', now: t0);

    final baseNow = DateTime.parse('2026-11-20T12:00:00Z');
    for (var i = 1; i <= 6; i++) {
      await svc.recordSnapshot(
        noteId: 'n1',
        title: 'T',
        body: 'Version $i content',
        reason: 'auto',
        now: baseNow.add(Duration(minutes: i)),
      );
    }
    // Duplicate top snapshot should be deduplicated
    await svc.recordSnapshot(
      noteId: 'n1',
      title: 'T',
      body: 'Version 6 content',
      reason: 'auto',
      now: baseNow.add(const Duration(minutes: 7)),
    );

    final list = await svc.listSnapshots('n1', now: baseNow.add(const Duration(minutes: 8)));
    expect(list.length, equals(5));
    expect(list.first.body, equals('Version 6 content'));
    expect(list.any((s) => s.body == 'Old > 7 days body'), isFalse);

    final target = list.last;
    final restored = await svc.restoreSnapshot(
      noteId: 'n1',
      snapshotId: target.id,
      currentTitle: 'T',
      currentBody: 'Unsaved latest text',
      now: baseNow.add(const Duration(minutes: 9)),
    );
    expect(restored, isNotNull);
    expect(restored!.body, equals(target.body));

    final afterRestore = await svc.listSnapshots('n1', now: baseNow.add(const Duration(minutes: 9)));
    expect(afterRestore.first.reason, equals('before_restore'));
    expect(afterRestore.first.body, equals('Unsaved latest text'));
  });

  test('ForAiLocalDiagnosticsApi exposes loopback GET health/parity/history, rejects POST, and cleans endpoint', () async {
    final tempDir = await Directory.systemTemp.createTemp('forai-diag-test-');
    final epFile = File('${tempDir.path}${Platform.pathSeparator}endpoint.json');
    final api = ForAiLocalDiagnosticsApi(
      endpointFileOverride: epFile,
      getHealthSnapshot: () => {'noteCount': 3, 'isSyncInFlight': false},
      getNotesSummary: () => {'noteCount': 3, 'notes': []},
      getParitySummary: () => {
        'total': 7,
        'needsAttentionCount': 3,
      },
      getHistoryForNote: (id) => [
        {'id': 'snap_1', 'noteId': id, 'reason': 'auto'}
      ],
    );

    final prevOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final ioClient = HttpClient();
    try {
      final baseUrl = await api.start();
      expect(await epFile.exists(), isTrue);
      final epJson = jsonDecode(await epFile.readAsString()) as Map<String, dynamic>;
      expect(epJson['url'], equals(baseUrl));
      expect(epJson['port'], equals(api.port));

      Future<({int statusCode, String body})> callEndpoint(String method, String path) async {
        final req = await ioClient.openUrl(method, Uri.parse('$baseUrl$path'));
        final resp = await req.close();
        final body = await resp.transform(utf8.decoder).join();
        return (statusCode: resp.statusCode, body: body);
      }

      final healthResp = await callEndpoint('GET', '/api/health');
      expect(healthResp.statusCode, equals(200));
      expect(jsonDecode(healthResp.body)['noteCount'], equals(3));

      final parityResp = await callEndpoint('GET', '/api/parity');
      expect(parityResp.statusCode, equals(200));
      expect(jsonDecode(parityResp.body)['needsAttentionCount'], equals(3));

      final historyResp = await callEndpoint('GET', '/api/history?noteId=n-test');
      expect(historyResp.statusCode, equals(200));
      expect((jsonDecode(historyResp.body)['snapshots'] as List).length, equals(1));

      final postResp = await callEndpoint('POST', '/api/health');
      expect(postResp.statusCode, equals(405));
    } finally {
      ioClient.close(force: true);
      HttpOverrides.global = prevOverrides;
      await api.stop();
      expect(await epFile.exists(), isFalse);
      await tempDir.delete(recursive: true);
    }
  });

  test('ForAiOsParityService baseline includes sync/history/diagnostics Win->Mac parity items', () {
    final items = ForAiOsParityService.defaultBaseline();
    final ids = items.map((e) => e.featureId).toSet();
    expect(ids, contains('sync-focus-ime-guard'));
    expect(ids, contains('note-history-7d-backup'));
    expect(ids, contains('forai-local-diagnostics-api'));
    expect(ids, contains('delayed-feedback-outbox-retention'));
    expect(ids, contains('cloudflare-429-ua-sync'));
    expect(ids, contains('cross-os-auto-sync-bridge'));
    final macOnlyBrowserAuth = items.singleWhere(
      (e) => e.featureId == 'threef-macos-google-oauth-protected-browser',
    );
    expect(macOnlyBrowserAuth.sourceOs, 'mac');
    expect(macOnlyBrowserAuth.targetOs, 'windows');
    expect(macOnlyBrowserAuth.status, 'unsupported');
    expect(macOnlyBrowserAuth.needsAttentionOnCurrentOs, isFalse);
    expect(macOnlyBrowserAuth.notes, contains('Windows 자체 인증·보호 흐름'));
  });

  test('ForAiOnlyChatBridge.inferAppId routes distinct projects and supports macOS loopback probe', () async {
    expect(ForAiOnlyChatBridge.inferAppId('FF 프로젝트 점검', 'Focus Fence 개선'), equals('focus_fence'));
    expect(ForAiOnlyChatBridge.inferAppId('3F 브라우저 X FF', '탭 안정화'), equals('threef_browser'));
    expect(ForAiOnlyChatBridge.inferAppId('vintage pomodro', '타이머 추가'), equals('pomodoro'));
    expect(ForAiOnlyChatBridge.inferAppId('속기 키보드', '스테노 사전'), equals('plover_steno'));
    expect(ForAiOnlyChatBridge.inferAppId('Secom 연동', '출입 체크'), equals('secom'));
    expect(ForAiOnlyChatBridge.inferAppId('AI auto router', '모델 선택'), equals('only_chat'));
    expect(ForAiOnlyChatBridge.inferAppId('일반 아이디어', '[project:detox] 차단 추가'), equals('detox'));
    expect(ForAiOnlyChatBridge.inferAppId('Windows Parity Note', 'Chunk diff sync'), equals('for_ai'));

    final probeClient = MockClient((request) async {
      if (request.url.toString() == 'http://127.0.0.1:8899/api/status') {
        return http.Response('{"ok":true}', 200);
      }
      return http.Response('{}', 404);
    });
    final bridge = ForAiOnlyChatBridge(client: probeClient);
    final ep = await bridge.discoverEndpoint(
      environment: <String, String>{},
      isMacOverride: true,
    );
    expect(ep, isNotNull);
    expect(ep!.url, equals('http://127.0.0.1:8899'));
    expect(ep.port, equals(8899));
  });

  test('ForAiOsParityService.mergeParityItems prefers newer timestamps', () {
    final older = ForAiOsParityItem(
      featureId: 'ai-chart-cards',
      title: 'Chart Cards',
      sourceOs: 'windows',
      targetOs: 'mac',
      status: 'pending',
      updatedAt: DateTime.parse('2026-11-20T00:00:00Z'),
    );
    final newer = ForAiOsParityItem(
      featureId: 'ai-chart-cards',
      title: 'Chart Cards',
      sourceOs: 'windows',
      targetOs: 'mac',
      status: 'implemented',
      updatedAt: DateTime.parse('2026-11-21T10:00:00Z'),
    );
    final merged = ForAiOsParityService.mergeParityItems([older], [newer]);
    expect(merged.single.status, equals('implemented'));
  });
}
