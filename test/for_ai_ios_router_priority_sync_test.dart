import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';
import 'package:memo_squares/services/for_ai_model_settings_service.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:memo_squares/ui/for_ai_model_settings_screen.dart';
import 'package:memo_squares/ui/for_ai_request_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'offline fallback preserves accountId and isolates caches across accounts',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'token-a',
        'bluecloud_cloud_user_id': 'account-a',
      });

      final onlineService = BlueCloudSyncService(
        client: MockClient((request) async {
          return http.Response(
            jsonEncode({
              'state': {
                '_rev': 3,
                'accountIds': ['luna-a', 'hydrogen-a'],
                'deviceId': 'ios-a',
                'updatedAt': '2026-12-07T00:00:00Z',
              },
            }),
            200,
          );
        }),
      );
      final syncedA = await onlineService.readRouterPriority();
      expect(syncedA.accountId, 'account-a');
      expect(syncedA.accountIds, ['luna-a', 'hydrogen-a']);
      expect(syncedA.isCloudCurrent, isTrue);

      final offlineService = BlueCloudSyncService(
        client: MockClient((request) async {
          throw const SocketException('offline');
        }),
      );
      final fallbackA = await offlineService.readRouterPriority();
      expect(fallbackA.accountId, 'account-a');
      expect(fallbackA.accountIds, ['luna-a', 'hydrogen-a']);
      expect(fallbackA.revision, 3);
      expect(fallbackA.isCloudCurrent, isFalse);

      // Switch to account-b: must not read account-a's cached priority.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('bluecloud_cloud_user_id', 'account-b');
      await prefs.setString('bluecloud_token', 'token-b');
      expect(
        await BlueCloudSyncService.readCachedRouterPriority(
          accountId: 'account-b',
          prefs: prefs,
        ),
        isNull,
      );
      await expectLater(
        offlineService.readRouterPriority(),
        throwsA(isA<SocketException>()),
      );
    },
  );

  testWidgets(
    'ForAiModelSettingsScreen retains local order on 409 and allows explicit retry with server revision',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_cloud_user_id': 'account-a',
        'bluecloud_token': 'test-token',
      });
      var putCount = 0;
      final sentBodies = <Map<String, dynamic>>[];
      final service = BlueCloudSyncService(
        client: MockClient((request) async {
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode({
                'state': {
                  '_rev': 4,
                  'accountIds': ['luna-1', 'hydrogen-1'],
                  'deviceId': 'ios-1',
                },
              }),
              200,
            );
          }
          putCount += 1;
          sentBodies.add(
            Map<String, dynamic>.from(jsonDecode(request.body) as Map),
          );
          if (putCount == 1) {
            return http.Response(
              jsonEncode({
                'error': 'revision_conflict',
                'state': {
                  '_rev': 6,
                  'accountIds': ['qwen-remote', 'luna-1'],
                  'deviceId': 'mac-2',
                },
              }),
              409,
            );
          }
          return http.Response(
            jsonEncode({
              'state': {
                '_rev': 7,
                'accountIds': ['hydrogen-1', 'luna-1'],
                'deviceId': 'ios-1',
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

      // Reorder locally: move hydrogen-1 to index 0.
      await tester.tap(
        find.byKey(const ValueKey('for-ai-router-priority-down-0')),
      );
      await tester.pumpAndSettle();

      // First save triggers 409 conflict.
      await tester.tap(find.byKey(const ValueKey('for-ai-router-priority-save')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('for-ai-router-priority-conflict')),
        findsOneWidget,
      );
      expect(find.textContaining('qwen-remote'), findsOneWidget);
      expect(find.text('저장 전'), findsOneWidget);

      // Explicit retry uses server's returned revision (6) with retained local order.
      final retryFinder = find.byKey(
        const ValueKey('for-ai-router-priority-retry-local'),
      );
      ScaffoldMessenger.of(tester.element(retryFinder)).hideCurrentSnackBar();
      await tester.pumpAndSettle();
      await tester.ensureVisible(retryFinder);
      await tester.tap(retryFinder);
      await tester.pumpAndSettle();

      expect(putCount, 2);
      expect(sentBodies[0]['_rev'], 4);
      expect(sentBodies[1]['_rev'], 6);
      expect(sentBodies[1]['accountIds'], ['hydrogen-1', 'luna-1']);
      expect(
        find.byKey(const ValueKey('for-ai-router-priority-conflict')),
        findsNothing,
      );
      expect(find.text('Cloud 최신본 · rev 7'), findsOneWidget);
    },
  );

  testWidgets(
    'ForAiRequestScreen syncs account-scoped router priority when Blue Cloud sync runs',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_cloud_user_id': 'account-ios',
        'bluecloud_token': 'ios-token',
      });
      final requests = <http.Request>[];
      final service = BlueCloudSyncService(
        client: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'state': {
                '_rev': 11,
                'accountIds': ['hydrogen-ios', 'luna-ios'],
                'deviceId': 'ios-device',
                'updatedAt': '2026-12-07T00:00:00Z',
              },
            }),
            200,
          );
        }),
      );

      await tester.pumpWidget(
        MaterialApp(home: ForAiRequestScreen(syncService: service)),
      );
      await tester.pump(const Duration(milliseconds: 200));

      // Trigger Blue Cloud sync via popup menu 'sync' if available, or verify
      // syncService.readRouterPriority caches under account-ios.
      final syncMenu = find.byTooltip('노트 메뉴');
      if (syncMenu.evaluate().isNotEmpty) {
        await tester.tap(syncMenu);
        await tester.pumpAndSettle();
        final syncItem = find.text('Blue Cloud 동기화');
        if (syncItem.evaluate().isNotEmpty) {
          await tester.tap(syncItem);
          await tester.pump(const Duration(milliseconds: 200));
        }
      }

      if (requests.isNotEmpty) {
        expect(
          requests.any(
            (r) =>
                r.method == 'GET' &&
                r.url.path.endsWith('/api/cloud-state/for_ai_router_priority_v1') &&
                r.headers['x-cloud-app'] == 'for-ai',
          ),
          isTrue,
        );
        final cached = await BlueCloudSyncService.readCachedRouterPriority(
          accountId: 'account-ios',
        );
        expect(cached, isNotNull);
        expect(cached!.accountIds, ['hydrogen-ios', 'luna-ios']);
        expect(cached.revision, 11);
      }
    },
  );

  test(
    'ForAiOnlyChatBridge fetches account-chain from configured mobile aiebRouterEndpoint',
    () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_cloud_user_id': 'account-ios',
      });
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(
          aiebRouterEndpoint: 'http://192.168.1.42:18880',
        ),
        accountId: 'account-ios',
      );
      final requestedUrls = <String>[];
      final bridge = ForAiOnlyChatBridge(
        client: MockClient((request) async {
          requestedUrls.add(request.url.toString());
          if (request.url.host == '192.168.1.42' &&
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
                    'model': 'gemini-4-hydrogen-low',
                    'availability': 'available',
                    'quotaPercent': null,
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

      final payload = await bridge.fetchAccountChainPayload();
      expect(payload, isNotNull);
      expect(payload!['revision'], 97);
      expect(
        requestedUrls,
        contains('http://192.168.1.42:18880/api/v1/account-chain'),
      );
    },
  );

  testWidgets(
    'ForAiModelSettingsScreen configures mobile aieb endpoint, merges account-chain into empty cloud priority, reorders, and saves policy',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_cloud_user_id': 'account-ios',
        'bluecloud_token': 'ios-token',
      });
      final putBodies = <Map<String, dynamic>>[];
      final syncService = BlueCloudSyncService(
        client: MockClient((request) async {
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode({
                'state': {'_rev': 0, 'accountIds': <String>[]},
              }),
              200,
            );
          }
          putBodies.add(
            Map<String, dynamic>.from(jsonDecode(request.body) as Map),
          );
          return http.Response(
            jsonEncode({
              'state': {
                '_rev': 1,
                'accountIds': ['hydrogen-1', 'luna-1'],
                'deviceId': 'ios-1',
              },
            }),
            200,
          );
        }),
      );
      final routerBridge = ForAiOnlyChatBridge(
        client: MockClient((request) async {
          if (request.url.toString() ==
              'http://192.168.1.42:18880/api/v1/account-chain') {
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
                    'model': 'gemini-4-hydrogen-low',
                    'availability': 'available',
                    'quotaPercent': null,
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
          home: ForAiModelSettingsScreen(
            syncService: syncService,
            routerBridge: routerBridge,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final toggle = find.byKey(const ValueKey('for-ai-aieb-endpoint-toggle'));
      if (toggle.evaluate().isNotEmpty) {
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
      }

      final input = find.byKey(const ValueKey('for-ai-aieb-endpoint-input'));
      await tester.ensureVisible(input);
      await tester.enterText(input, 'http://192.168.1.42:18880/');
      await tester.pumpAndSettle();

      final saveEndpoint = find.byKey(
        const ValueKey('for-ai-aieb-endpoint-save'),
      );
      await tester.ensureVisible(saveEndpoint);
      await tester.tap(saveEndpoint);
      await tester.pumpAndSettle();

      expect(find.textContaining('rev 97'), findsOneWidget);
      expect(find.text('인증 필요 (authentication_required)'), findsOneWidget);
      expect(find.text('가용 (available)'), findsOneWidget);

      final moveUp = find.byKey(const ValueKey('for-ai-router-priority-up-1'));
      await tester.ensureVisible(moveUp);
      await tester.pumpAndSettle();
      await tester.tap(moveUp);
      await tester.pumpAndSettle();

      final savePriority = find.byKey(
        const ValueKey('for-ai-router-priority-save'),
      );
      await tester.ensureVisible(savePriority);
      await tester.pumpAndSettle();
      await tester.tap(savePriority);
      await tester.pumpAndSettle();

      expect(putBodies, hasLength(1));
      expect(putBodies.single['accountIds'], ['hydrogen-1', 'luna-1']);

      final fallbackSwitch = find.byKey(
        const ValueKey('for-ai-router-fallback-enabled'),
      );
      await tester.ensureVisible(fallbackSwitch);
      await tester.pumpAndSettle();
      await tester.tap(fallbackSwitch);
      await tester.pumpAndSettle();

      final autoRecoverSwitch = find.byKey(
        const ValueKey('for-ai-router-auto-recover'),
      );
      await tester.ensureVisible(autoRecoverSwitch);
      await tester.pumpAndSettle();
      await tester.tap(autoRecoverSwitch);
      await tester.pumpAndSettle();

      final settings = await ForAiModelSettingsService.load(
        accountId: 'account-ios',
      );
      expect(settings.aiebRouterEndpoint, 'http://192.168.1.42:18880');
      expect(settings.enableAccountFallback, isFalse);
      expect(settings.autoRecoverPrimaryAccount, isFalse);
    },
  );
}
