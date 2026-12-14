import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:memo_squares/services/blue_cloud_sync_service.dart';

// Verifies For AI account-scoped router priority sync and revision CAS behavior.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'bluecloud_token': 'test-token',
      'bluecloud_cloud_user_id': 'account-a',
    });
  });

  test('reads account-scoped priority with the For AI auth scope', () async {
    final requests = <http.Request>[];
    final service = BlueCloudSyncService(
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode({
            'state': {
              '_rev': 4,
              'accountIds': ['luna-primary', 'fallback'],
              'deviceId': 'mac-a',
              'updatedAt': '2026-12-04T00:00:00Z',
            },
          }),
          200,
        );
      }),
    );

    final current = await service.readRouterPriority();
    expect(current.accountId, 'account-a');
    expect(current.accountIds, ['luna-primary', 'fallback']);
    expect(current.revision, 4);
    expect(current.isCloudCurrent, isTrue);
    expect(requests, hasLength(1));
    expect(requests.single.method, 'GET');
    expect(
      requests.single.url.path,
      endsWith('/api/cloud-state/for_ai_router_priority_v1'),
    );
    expect(requests.single.headers['x-cloud-app'], 'for-ai');
    expect(requests.single.headers['authorization'], 'Bearer test-token');
  });

  test(
    'writes account priority with revision CAS and caches the readback',
    () async {
      final requests = <http.Request>[];
      final service = BlueCloudSyncService(
        client: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'state': {
                '_rev': 7,
                'accountIds': ['fallback', 'luna-primary'],
                'deviceId': 'mac-test',
                'updatedAt': '2026-12-04T00:00:00Z',
              },
              'currentRev': 7,
            }),
            200,
          );
        }),
      );

      final saved = await service.writeRouterPriority(
        accountIds: [' fallback ', 'luna-primary'],
        expectedRevision: 6,
        deviceId: 'mac-test',
      );
      expect(saved.accountId, 'account-a');
      expect(saved.accountIds, ['fallback', 'luna-primary']);
      expect(saved.revision, 7);
      expect(saved.isCloudCurrent, isTrue);
      expect(requests, hasLength(1));
      expect(requests.single.method, 'PUT');
      expect(
        requests.single.url.path,
        endsWith('/api/cloud-state/for_ai_router_priority_v1'),
      );
      expect(requests.single.headers['x-cloud-app'], 'for-ai');
      expect(requests.single.headers['authorization'], 'Bearer test-token');
      expect(jsonDecode(requests.single.body), {
        '_rev': 6,
        'accountIds': ['fallback', 'luna-primary'],
        'deviceId': 'mac-test',
      });

      final cached = await service.readRouterPriority();
      expect(cached.accountIds, ['fallback', 'luna-primary']);
      expect(cached.revision, 7);
      expect(cached.isCloudCurrent, isTrue);
      expect(requests, hasLength(2));
      expect(requests.last.method, 'GET');
    },
  );

  test(
    'stores latest conflict revision and preserves it in account cache',
    () async {
      final requests = <http.Request>[];
      final service = BlueCloudSyncService(
        client: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'error': 'revision_conflict',
              'state': {
                '_rev': 9,
                'accountIds': ['newer-order'],
                'deviceId': 'other-device',
                'updatedAt': '2026-12-04T00:00:00Z',
              },
            }),
            409,
          );
        }),
      );
      await expectLater(
        service.writeRouterPriority(
          accountIds: ['stale-order'],
          expectedRevision: 8,
          deviceId: 'mac-test',
        ),
        throwsA(
          isA<ForAiRouterPriorityConflict>().having(
            (error) => error.latest.revision,
            'latest revision',
            9,
          ),
        ),
      );
      final preferences = await SharedPreferences.getInstance();
      final cached =
          jsonDecode(
                preferences.getString(
                  BlueCloudSyncService.routerPriorityCacheKey('account-a'),
                )!,
              )
              as Map<String, dynamic>;
      expect(cached['_rev'], 9);
      expect(cached['accountIds'], ['newer-order']);
      expect(requests.single.method, 'PUT');
    },
  );

  test(
    'parses account-chain status entries with null quota and derives ids when omitted',
    () {
      final snapshot = ForAiRouterPrioritySnapshot.fromJson(
        <String, dynamic>{
          '_rev': 10,
          'thresholdPercent': 10,
          'accounts': [
            {
              'id': 'luna-1',
              'model': 'gpt-6-luna',
              'availability': 'authentication_required',
              'quotaPercent': null,
              'enabled': true,
            },
            {
              'id': 'hydrogen-1',
              'model': 'gemini-4-hydrogen',
              'availability': 'available',
              'quotaPercent': null,
              'enabled': true,
            },
          ],
        },
        accountId: 'account-a',
        isCloudCurrent: true,
      );

      expect(snapshot.accountIds, ['luna-1', 'hydrogen-1']);
      expect(snapshot.thresholdPercent, 10);
      expect(snapshot.accounts, hasLength(2));
      expect(snapshot.accounts[0].availability, 'authentication_required');
      expect(snapshot.accounts[0].remainingPercent, isNull);
      expect(snapshot.accounts[0].isEligible, isFalse);
      expect(snapshot.accounts[1].availability, 'available');
      expect(snapshot.accounts[1].remainingPercent, isNull);
      expect(snapshot.accounts[1].isEligible, isTrue);
    },
  );
}
