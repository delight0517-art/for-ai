import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/for_ai_idle_note_dispatcher.dart';

void main() {
  final start = DateTime.utc(2026, 12, 3, 10);
  late ForAiIdleNoteDispatcher dispatcher;

  ForAiNote note({
    String body = '- [ ] Fix the feedback route',
    int revision = 1,
  }) => ForAiNote(
    id: 'note-1',
    title: 'For AI task',
    body: body,
    createdAt: start,
    updatedAt: start.add(Duration(seconds: revision)),
  );

  setUp(() => dispatcher = ForAiIdleNoteDispatcher());

  test('existing notes are baselined and are not auto-submitted on launch', () {
    dispatcher.seed([note()], start);

    expect(
      dispatcher.scan([note()], start.add(const Duration(hours: 1))),
      isEmpty,
    );
  });

  test(
    'new checklist revision waits for idle grace and deduplicates success',
    () {
      final original = note();
      dispatcher.seed([original], start);
      final changed = note(
        body: '- [ ] Fix route\n- [ ] Add regression test',
        revision: 2,
      );
      final observedAt = start.add(const Duration(seconds: 5));

      expect(dispatcher.scan([changed], observedAt), isEmpty);
      expect(
        dispatcher.scan([changed], observedAt.add(const Duration(seconds: 24))),
        isEmpty,
      );
      final ready = dispatcher.scan([
        changed,
      ], observedAt.add(const Duration(seconds: 25)));
      expect(ready, hasLength(1));
      expect(ready.single.note.body, changed.body);

      dispatcher.markDelivered(ready.single);
      expect(
        dispatcher.scan([changed], observedAt.add(const Duration(minutes: 2))),
        isEmpty,
      );
    },
  );

  test('notes without unfinished checklist work are ignored', () {
    final original = note(body: 'Saved notes, no task');
    dispatcher.seed([original], start);
    final changed = note(body: 'Saved notes, still no task', revision: 2);

    dispatcher.scan([changed], start.add(const Duration(seconds: 1)));
    expect(
      dispatcher.scan([changed], start.add(const Duration(minutes: 1))),
      isEmpty,
    );
  });

  test(
    'multiple updated notes can be submitted simultaneously and tracked independently',
    () {
      final note1 = note(body: '- [ ] First note task', revision: 1);
      final note2 = ForAiNote(
        id: 'note-2',
        title: 'Second For AI task',
        body: '- [ ] Second note task',
        createdAt: start,
        updatedAt: start.add(const Duration(seconds: 1)),
      );
      dispatcher.seed([note1, note2], start);

      final changed1 = note(body: '- [ ] First note updated', revision: 2);
      final changed2 = ForAiNote(
        id: 'note-2',
        title: 'Second For AI task',
        body: '- [ ] Second note updated',
        createdAt: start,
        updatedAt: start.add(const Duration(seconds: 2)),
      );
      final observedAt = start.add(const Duration(seconds: 5));

      expect(dispatcher.scan([changed1, changed2], observedAt), isEmpty);
      final ready = dispatcher.scan(
        [changed1, changed2],
        observedAt.add(const Duration(seconds: 25)),
      );
      expect(ready, hasLength(2));
      expect(ready.map((c) => c.note.id), containsAll(['note-1', 'note-2']));

      dispatcher.markDelivered(ready.first);
      expect(dispatcher.isCurrent(ready.last, [changed1, changed2]), isTrue);
      expect(
        dispatcher.scan(
          [changed1, changed2],
          observedAt.add(const Duration(seconds: 60)),
        ),
        isEmpty,
      );
    },
  );

  test('changed note cancels a stale candidate and failed sends can retry', () {
    final original = note();
    dispatcher.seed([original], start);
    final changed = note(revision: 2);
    final observedAt = start.add(const Duration(seconds: 1));
    dispatcher.scan([changed], observedAt);
    final ready = dispatcher.scan([
      changed,
    ], observedAt.add(const Duration(seconds: 25))).single;
    final newer = note(body: '- [ ] Newer task revision', revision: 3);
    expect(dispatcher.isCurrent(ready, [newer]), isFalse);

    dispatcher.scan([newer], observedAt.add(const Duration(seconds: 26)));
    final newerObservedAt = observedAt.add(const Duration(seconds: 26));
    expect(
      dispatcher.scan([
        newer,
      ], newerObservedAt.add(const Duration(seconds: 25))),
      hasLength(1),
    );
    expect(
      dispatcher.scan([
        newer,
      ], newerObservedAt.add(const Duration(seconds: 60))),
      isEmpty,
    );
    expect(
      dispatcher.scan([
        newer,
      ], newerObservedAt.add(const Duration(seconds: 85))),
      hasLength(1),
    );
  });

  test('checkbox-wrapped Auto FOR AI footer alone does not trigger idle dispatch', () {
    final original = note(body: '- [x] Done item');
    dispatcher.seed([original], start);
    final changed = note(
      body:
          '- [x] Done item\n- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───\n상태: 완료\n─────────────────────────────',
      revision: 2,
    );

    dispatcher.scan([changed], start.add(const Duration(seconds: 1)));
    expect(
      dispatcher.scan([changed], start.add(const Duration(minutes: 1))),
      isEmpty,
    );
  });

  test('divider-only checkbox line does not trigger idle dispatch', () {
    final original = note(body: '- [x] Done item');
    dispatcher.seed([original], start);
    final changed = note(
      body: '- [x] Done item\n- [ ] ─────────────────────────────\n- [ ] ---',
      revision: 2,
    );

    dispatcher.scan([changed], start.add(const Duration(seconds: 1)));
    expect(
      dispatcher.scan([changed], start.add(const Duration(minutes: 1))),
      isEmpty,
    );
  });

  test('checkbox-wrapped Auto FOR AI metadata lines do not trigger idle dispatch', () {
    final original = note(body: '- [x] Done item');
    dispatcher.seed([original], start);
    final changed = note(
      body:
          '- [x] Done item\n- [ ] 비고: OnlyChat 자동 실행 중 (run:f6621d3d)\n- [ ] 모델/실행: gpt-5.4\n- [ ] 마지막 업데이트: 2026-12-14\n- [ ] 처리 시각: 14:00',
      revision: 2,
    );

    dispatcher.scan([changed], start.add(const Duration(seconds: 1)));
    expect(
      dispatcher.scan([changed], start.add(const Duration(minutes: 1))),
      isEmpty,
    );
  });
}
