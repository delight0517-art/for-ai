import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/bug_report.dart';

void main() {
  test(
    'next launch restores full error; receipt ends pending without deleting original',
    () async {
      final root = await Directory.systemTemp.createTemp('for-ai-bug-report-');
      try {
        final report = List.filled(25000, 'error ').join();
        await BugReportStore(root).save('crash-1', report);
        final restored = await BugReportStore(root).latest();
        expect(restored!['report'], report);
        await BugReportStore(root).save('crash-2', 'second');
        await BugReportStore(root).queueForDelivery('crash-1');
        expect((await BugReportStore(root).latest())!['id'], 'crash-2');
        expect(await File('${root.path}/crash-1.json.queued').exists(), isTrue);
        await BugReportStore(root).acknowledge('crash-1');
        expect((await BugReportStore(root).latest())!['id'], 'crash-2');
        expect(await File('${root.path}/crash-1.json.sent').exists(), isTrue);
        expect(
          await File('${root.path}/crash-1.json.queued').exists(),
          isFalse,
        );
        expect(
          BugReport.redact('sk-secret Bearer private'),
          isNot(contains('private')),
        );
        final qrUrl = BugReport.redact(
          'GoException: no routes for location: '
          'https://auth.kakao.com/qr_login/confirm?token=qr-secret&state=keep',
        );
        expect(qrUrl, contains('token=[redacted]'));
        expect(qrUrl, contains('state=keep'));
        expect(qrUrl, isNot(contains('qr-secret')));
      } finally {
        await root.delete(recursive: true);
      }
    },
  );
}
