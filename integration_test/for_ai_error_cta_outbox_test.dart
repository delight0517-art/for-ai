import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:integration_test/integration_test.dart';
import 'package:memo_squares/main.dart';
import 'package:memo_squares/services/bug_report.dart';
import 'package:memo_squares/ui/for_ai_request_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'pressing error CTA saves redacted diagnosis to local outbox and stays on current screen',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'ios-cta-test-token',
        'bluecloud_cloud_user_id': 'ios-cta-test-account',
      });
      BugReport.pendingId =
          'ios-cta-test-${DateTime.now().microsecondsSinceEpoch}';
      BugReport.latest.value =
          'simulated iOS error sk-secretkey123 Bearer secretbearertoken '
          'https://example.com/cb?token=secreturltoken';

      await http.runWithClient(() async {
        await tester.pumpWidget(const MemoSquaresRoot());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 800));

        expect(find.text('For AI'), findsOneWidget);
        expect(find.text('오류 바로 보내기'), findsOneWidget);

        await tester.tap(find.text('오류 바로 보내기'));
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 400)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.text('For AI'), findsOneWidget);
        expect(find.byType(ForAiRequestScreen), findsNothing);
        expect(BugReport.latest.value, isNull);
        expect(find.text('오류 바로 보내기'), findsNothing);

        final prefs = await SharedPreferences.getInstance();
        final rawOutbox = prefs.getString(
          'for_ai_feedback_outbox_v1_ios-cta-test-account',
        );
        expect(rawOutbox, isNotNull);
        final outbox = jsonDecode(rawOutbox!) as List;
        expect(outbox, hasLength(1));

        final msg = outbox.single['message'] as String;
        expect(msg, contains('[redacted-key]'));
        expect(msg, contains('Bearer [redacted]'));
        expect(msg, contains('token=[redacted]'));
        expect(msg, isNot(contains('sk-secretkey123')));
        expect(msg, isNot(contains('secretbearertoken')));
        expect(msg, isNot(contains('secreturltoken')));

        cancelForAiFeedbackRetryTimer();
        BugReport.latest.value = null;
        BugReport.pendingId = null;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 100));
      }, () => MockClient((_) async => http.Response('{}', 503)));
    },
  );
}
