import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/memo_safety_net.dart';
import 'package:memo_squares/services/memo_data_guardian.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MemoSafetyNet.writeTextAtomically', () {
    test('serializes concurrent writes without losing final content', () async {
      final dir = await Directory.systemTemp.createTemp('memo_safety_net_test_');
      final file = File('${dir.path}/autosave.json');
      const payloadA =
          '{"memos":[{"id":"a","name":"A","tabs":[],"selectedTabIndex":0,"updatedAtIso":"2026-01-01T00:00:00.000Z"}]}';
      const payloadB =
          '{"memos":[{"id":"b","name":"B","tabs":[],"selectedTabIndex":0,"updatedAtIso":"2026-01-01T00:00:00.000Z"}]}';

      await Future.wait(<Future<void>>[
        MemoSafetyNet.writeTextAtomically(file, payloadA),
        MemoSafetyNet.writeTextAtomically(file, payloadB),
        MemoSafetyNet.writeTextAtomically(file, payloadA),
      ]);

      expect(file.existsSync(), isTrue);
      final text = await file.readAsString();
      expect(text == payloadA || text == payloadB, isTrue);
      await dir.delete(recursive: true);
    });
  });

  group('MemoSafetyNet empty overwrite guard', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('memo_guard_test_');
      MemoSafetyNet.debugMemoDataRoot = tempRoot;
      MemoDataGuardian.debugMemoDataRoot = tempRoot;
    });

    tearDown(() async {
      MemoSafetyNet.debugMemoDataRoot = null;
      MemoDataGuardian.debugMemoDataRoot = null;
      if (tempRoot.existsSync()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('blocks empty payload when autosave has memos', () async {
      const nonempty =
          '{"version":2,"memos":[{"id":"keep","name":"Keep","tabs":[],"selectedTabIndex":0,"updatedAtIso":"2026-01-01T00:00:00.000Z"}],"trash":[]}';
      const empty = '{"version":2,"memos":[],"trash":[]}';

      await MemoSafetyNet.writeAutosaveAndRotateSnapshots(
        nonempty,
        allowEmptyOverwrite: true,
      );

      final autosave = File(
        '${tempRoot.path}/${MemoSafetyNet.dataFolderName}/autosave_latest.json',
      );
      expect(autosave.existsSync(), isTrue);
      expect(await autosave.readAsString(), nonempty);

      await MemoSafetyNet.writeAutosaveAndRotateSnapshots(
        empty,
        allowEmptyOverwrite: false,
      );

      expect(await autosave.readAsString(), nonempty);
      expect(MemoDataGuardian.memoCountInPayload(await autosave.readAsString()), 1);

      final audit = File(
        '${tempRoot.path}/${MemoSafetyNet.dataFolderName}/${MemoDataGuardian.logFileName}',
      );
      expect(audit.existsSync(), isTrue);
      expect(await audit.readAsString(), contains('snapshot_blocked'));
    });
  });
}
