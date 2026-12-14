import 'dart:convert';

import 'package:memo_squares/services/for_ai_risesync_history_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
  });

  test(
    'loads recent logs only after server confirms developer identity',
    () async {
      final paths = <String>[];
      final service = ForAiRiseSyncHistoryService(
        client: MockClient((request) async {
          paths.add(request.url.path);
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode({
                'user': {'username': 'delight0517'},
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'ok': true,
              'logs': [
                {'id': 'log-1', 'decisionKind': 'sleep'},
              ],
            }),
            200,
          );
        }),
      );

      final logs = await service.loadMine();

      expect(logs.single['id'], 'log-1');
      expect(paths, ['/api/auth/me', '/api/risesync/debug/decision-logs']);
    },
  );

  test('does not request RiseSync logs for another account', () async {
    final paths = <String>[];
    final service = ForAiRiseSyncHistoryService(
      client: MockClient((request) async {
        paths.add(request.url.path);
        return http.Response(
          jsonEncode({
            'user': {'username': 'someone-else'},
          }),
          200,
        );
      }),
    );

    await expectLater(
      service.loadMine(),
      throwsA(isA<ForAiRiseSyncHistoryException>()),
    );
    expect(paths, ['/api/auth/me']);
  });

  test(
    'writes a remote alarm command with revision and keeps other state',
    () async {
      final methods = <String>[];
      Map<String, dynamic>? written;
      final service = ForAiRiseSyncHistoryService(
        client: MockClient((request) async {
          methods.add(request.method);
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode({
                'user': {'username': 'delight0517'},
              }),
              200,
            );
          }
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode({
                'state': {
                  '_rev': 7,
                  'unrelated': {'keep': true},
                },
              }),
              200,
            );
          }
          written = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(jsonEncode({'ok': true, 'rev': 8}), 200);
        }),
      );

      await service.requestNapAlarmEnabled(false);

      expect(methods, ['GET', 'GET', 'PUT']);
      expect(written?['_rev'], 7);
      expect(written?['unrelated'], {'keep': true});
      expect(written?['riseSyncNapAlarmCommand']['enabled'], false);
      expect(written?['riseSyncNapAlarmCommand']['expiresAt'], isNotNull);
    },
  );

  test('retries a stale state write with the latest revision', () async {
    var reads = 0;
    var writes = 0;
    final service = ForAiRiseSyncHistoryService(
      client: MockClient((request) async {
        if (request.url.path == '/api/auth/me') {
          return http.Response(
            jsonEncode({
              'user': {'username': 'delight0517'},
            }),
            200,
          );
        }
        if (request.method == 'GET') {
          reads++;
          return http.Response(
            jsonEncode({
              'state': {'_rev': reads},
            }),
            200,
          );
        }
        writes++;
        if (writes == 1) return http.Response('{}', 409);
        final state = jsonDecode(request.body) as Map<String, dynamic>;
        expect(state['_rev'], 2);
        return http.Response(jsonEncode({'ok': true, 'rev': 3}), 200);
      }),
    );

    await service.requestNapAlarmEnabled(true);

    expect(reads, 2);
    expect(writes, 2);
  });
}
