import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/memo_trash_store.dart';
import 'package:memo_squares/data/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('trash entries keep memos recoverable for 30 days', () async {
    final deletedAt = DateTime(2026, 5, 9, 12);
    final memo = MemoSquare.newMemo(index: 1);

    await MemoTrashStore.add(memo, now: deletedAt);
    final entries = await MemoTrashStore.load();

    expect(entries, hasLength(1));
    expect(entries.single.memo.id, memo.id);
    expect(entries.single.deletedAt, deletedAt);
    expect(entries.single.expiresAt, deletedAt.add(MemoTrashStore.retention));
    expect(
      entries.single.remainingDays(now: deletedAt),
      MemoTrashStore.retentionDays,
    );
  });

  test('purgeExpired permanently removes only expired trash entries', () async {
    final base = DateTime(2026, 5, 9, 12);
    final oldMemo = MemoSquare.newMemo(index: 1);
    final freshMemo = MemoSquare.newMemo(index: 2);

    await MemoTrashStore.add(
      oldMemo,
      now: base.subtract(const Duration(days: 31)),
    );
    await MemoTrashStore.add(
      freshMemo,
      now: base.subtract(const Duration(days: 2)),
    );

    final removed = await MemoTrashStore.purgeExpired(now: base);
    final remaining = await MemoTrashStore.load();

    expect(removed, 1);
    expect(remaining, hasLength(1));
    expect(remaining.single.memo.id, freshMemo.id);
  });
}
