import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/memo_backup_code.dart';
import 'package:memo_squares/data/models.dart';

void main() {
  test('backup code round trips through base64 json', () {
    final memo = MemoSquare.newMemo(index: 1);
    final pack = MemoBackupPack(
      schema: MemoBackupPack.currentSchema,
      updatedAt: DateTime(2026, 5, 9).toUtc().toIso8601String(),
      memos: <MemoSquare>[memo],
      trash: const [],
      settings: MemoUiSettings.defaults(),
      windowStates: const <String, MemoWindowState>{},
      windowOrder: <String>[memo.id],
      appVersion: '1.2.0',
      appBuild: '104',
    );

    final code = MemoBackupCode.encode(pack);
    final decoded = MemoBackupCode.decode(
      '${code.substring(0, 12)}\n ${code.substring(12)}',
    );

    expect(decoded.schema, MemoBackupPack.currentSchema);
    expect(decoded.memos.single.id, memo.id);
    expect(decoded.windowOrder, <String>[memo.id]);
    expect(decoded.appVersion, '1.2.0');
  });

  test('backup code detects corrupted payload checksum', () {
    final memo = MemoSquare.newMemo(index: 1);
    final pack = MemoBackupPack(
      schema: MemoBackupPack.currentSchema,
      updatedAt: DateTime(2026, 5, 9).toUtc().toIso8601String(),
      memos: <MemoSquare>[memo],
      trash: const [],
      settings: MemoUiSettings.defaults(),
      windowStates: const <String, MemoWindowState>{},
      windowOrder: <String>[memo.id],
    );

    final code = MemoBackupCode.encode(pack);
    final corrupted = '${code.substring(0, code.length - 2)}AA';

    expect(() => MemoBackupCode.decode(corrupted), throwsA(isA<Object>()));
  });
}
