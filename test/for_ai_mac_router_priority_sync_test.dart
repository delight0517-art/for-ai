import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';
import 'package:memo_squares/ui/for_ai_mac_notes_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() async {
    final tempDir = await Directory.systemTemp.createTemp(
      'for_ai_mac_priority_test_',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
          return tempDir.path;
        });
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null);
  });

  testWidgets(
    'ForAiMacNotesScreen syncs account-scoped router priority on startup sync and isolates cache per account',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'mac-token-a',
        'bluecloud_username': 'delight0517',
        'bluecloud_cloud_user_id': 'account-mac-a',
      });

      final requests = <http.Request>[];
      final service = BlueCloudSyncService(
        client: MockClient((request) async {
          requests.add(request);
          if (request.url.path.endsWith('/api/auth/me')) {
            return http.Response(
              jsonEncode({
                'user': {
                  'username': 'delight0517',
                  'cloudUserId': 'account-mac-a',
                },
              }),
              200,
            );
          }
          if (request.url.path.endsWith(
            '/api/cloud-state/for_ai_router_priority_v1',
          )) {
            return http.Response(
              jsonEncode({
                'state': {
                  '_rev': 8,
                  'accountIds': ['luna-mac', 'hydrogen-mac'],
                  'deviceId': 'mac-device-a',
                  'updatedAt': '2026-12-07T09:00:00Z',
                },
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/api/user/notes-sync')) {
            return http.Response(
              jsonEncode({
                'notes': <dynamic>[],
                'deletedIds': <dynamic>[],
                'revision': 1,
                'syncedAt': '2026-12-07T09:00:00Z',
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );

      await tester.pumpWidget(
        MaterialApp(home: ForAiMacNotesScreen(syncService: service)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(
        requests.any(
          (r) =>
              r.method == 'GET' &&
              r.url.path.endsWith(
                '/api/cloud-state/for_ai_router_priority_v1',
              ) &&
              r.headers['x-cloud-app'] == 'for-ai' &&
              r.headers['authorization'] == 'Bearer mac-token-a',
        ),
        isTrue,
      );

      final cachedA = await BlueCloudSyncService.readCachedRouterPriority(
        accountId: 'account-mac-a',
      );
      expect(cachedA, isNotNull);
      expect(cachedA!.accountIds, ['luna-mac', 'hydrogen-mac']);
      expect(cachedA.revision, 8);

      // Account B must remain isolated and not see Account A's cached priority.
      final cachedB = await BlueCloudSyncService.readCachedRouterPriority(
        accountId: 'account-mac-b',
      );
      expect(cachedB, isNull);
    },
  );

  testWidgets(
    'ForAiMacNotesScreen opens ForAiModelSettingsScreen from settings and saves reordered priority with CAS',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'mac-token-a',
        'bluecloud_username': 'delight0517',
        'bluecloud_cloud_user_id': 'account-mac-a',
      });

      final putBodies = <Map<String, dynamic>>[];
      final service = BlueCloudSyncService(
        client: MockClient((request) async {
          if (request.url.path.endsWith('/api/auth/me')) {
            return http.Response(
              jsonEncode({
                'user': {
                  'username': 'delight0517',
                  'cloudUserId': 'account-mac-a',
                },
              }),
              200,
            );
          }
          if (request.url.path.endsWith(
            '/api/cloud-state/for_ai_router_priority_v1',
          )) {
            if (request.method == 'GET') {
              return http.Response(
                jsonEncode({
                  'state': {
                    '_rev': 5,
                    'accountIds': ['luna-mac', 'hydrogen-mac'],
                    'deviceId': 'mac-device-a',
                  },
                }),
                200,
              );
            }
            if (request.method == 'PUT') {
              final decoded = Map<String, dynamic>.from(
                jsonDecode(request.body) as Map,
              );
              putBodies.add(decoded);
              return http.Response(
                jsonEncode({
                  'state': {
                    '_rev': 6,
                    'accountIds': decoded['accountIds'],
                    'deviceId': decoded['deviceId'],
                  },
                }),
                200,
              );
            }
          }
          if (request.url.path.endsWith('/api/user/notes-sync')) {
            return http.Response(
              jsonEncode({
                'notes': <dynamic>[],
                'deletedIds': <dynamic>[],
                'revision': 1,
                'syncedAt': '2026-12-07T09:00:00Z',
              }),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );

      await tester.pumpWidget(
        MaterialApp(home: ForAiMacNotesScreen(syncService: service)),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.byTooltip('설정 (Cmd+,)'));
      await tester.pump(const Duration(milliseconds: 300));

      final openModelSettingsBtn = find.byKey(
        const ValueKey('for-ai-mac-open-model-settings'),
      );
      expect(openModelSettingsBtn, findsOneWidget);
      await tester.ensureVisible(openModelSettingsBtn);
      await tester.tap(openModelSettingsBtn);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.textContaining('luna-mac'), findsWidgets);
      expect(find.textContaining('hydrogen-mac'), findsWidgets);

      final downBtn = find.byKey(
        const ValueKey('for-ai-router-priority-down-0'),
      );
      await tester.ensureVisible(downBtn);
      await tester.tap(downBtn);
      await tester.pump(const Duration(milliseconds: 200));

      final saveBtn = find.byKey(const ValueKey('for-ai-router-priority-save'));
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pump(const Duration(milliseconds: 400));

      expect(putBodies, hasLength(1));
      expect(putBodies.single['_rev'], 5);
      expect(putBodies.single['accountIds'], ['hydrogen-mac', 'luna-mac']);
      expect(find.text('Cloud 최신본 · rev 6'), findsOneWidget);
    },
  );
}
