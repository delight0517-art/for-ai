import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/for_ai_cloud_draft_images.dart';

void main() {
  test('restores every validated cloud image into local files', () async {
    await _withTemporaryDirectory((root) async {
      final attachments = Directory('${root.path}/support/attachments');
      final restored = await restoreForAiCloudDraftImages(<Object>[
        <String, String>{
          'mimeType': 'image/png',
          'dataUri': 'data:image/png;base64,${base64Encode(<int>[1, 2, 3])}',
        },
        <String, String>{
          'dataUri': 'data:image/jpeg;base64,${base64Encode(<int>[4, 5])}',
        },
      ], () async => attachments);

      expect(restored, hasLength(2));
      expect(restored[0].mimeType, 'image/png');
      expect(restored[1].mimeType, 'image/jpeg');
      expect(await File(restored[0].path).readAsBytes(), <int>[1, 2, 3]);
      expect(await File(restored[1].path).readAsBytes(), <int>[4, 5]);
      expect(await attachments.exists(), isTrue);
    });
  });

  test(
    'rejects a malformed later image before creating restore files',
    () async {
      await _withTemporaryDirectory((root) async {
        final attachments = Directory('${root.path}/support/attachments');
        await expectLater(
          restoreForAiCloudDraftImages(<Object>[
            <String, String>{
              'mimeType': 'image/png',
              'dataUri':
                  'data:image/png;base64,${base64Encode(<int>[1, 2, 3])}',
            },
            <String, String>{
              'mimeType': 'image/png',
              'dataUri': 'data:image/png;base64,not-base64!',
            },
          ], () async => attachments),
          throwsFormatException,
        );
        expect(await attachments.exists(), isFalse);
      });
    },
  );

  test('rejects unsupported types and batches over five images', () async {
    await _withTemporaryDirectory((root) async {
      final attachments = Directory('${root.path}/attachments');
      await expectLater(
        restoreForAiCloudDraftImages(<Object>[
          <String, String>{
            'mimeType': 'text/html',
            'dataUri': 'data:text/html;base64,${base64Encode(<int>[1])}',
          },
        ], () async => attachments),
        throwsFormatException,
      );
      await expectLater(
        restoreForAiCloudDraftImages(
          List<Object>.filled(6, <String, String>{}),
          () async => attachments,
        ),
        throwsFormatException,
      );
      expect(await attachments.exists(), isFalse);
    });
  });

  test(
    'text-only restore does not resolve the platform attachment directory',
    () async {
      var directoryResolved = false;
      final restored = await restoreForAiCloudDraftImages(
        const <Object>[],
        () async {
          directoryResolved = true;
          throw StateError('text-only restore must not need a platform path');
        },
      );

      expect(restored, isEmpty);
      expect(directoryResolved, isFalse);
    },
  );
}

Future<void> _withTemporaryDirectory(
  Future<void> Function(Directory directory) body,
) async {
  final directory = await Directory.systemTemp.createTemp(
    'for-ai-cloud-image-test-',
  );
  try {
    await body(directory);
  } finally {
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}
