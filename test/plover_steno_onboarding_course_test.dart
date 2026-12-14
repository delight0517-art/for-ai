import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:memo_squares/services/plover_steno_onboarding_course.dart';
import 'package:memo_squares/ui/plover_steno_onboarding_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('PloverStenoOnboardingCourse enforces sequential checkpoints from device setup to first word', () async {
    var progress = await PloverStenoOnboardingCourse.loadProgress();
    expect(progress.completedCount, 0);
    expect(progress.currentCheckpointId, 'cp-01-device-setup');

    // Out-of-order attempt is blocked before cp-01 is completed.
    final blocked = PloverStenoOnboardingCourse.verifyInput(
      current: progress,
      checkpointId: 'cp-04-first-word',
      rawInput: 'HRO',
    );
    expect(blocked.passed, isFalse);
    expect(blocked.nextCheckpointId, 'cp-01-device-setup');

    // Step 1: Device & protocol setup
    final step1 = PloverStenoOnboardingCourse.verifyInput(
      current: progress,
      checkpointId: 'cp-01-device-setup',
      rawInput: 'gemini_pr',
    );
    expect(step1.passed, isTrue);
    expect(step1.checkpointCompleted, isTrue);
    expect(step1.progress.selectedProtocol, 'GEMINI_PR');
    expect(step1.nextCheckpointId, 'cp-02-home-position');
    progress = step1.progress;

    // Step 2: Home position
    final step2 = PloverStenoOnboardingCourse.verifyInput(
      current: progress,
      checkpointId: 'cp-02-home-position',
      rawInput: 'S-T-P-H',
    );
    expect(step2.passed, isTrue);
    expect(step2.checkpointCompleted, isTrue);
    expect(step2.nextCheckpointId, 'cp-03-checkpoint-map');
    progress = step2.progress;

    // Step 3: Checkpoint map requires ST, AO, FRPB
    final map1 = PloverStenoOnboardingCourse.verifyInput(
      current: progress,
      checkpointId: 'cp-03-checkpoint-map',
      rawInput: 'ST',
    );
    expect(map1.passed, isTrue);
    expect(map1.checkpointCompleted, isFalse);
    progress = map1.progress;

    final map2 = PloverStenoOnboardingCourse.verifyInput(
      current: progress,
      checkpointId: 'cp-03-checkpoint-map',
      rawInput: 'AO',
    );
    expect(map2.passed, isTrue);
    expect(map2.checkpointCompleted, isFalse);
    progress = map2.progress;

    final map3 = PloverStenoOnboardingCourse.verifyInput(
      current: progress,
      checkpointId: 'cp-03-checkpoint-map',
      rawInput: 'FRPB',
    );
    expect(map3.passed, isTrue);
    expect(map3.checkpointCompleted, isTrue);
    expect(map3.nextCheckpointId, 'cp-04-first-word');
    progress = map3.progress;

    // Step 4: First steno word success
    final step4 = PloverStenoOnboardingCourse.verifyInput(
      current: progress,
      checkpointId: 'cp-04-first-word',
      rawInput: 'HRO',
    );
    expect(step4.passed, isTrue);
    expect(step4.checkpointCompleted, isTrue);
    expect(step4.courseCompleted, isTrue);
    expect(step4.progress.firstWordInput, 'HRO');

    // Persistence round-trip
    await PloverStenoOnboardingCourse.saveProgress(step4.progress);
    final reloaded = await PloverStenoOnboardingCourse.loadProgress();
    expect(reloaded.isCourseCompleted, isTrue);
    expect(reloaded.firstWordInput, 'HRO');
    expect(reloaded.selectedProtocol, 'GEMINI_PR');
  });

  testWidgets('PloverStenoOnboardingScreen guides user from setup through first word completion', (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      const MaterialApp(
        home: PloverStenoOnboardingScreen(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('입문자 체크포인트 진행률 (0 / 4)'), findsOneWidget);

    final inputField = find.byKey(const Key('plover_onboarding_input'));
    final verifyBtn = find.byKey(const Key('plover_onboarding_verify_btn'));

    Future<void> submit(String value) async {
      await tester.ensureVisible(inputField);
      await tester.enterText(inputField, value);
      await tester.ensureVisible(verifyBtn);
      await tester.tap(verifyBtn);
      await tester.pumpAndSettle();
    }

    // 1. Device setup
    await submit('NKRO');
    expect(find.text('입문자 체크포인트 진행률 (1 / 4)'), findsOneWidget);

    // 2. Home position
    await submit('STPH');
    expect(find.text('입문자 체크포인트 진행률 (2 / 4)'), findsOneWidget);

    // 3. Checkpoint map (sequential nodes)
    await submit('ST');
    await submit('AO');
    await submit('FRPB');
    expect(find.text('입문자 체크포인트 진행률 (3 / 4)'), findsOneWidget);

    // 4. First steno word
    await submit('HRO');
    expect(find.text('입문자 온보딩 코스 완주 완료! (첫 단어: HRO)'), findsOneWidget);
  });

  test('PloverStenoOnboardingCourse starterGuideTopics and buildInstantTutorReply cover usage, features, and settings', () {
    final categories = PloverStenoOnboardingCourse.starterGuideTopics
        .map((t) => t.category)
        .toList();
    expect(categories, containsAll(<String>['사용법', '기능', '설정']));

    final cp1 = PloverStenoOnboardingCourse.checkpoints.first;
    final settingsReply = PloverStenoOnboardingCourse.buildInstantTutorReply(
      question: '프로토콜 설정 방법 알려줘',
      checkpoint: cp1,
    );
    expect(settingsReply, contains('GEMINI_PR'));
    expect(settingsReply, contains('OnlyChat(8899)+aieb'));

    final featureReply = PloverStenoOnboardingCourse.buildInstantTutorReply(
      question: '주요 기능과 동기화가 궁금해요',
      checkpoint: cp1,
    );
    expect(featureReply, contains('양방향 동기화'));

    final usageReply = PloverStenoOnboardingCourse.buildInstantTutorReply(
      question: '사용법 처음부터 알려줘',
      checkpoint: cp1,
    );
    expect(usageReply, contains('체크포인트 맵 순서'));
  });

  testWidgets('PloverStenoOnboardingScreen integrates OnlyChat tutor chat & starter guide chips', (WidgetTester tester) async {
    FlutterSecureStorage.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(1000, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final mockClient = MockClient((request) async {
      if (request.method == 'GET' && request.url.path == '/api/status') {
        return http.Response(
          jsonEncode({
            'ok': true,
            'accountRouter': {
              'accounts': [
                {
                  'id': 'ollama-local',
                  'enabled': true,
                  'availability': 'available',
                  'models': [
                    {'id': 'qwen2.5:3b'},
                  ],
                },
              ],
            },
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          request.url.path == '/api/forai-feedback/ingest') {
        return http.Response(
          jsonEncode({
            'ok': true,
            'added': 1,
            'coalesced': 0,
            'pendingCount': 1,
            'dispatch': {
              'started': true,
              'reason': 'dispatched',
              'runId': 'run-tutor-ui',
            },
          }),
          200,
        );
      }
      return http.Response('Not Found', 404);
    });

    final bridge = ForAiOnlyChatBridge(
      client: mockClient,
      overrideEndpoint: 'http://127.0.0.1:8899',
    );
    await bridge.saveIngressToken('ocf_test_token_value_for_unit_test_1234567890');

    await tester.pumpWidget(
      MaterialApp(
        home: PloverStenoOnboardingScreen(bridge: bridge),
      ),
    );
    await tester.pumpAndSettle();

    // Welcome message & 3 starter guide chips (usage, features, settings)
    expect(find.byKey(const Key('plover_tutor_card')), findsOneWidget);
    expect(find.byKey(const Key('plover_tutor_chip_guide-usage')), findsOneWidget);
    expect(find.byKey(const Key('plover_tutor_chip_guide-features')), findsOneWidget);
    expect(find.byKey(const Key('plover_tutor_chip_guide-settings')), findsOneWidget);

    expect(find.byKey(const Key('plover_tutor_route_badge')), findsOneWidget);
    expect(
      find.textContaining('aieb 저가형 자동 라우팅 · qwen2.5:3b'),
      findsOneWidget,
    );

    // Tap settings starter guide chip -> sends to OnlyChat(8899)+aieb and shows instant reply
    final settingsChip = find.byKey(const Key('plover_tutor_chip_guide-settings'));
    await tester.ensureVisible(settingsChip);
    await tester.tap(settingsChip);
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    expect(
      find.textContaining(
        'OnlyChat(8899)+aieb 저가형 튜터 전송 완료 (모델: qwen2.5:3b, dispatched)',
      ),
      findsOneWidget,
    );

    // Custom question via tutor input field
    final tutorInput = find.byKey(const Key('plover_tutor_input'));
    final sendBtn = find.byKey(const Key('plover_tutor_send_btn'));
    await tester.ensureVisible(tutorInput);
    await tester.enterText(tutorInput, '앱 사용법 간단히 요약해줘');
    await tester.ensureVisible(sendBtn);
    await tester.tap(sendBtn);
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pumpAndSettle();

    expect(find.text('앱 사용법 간단히 요약해줘'), findsOneWidget);
    expect(find.textContaining('상단 체크포인트 맵 순서'), findsOneWidget);
  });

  test('ForAiOnlyChatBridge.resolvePloverTutorRoute and sendPloverTutorQuery auto-select low-cost aieb model', () async {
    final mockClient = MockClient((request) async {
      if (request.method == 'GET' && request.url.path == '/api/status') {
        expect(
          request.headers['Authorization'],
          equals('Bearer ocf_test_token_value_for_unit_test_1234567890'),
        );
        return http.Response(
          jsonEncode({
            'accountRouter': {
              'accounts': [
                {
                  'id': 'claude-main',
                  'provider': 'anthropic',
                  'enabled': true,
                  'models': [
                    {'id': 'claude-opus-5-5-high'},
                  ],
                },
                {
                  'id': 'gemini-low',
                  'provider': 'google',
                  'enabled': true,
                  'models': [
                    {'id': 'gemini-4-hydrogen-low'},
                  ],
                },
              ],
            },
          }),
          200,
        );
      }
      if (request.method == 'POST' &&
          request.url.path == '/api/forai-feedback/ingest') {
        return http.Response(
          jsonEncode({
            'ok': true,
            'added': 1,
            'coalesced': 0,
            'pendingCount': 1,
            'dispatch': {
              'started': true,
              'reason': 'dispatched',
              'runId': 'run-aieb-low',
            },
          }),
          200,
        );
      }
      return http.Response('Not Found', 404);
    });

    final bridge = ForAiOnlyChatBridge(
      client: mockClient,
      overrideEndpoint: 'http://127.0.0.1:8899',
    );
    await bridge.saveIngressToken('ocf_test_token_value_for_unit_test_1234567890');

    final route = await bridge.resolvePloverTutorRoute();
    expect(route['connected'], isTrue);
    expect(route['routerTarget'], equals('aieb'));
    expect(route['costTier'], equals('low_cost'));
    expect(route['selectedModel'], equals('gemini-4-hydrogen-low'));

    final receipt = await bridge.sendPloverTutorQuery(
      question: '홈 포지션 손가락 배치 알려줘',
      checkpointId: 'cp-02-home-position',
    );
    expect(receipt.ok, isTrue);
    expect(receipt.selectedModel, equals('gemini-4-hydrogen-low'));
    expect(receipt.routerTarget, equals('aieb'));
    expect(receipt.costTier, equals('low_cost'));
  });
}
