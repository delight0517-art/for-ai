import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/services/for_ai_model_settings_service.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('inferAppId routes 속기/plover_steno notes to plover_steno', () {
    expect(
      ForAiOnlyChatBridge.inferAppId('속기 키보드 초보자 코스', 'Plover 4.0 셋업'),
      'plover_steno',
    );
    expect(
      ForAiOnlyChatBridge.inferAppId('Normal Note', 'Just text'),
      'for_ai',
    );
  });

  test('defaultRoutingProfileForApp provides low-cost 8899+aieb profile for plover_steno', () {
    final profile = ForAiOnlyChatBridge.defaultRoutingProfileForApp('plover_steno');
    expect(profile, isNotNull);
    expect(profile!['profileId'], 'plover_steno_tutor_low_cost');
    expect(profile['onlyChatPort'], 8899);
    expect(profile['routerTarget'], 'aieb');
    expect(profile['costTier'], 'low_cost');
    expect(
      (profile['preferredModels'] as List).first,
      'qwen2.5:3b',
    );
    expect(ForAiOnlyChatBridge.defaultRoutingProfileForApp('for_ai'), isNull);
  });

  test('selectLowCostTutorModel falls back to qwen2.5:3b when offline and avoids throttled/expensive models when online', () {
    final offline = ForAiOnlyChatBridge.selectLowCostTutorModel(null);
    expect(offline['selectedModel'], 'qwen2.5:3b');
    expect(offline['reason'], 'offline_default_low_cost_profile');

    final online = ForAiOnlyChatBridge.selectLowCostTutorModel({
      'accountRouter': {
        'accounts': [
          {
            'id': 'ollama-local',
            'enabled': true,
            'provider': 'local-openai-compatible',
            'availability': 'throttled',
            'models': [
              {'id': 'qwen2.5:3b'},
            ],
          },
          {
            'id': 'antigravity-1',
            'enabled': true,
            'provider': 'antigravity',
            'availability': 'available',
            'models': [
              {'id': 'claude-opus-5-5-high'},
              {'id': 'gemini-4-hydrogen-low'},
            ],
          },
        ],
      },
    });
    expect(online['selectedModel'], 'gemini-4-hydrogen-low');
    expect(online['accountId'], 'antigravity-1');
    expect(online['reason'], 'matched_preferred_low_cost_model');
  });

  test('sendPloverTutorQuery auto-connects aieb low-cost model selection via OnlyChat 8899', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    final tempDir = await Directory.systemTemp.createTemp('plover_tutor_test_');
    addTearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    late Map<String, dynamic> capturedPayload;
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
                  'provider': 'local-openai-compatible',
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
        capturedPayload = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'ok': true,
            'added': 1,
            'coalesced': 0,
            'pendingCount': 1,
            'dispatch': {'started': true, 'reason': 'dispatched', 'runId': 'run-1'},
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

    final receipt = await bridge.sendPloverTutorQuery(
      checkpointId: 'cp-01',
      question: '첫 자음 입력 방법이 궁금합니다',
    );
    expect(receipt.ok, isTrue);
    final item = (capturedPayload['items'] as List).single as Map<String, dynamic>;
    expect(item['appId'], 'plover_steno');
    expect(item['routerTarget'], 'aieb');
    expect(item['accountRouterModelSelection'], 'qwen2.5:3b');
    expect(
      (item['selectedRoute'] as Map<String, dynamic>)['selectedModel'],
      'qwen2.5:3b',
    );
    expect(
      (item['routingProfile'] as Map<String, dynamic>)['profileId'],
      'plover_steno_tutor_low_cost',
    );
  });

  test('sendPloverTutorQuery resolves low-cost aieb model even when automatic router sentinel is passed', () async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    late Map<String, dynamic> capturedPayload;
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
                  'availability': 'throttled',
                  'quotaThrottled': true,
                  'models': [
                    {'id': 'qwen2.5:3b'},
                  ],
                },
                {
                  'id': 'aieb-low-tier',
                  'enabled': true,
                  'availability': 'available',
                  'provider': 'account-router',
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
        capturedPayload = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'ok': true,
            'added': 1,
            'coalesced': 0,
            'pendingCount': 1,
            'dispatch': {'started': true, 'reason': 'dispatched', 'runId': 'run-2'},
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

    final receipt = await bridge.sendPloverTutorQuery(
      checkpointId: 'cp-02',
      question: '홈 포지션 손가락 배치 알려주세요',
      accountRouterModelSelection: kForAiAutomaticRouterModel,
    );
    expect(receipt.ok, isTrue);
    expect(receipt.selectedModel, 'gemini-4-hydrogen-low');
    expect(receipt.routerTarget, 'aieb');
    expect(receipt.costTier, 'low_cost');
    final item = (capturedPayload['items'] as List).single as Map<String, dynamic>;
    expect(item['accountRouterModelSelection'], 'gemini-4-hydrogen-low');
  });

  test('selectLowCostTutorModel skips request_rejected, quota_limited, and authentication_required accounts', () {
    final selected = ForAiOnlyChatBridge.selectLowCostTutorModel({
      'accountRouter': {
        'accounts': [
          {
            'id': 'ollama-local',
            'enabled': true,
            'availability': 'request_rejected',
            'models': [
              {'id': 'qwen2.5:3b'},
            ],
          },
          {
            'id': 'antigravity-limited',
            'enabled': true,
            'availability': 'quota_limited',
            'models': [
              {'id': 'gemini-4-hydrogen-low'},
            ],
          },
          {
            'id': 'auth-needed',
            'enabled': true,
            'availability': 'authentication_required',
            'models': [
              {'id': 'gemini-4-neon-low'},
            ],
          },
          {
            'id': 'aieb-healthy',
            'enabled': true,
            'availability': 'available',
            'provider': 'account-router',
            'models': [
              {'id': 'gemini-4-carbon-low'},
            ],
          },
        ],
      },
    });
    expect(selected['selectedModel'], 'gemini-4-carbon-low');
    expect(selected['accountId'], 'aieb-healthy');
    expect(selected['reason'], 'matched_preferred_low_cost_model');
  });
}
