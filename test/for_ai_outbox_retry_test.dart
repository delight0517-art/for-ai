import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/data/for_ai_account_storage.dart';
import 'package:memo_squares/ui/for_ai_request_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(cancelForAiFeedbackRetryTimer);

  test(
    'keeps account feedback offline and removes it only after HTTP 200',
    () async {
      const accountId = 'account-a';
      const submissionId = 'submission-123';
      final outboxKey = forAiAccountStorageKey(
        'for_ai_feedback_outbox_v1',
        accountId,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
        outboxKey: jsonEncode(<Map<String, Object>>[
          <String, Object>{
            'appId': 'for_ai',
            'message': 'Keep this request until the service accepts it',
            'clientSubmissionId': submissionId,
            'requiresAuth': true,
          },
        ]),
      });
      final prefs = await SharedPreferences.getInstance();
      final attemptedBodies = <String>[];

      await http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((request) async {
          attemptedBodies.add(request.body);
          throw const SocketException('offline');
        }),
      );
      expect(
        jsonDecode(prefs.getString(outboxKey)!).single['clientSubmissionId'],
        submissionId,
      );

      await http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((request) async {
          attemptedBodies.add(request.body);
          return http.Response('{}', 503);
        }),
      );
      expect(
        jsonDecode(prefs.getString(outboxKey)!).single['clientSubmissionId'],
        submissionId,
      );

      await http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((request) async {
          final headers = <String, String>{
            for (final entry in request.headers.entries)
              entry.key.toLowerCase(): entry.value,
          };
          expect(request.url.path, '/api/feedback/submit');
          expect(headers['authorization'], 'Bearer test-token');
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['clientSubmissionId'], submissionId);
          expect(body.containsKey('requiresAuth'), isFalse);
          attemptedBodies.add(request.body);
          return http.Response('{"ok":true,"id":"receipt-123"}', 200);
        }),
      );

      expect(attemptedBodies, hasLength(3));
      expect(jsonDecode(prefs.getString(outboxKey)!), isEmpty);
    },
  );
  test(
    'countdown blocks network; malformed receipt keeps report; concurrent new report survives ack',
    () async {
      final key = forAiAccountStorageKey('for_ai_feedback_outbox_v1', 'a');
      final ready = DateTime.now()
          .add(const Duration(seconds: 7))
          .toUtc()
          .toIso8601String();
      SharedPreferences.setMockInitialValues({
        'bluecloud_token': 'test',
        'bluecloud_cloud_user_id': 'a',
        key: jsonEncode([
          {'clientSubmissionId': 'one', 'notBefore': ready, 'message': 'error'},
        ]),
      });
      final prefs = await SharedPreferences.getInstance();
      var calls = 0;
      await http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((_) async {
          calls++;
          return http.Response('{}', 200);
        }),
      );
      expect(calls, 0);
      await prefs.setString(
        key,
        jsonEncode([
          {'clientSubmissionId': 'one', 'message': 'error'},
        ]),
      );
      await http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((_) async => http.Response('{}', 200)),
      );
      expect(jsonDecode(prefs.getString(key)!), hasLength(1));
      await http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((_) async {
          await prefs.setString(
            key,
            jsonEncode([
              {'clientSubmissionId': 'one'},
              {'clientSubmissionId': 'two', 'notBefore': ready},
            ]),
          );
          return http.Response('{"ok":true,"id":"receipt"}', 200);
        }),
      );
      expect(
        jsonDecode(prefs.getString(key)!).single['clientSubmissionId'],
        'two',
      );
    },
  );

  test(
    'times out a slow server response after three seconds and retries the saved id',
    () async {
      const accountId = 'account-delay';
      final outboxKey = forAiAccountStorageKey(
        'for_ai_feedback_outbox_v1',
        accountId,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'token-delay',
        'bluecloud_cloud_user_id': accountId,
        outboxKey: jsonEncode(<Map<String, Object>>[
          <String, Object>{
            'appId': 'for_ai',
            'message': 'Delayed send message test',
            'clientSubmissionId': 'sub-delay-1',
            'requiresAuth': true,
          },
        ]),
      });
      final prefs = await SharedPreferences.getInstance();
      var attempts = 0;
      final lateResponse = Completer<http.Response>();
      final firstRequestStarted = Completer<void>();
      final submittedIds = <String>[];

      final firstAttempt = http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((request) async {
          attempts++;
          submittedIds.add(
            (jsonDecode(request.body)
                    as Map<String, dynamic>)['clientSubmissionId']
                as String,
          );
          if (attempts == 1) {
            firstRequestStarted.complete();
            return lateResponse.future;
          }
          return http.Response('{"ok":true,"id":"ack-delay-1"}', 200);
        }),
      );
      await firstRequestStarted.future;
      await firstAttempt;
      expect(jsonDecode(prefs.getString(outboxKey)!), hasLength(1));
      lateResponse.complete(
        http.Response('{"ok":true,"id":"late-ack-delay-1"}', 200),
      );

      await http.runWithClient(
        retryForAiFeedbackOutbox,
        () => MockClient((request) async {
          attempts++;
          submittedIds.add(
            (jsonDecode(request.body)
                    as Map<String, dynamic>)['clientSubmissionId']
                as String,
          );
          return http.Response('{"ok":true,"id":"ack-delay-1"}', 200);
        }),
      );
      expect(attempts, 2);
      expect(submittedIds, ['sub-delay-1', 'sub-delay-1']);
      expect(jsonDecode(prefs.getString(outboxKey)!), isEmpty);
    },
  );

  test('duplicate prevention by clientSubmissionId idempotency', () async {
    const accountId = 'account-dup';
    const subId = 'idempotent-sub-999';
    final outboxKey = forAiAccountStorageKey(
      'for_ai_feedback_outbox_v1',
      accountId,
    );
    final row = <String, Object>{
      'appId': 'for_ai',
      'message': 'Idempotent report',
      'clientSubmissionId': subId,
      'requiresAuth': true,
    };
    SharedPreferences.setMockInitialValues(<String, Object>{
      'bluecloud_token': 'token-dup',
      'bluecloud_cloud_user_id': accountId,
      outboxKey: jsonEncode(<Map<String, Object>>[row, row]),
    });
    final prefs = await SharedPreferences.getInstance();
    final receivedSubmissionIds = <String>[];

    await http.runWithClient(
      retryForAiFeedbackOutbox,
      () => MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        receivedSubmissionIds.add(body['clientSubmissionId'] as String);
        return http.Response('{"ok":true,"id":"ack-999"}', 200);
      }),
    );

    expect(receivedSubmissionIds, contains(subId));
    expect(jsonDecode(prefs.getString(outboxKey)!), isEmpty);
  });
}
