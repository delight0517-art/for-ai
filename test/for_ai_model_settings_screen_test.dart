import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/services/for_ai_model_settings_service.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';
import 'package:memo_squares/ui/for_ai_model_settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('edits model and effort in the current account settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'bluecloud_cloud_user_id': 'account-a',
    });
    await tester.pumpWidget(
      const MaterialApp(home: ForAiModelSettingsScreen()),
    );
    await tester.pumpAndSettle();

    expect(find.text('AI 모델 · 코딩 난이도'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('for-ai-default-model')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gemini 4 Hydrogen').last);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('for-ai-special-scenario-enabled')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('for-ai-special-model')), findsOneWidget);

    final prefs = await SharedPreferences.getInstance();
    final loaded = await ForAiModelSettingsService.load(
      accountId: 'account-a',
      prefs: prefs,
    );
    expect(loaded.defaultModel, 'Gemini 4 Hydrogen');
    expect(loaded.enableSpecialScenario, isTrue);
    expect(prefs.getString(ForAiModelSettingsService.prefsKey), isNull);
  });

  testWidgets('stores logged-out selections separately from account settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await tester.pumpWidget(
      const MaterialApp(home: ForAiModelSettingsScreen()),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('for-ai-default-model')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gemini 4 Hydrogen').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('for-ai-default-effort')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('high').last);
    await tester.pumpAndSettle();

    final prefs = await SharedPreferences.getInstance();
    final loaded = await ForAiModelSettingsService.load(prefs: prefs);
    expect(loaded.defaultEffort, 'high');
    expect(
      prefs.getString('for_ai_model_settings_v1_account_account-a'),
      isNull,
    );
  });

  testWidgets('loads, reorders, and saves Router priority with revision CAS', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'bluecloud_cloud_user_id': 'account-a',
      'bluecloud_token': 'test-token',
    });
    final requests = <http.Request>[];
    final service = BlueCloudSyncService(
      client: MockClient((request) async {
        requests.add(request);
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'state': {
                '_rev': 4,
                'accountIds': ['luna-primary', 'hydrogen-fallback'],
              },
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'state': {
              '_rev': 5,
              'accountIds': ['hydrogen-fallback', 'luna-primary'],
              'deviceId': 'mac-test',
            },
          }),
          200,
        );
      }),
    );
    await tester.pumpWidget(
      MaterialApp(home: ForAiModelSettingsScreen(syncService: service)),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('for-ai-router-priority-refresh')),
    );
    await tester.pumpAndSettle();
    expect(find.text('luna-primary'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('for-ai-router-priority-down-0')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('for-ai-router-priority-save')));
    await tester.pumpAndSettle();

    expect(requests.map((request) => request.method), ['GET', 'GET', 'PUT']);
    expect(jsonDecode(requests.last.body), {
      '_rev': 4,
      'accountIds': ['hydrogen-fallback', 'luna-primary'],
      'deviceId': isNotEmpty,
    });
    expect(find.text('Cloud 최신본 · rev 5'), findsOneWidget);
  });

  testWidgets(
    'displays account-chain availability (authentication_required/available) and null quota, and preserves status after reorder save',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_cloud_user_id': 'account-a',
        'bluecloud_token': 'test-token',
      });
      final service = BlueCloudSyncService(
        client: MockClient((request) async {
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode({
                'state': {
                  '_rev': 12,
                  'thresholdPercent': 10,
                  'accountIds': ['luna-1', 'hydrogen-1', 'qwen-local'],
                  'accounts': [
                    {
                      'id': 'luna-1',
                      'label': 'GPT-6 Luna 계정 1',
                      'model': 'gpt-6-luna',
                      'availability': 'authentication_required',
                      'quotaPercent': null,
                      'enabled': true,
                    },
                    {
                      'id': 'hydrogen-1',
                      'label': 'Gemini 4 Hydrogen',
                      'model': 'gemini-4-hydrogen-medium',
                      'availability': 'available',
                      'quotaPercent': null,
                      'enabled': true,
                    },
                    {
                      'id': 'qwen-local',
                      'label': 'Local Qwen',
                      'model': 'qwen2.5:3b',
                      'availability': 'quota_limited',
                      'remainingPercent': 0,
                      'enabled': true,
                    },
                  ],
                },
              }),
              200,
              headers: const {
                'content-type': 'application/json; charset=utf-8',
              },
            );
          }
          return http.Response(
            jsonEncode({
              'state': {
                '_rev': 13,
                'accountIds': ['hydrogen-1', 'luna-1', 'qwen-local'],
                'deviceId': 'ios-test',
              },
            }),
            200,
            headers: const {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      await tester.pumpWidget(
        MaterialApp(home: ForAiModelSettingsScreen(syncService: service)),
      );
      await tester.pumpAndSettle();

      // Verify summary banner highlights the first eligible account (rank 2 hydrogen-1).
      expect(
        find.byKey(const ValueKey('for-ai-router-chain-summary')),
        findsOneWidget,
      );
      expect(
        find.textContaining('활성 후보: 2순위 gemini-4-hydrogen-medium (hydrogen-1)'),
        findsOneWidget,
      );
      expect(find.textContaining('가용 1/3'), findsOneWidget);
      expect(find.textContaining('인증 필요 1개'), findsOneWidget);

      // Verify per-row availability and null quota badges.
      expect(find.text('인증 필요 (authentication_required)'), findsOneWidget);
      expect(find.text('가용 (available)'), findsOneWidget);
      expect(find.text('할당량 제한 (quota_limited)'), findsOneWidget);
      expect(find.text('할당량 null (제한 없음)'), findsNWidgets(2));
      expect(find.text('할당량 0%'), findsOneWidget);

      // Reorder hydrogen-1 up to rank 1 and save.
      await tester.tap(
        find.byKey(const ValueKey('for-ai-router-priority-up-1')),
      );
      await tester.pumpAndSettle();
      expect(find.text('저장 전'), findsOneWidget);
      expect(
        find.textContaining('활성 후보: 1순위 gemini-4-hydrogen-medium (hydrogen-1)'),
        findsOneWidget,
      );

      final saveButton = find.byKey(
        const ValueKey('for-ai-router-priority-save'),
      );
      await tester.ensureVisible(saveButton);
      await tester.pumpAndSettle();
      await tester.tap(saveButton);
      await tester.pumpAndSettle();

      // Status badges remain visible even when server PUT response omits accounts.
      expect(find.textContaining('Cloud 최신본 · rev 13'), findsOneWidget);
      expect(find.text('가용 (available)'), findsOneWidget);
      expect(find.text('인증 필요 (authentication_required)'), findsOneWidget);
    },
  );

  testWidgets(
    'shows read-only local account-chain status when signed out with accountChainLoader',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      var loadCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: ForAiModelSettingsScreen(
            accountChainLoader: () async {
              loadCount += 1;
              return <String, dynamic>{
                'revision': loadCount == 1 ? 97 : 98,
                'thresholdPercent': 10,
                'accounts': [
                  {
                    'id': 'hydrogen-1',
                    'rank': 2,
                    'model': 'gemini-4-hydrogen',
                    'availability': 'available',
                    'quotaPercent': 85,
                    'enabled': true,
                  },
                  {
                    'id': 'luna-1',
                    'rank': 1,
                    'model': 'gpt-6-luna',
                    'availability': 'authentication_required',
                    'quotaPercent': null,
                    'enabled': true,
                  },
                ],
              };
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.textContaining('rev 97'), findsOneWidget);
      expect(
        find.textContaining('활성 후보: 2순위 gemini-4-hydrogen (hydrogen-1)'),
        findsOneWidget,
      );
      expect(find.text('1순위'), findsOneWidget);
      expect(find.text('2순위'), findsOneWidget);
      expect(find.text('인증 필요 (authentication_required)'), findsOneWidget);
      expect(find.text('가용 (available)'), findsOneWidget);
      expect(find.text('할당량 null (제한 없음)'), findsOneWidget);
      expect(find.text('할당량 85%'), findsOneWidget);
      // Read-only local mode must not show reorder handles/buttons or enable save.
      expect(
        find.byKey(const ValueKey('for-ai-router-priority-up-0')),
        findsNothing,
      );
      final saveButton = tester.widget<FilledButton>(
        find.byKey(const ValueKey('for-ai-router-priority-save')),
      );
      expect(saveButton.onPressed, isNull);

      // Refresh reloads read-only local chain revision without mutating priority.
      final refreshButton = find.byKey(
        const ValueKey('for-ai-router-priority-refresh'),
      );
      await tester.ensureVisible(refreshButton);
      await tester.pumpAndSettle();
      await tester.tap(refreshButton);
      await tester.pumpAndSettle();
      expect(loadCount, 2);
      expect(find.textContaining('rev 98'), findsOneWidget);

      // Fallback & auto-recover policy toggles persist across settings saves.
      final fallbackSwitch = find.byKey(
        const ValueKey('for-ai-router-fallback-enabled'),
      );
      final recoverSwitch = find.byKey(
        const ValueKey('for-ai-router-auto-recover'),
      );
      await tester.ensureVisible(fallbackSwitch);
      await tester.pumpAndSettle();
      await tester.tap(fallbackSwitch);
      await tester.pumpAndSettle();
      await tester.ensureVisible(recoverSwitch);
      await tester.pumpAndSettle();
      await tester.tap(recoverSwitch);
      await tester.pumpAndSettle();

      final savedSettings = await ForAiModelSettingsService.load();
      expect(savedSettings.enableAccountFallback, isFalse);
      expect(savedSettings.autoRecoverPrimaryAccount, isFalse);
    },
  );

  testWidgets(
    'selecting dynamic AIEB router model normalizes unsupported effort and saves',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: ForAiModelSettingsScreen(
            accountChainLoader: () async => <String, dynamic>{
              'revision': 12,
              'accounts': [
                {
                  'id': 'custom-1',
                  'rank': 1,
                  'availability': 'available',
                  'models': [
                    {
                      'id': 'custom-flash-low',
                      'name': 'Custom Flash (Low)',
                    },
                    {
                      'id': 'custom-flash-high',
                      'name': 'Custom Flash (High)',
                    },
                  ],
                },
              ],
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final modelDropdown = find.byKey(const ValueKey('for-ai-default-model'));
      await tester.ensureVisible(modelDropdown);
      await tester.pumpAndSettle();
      await tester.tap(modelDropdown);
      await tester.pumpAndSettle();
      final customFlashItem = find.text('Custom Flash').last;
      await tester.ensureVisible(customFlashItem);
      await tester.pumpAndSettle();
      await tester.tap(customFlashItem);
      await tester.pumpAndSettle();

      final saved = await ForAiModelSettingsService.load();
      expect(saved.defaultModel, 'custom-flash');
      expect(saved.defaultEffort, 'low');
      expect(saved.routerModelEffortLevels['custom-flash'], ['low', 'high']);
      final routing = saved.buildTaskRoutingForRun(runCounter: 1);
      expect(routing.accountRouterModelSelection, 'custom-flash-low');
    },
  );

  testWidgets(
    'queries GET /api/v1/account-chain via routerBridge without mutating priority or auto-authenticating',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final recordedRequests = <String>[];
      final routerBridge = ForAiOnlyChatBridge(
        client: MockClient((request) async {
          recordedRequests.add('${request.method} ${request.url.path}');
          if (request.method == 'GET' &&
              request.url.path == '/api/v1/account-chain') {
            return http.Response(
              jsonEncode({
                'apiVersion': 1,
                'revision': 97,
                'accounts': [
                  {
                    'id': 'luna-1',
                    'rank': 1,
                    'model': 'gpt-6-luna',
                    'availability': 'authentication_required',
                    'quotaPercent': null,
                    'enabled': true,
                  },
                  {
                    'id': 'hydrogen-1',
                    'rank': 2,
                    'model': 'gemini-4-hydrogen',
                    'availability': 'available',
                    'quotaPercent': 85,
                    'enabled': true,
                  },
                ],
              }),
              200,
            );
          }
          return http.Response('Not Found', 404);
        }),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: ForAiModelSettingsScreen(routerBridge: routerBridge),
        ),
      );
      await tester.pumpAndSettle();

      expect(recordedRequests, ['GET /api/v1/account-chain']);
      expect(find.textContaining('rev 97'), findsOneWidget);
      expect(find.text('1순위'), findsOneWidget);
      expect(find.text('2순위'), findsOneWidget);
      expect(find.text('gpt-6-luna · luna-1'), findsOneWidget);
      expect(find.text('gemini-4-hydrogen · hydrogen-1'), findsOneWidget);
      expect(find.text('인증 필요 (authentication_required)'), findsOneWidget);
      expect(find.text('가용 (available)'), findsOneWidget);
      expect(find.text('할당량 null (제한 없음)'), findsOneWidget);
      expect(find.text('할당량 85%'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('for-ai-router-priority-up-0')),
        findsNothing,
      );
      final saveButton = tester.widget<FilledButton>(
        find.byKey(const ValueKey('for-ai-router-priority-save')),
      );
      expect(saveButton.onPressed, isNull);
    },
  );
}
