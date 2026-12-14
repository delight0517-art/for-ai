import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:memo_squares/ui/for_ai_mac_notes_screen.dart';
import 'package:memo_squares/ui/for_ai_voice_notes.dart';

void main() {
  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({
      'for_ai_multi_notes_v1': '[{"id":"ios-note-1","title":"아이폰 메모 테스트","body":"아이폰에서도 동일한 노트 컨셉!\\n- [ ] 테스트 완료하기","createdAt":"2026-11-20T12:00:00.000","updatedAt":"2026-11-20T12:00:00.000","imagePaths":[]}]',
    });
  });

  testWidgets('renders iPhone mobile Apple Notes UI on mobile viewport (< 650px)', (tester) async {
    // iPhone 14 Pro portrait viewport (393 x 852)
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(const MaterialApp(home: ForAiMacNotesScreen()));
    await tester.pumpAndSettle();

    // Verify Mobile Apple Notes Header and Blue Cloud chip
    expect(find.text('메모'), findsOneWidget);
    expect(find.textContaining('Blue Cloud: delight0517'), findsOneWidget);
    expect(find.text('아이폰 메모 테스트'), findsOneWidget);
    expect(find.byIcon(Icons.edit_note_rounded), findsOneWidget);

    // Tap note to open mobile editor
    await tester.tap(find.text('아이폰 메모 테스트'));
    await tester.pumpAndSettle();

    // Verify Editor View
    expect(find.byIcon(Icons.auto_awesome), findsOneWidget); // AI 스마트 정돈
    expect(find.byIcon(Icons.camera_alt_outlined), findsOneWidget); // 사진 첨부
    expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsOneWidget); // 뒤로가기

    // A rightward drag starting at the screen edge returns to the note list.
    await tester.dragFrom(const Offset(2, 400), const Offset(120, 0));
    await tester.pumpAndSettle();

    expect(find.text('메모'), findsOneWidget);
    expect(find.byIcon(Icons.edit_note_rounded), findsOneWidget);
  });

  testWidgets('swipe delete and editor delete require confirmation', (tester) async {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    SharedPreferences.setMockInitialValues({
      'for_ai_multi_notes_v1':
          '[{"id":"n1","title":"첫 번째 메모","body":"내용 1","createdAt":"2026-11-20T12:00:00.000","updatedAt":"2026-11-20T12:00:00.000","imagePaths":[]},'
          '{"id":"n2","title":"두 번째 메모","body":"내용 2","createdAt":"2026-11-20T12:01:00.000","updatedAt":"2026-11-20T12:01:00.000","imagePaths":[]}]',
    });

    await tester.pumpWidget(const MaterialApp(home: ForAiMacNotesScreen()));
    await tester.pumpAndSettle();

    // 1. Swipe to delete first note -> cancel
    await tester.drag(find.text('첫 번째 메모'), const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(find.text('메모 삭제'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(find.text('첫 번째 메모'), findsOneWidget);

    // 2. Swipe to delete first note -> confirm
    await tester.drag(find.text('첫 번째 메모'), const Offset(-300, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('삭제'));
    await tester.pumpAndSettle();
    expect(find.text('첫 번째 메모'), findsNothing);
    expect(find.text('두 번째 메모'), findsOneWidget);

    // 3. Swipe to delete last remaining note -> confirm clears without crash
    await tester.drag(find.text('두 번째 메모'), const Offset(-300, 0));
    await tester.pumpAndSettle();
    expect(find.textContaining('마지막 메모의 내용을 초기화하시겠습니까?'), findsOneWidget);
    await tester.tap(find.text('삭제'));
    await tester.pumpAndSettle();
    expect(find.text('새로운 메모'), findsOneWidget);

    // 4. Open editor, tap delete -> cancel stays in editor
    await tester.tap(find.text('새로운 메모'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    expect(find.text('메모 삭제'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsOneWidget);
  });

  testWidgets('multi-select mode deletes multiple selected notes after confirmation', (tester) async {
    tester.view.physicalSize = const Size(393, 852);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    SharedPreferences.setMockInitialValues({
      'for_ai_multi_notes_v1':
          '[{"id":"n1","title":"메모 하나","body":"내용 1","createdAt":"2026-11-20T12:00:00.000","updatedAt":"2026-11-20T12:00:00.000","imagePaths":[]},'
          '{"id":"n2","title":"메모 둘","body":"내용 2","createdAt":"2026-11-20T12:01:00.000","updatedAt":"2026-11-20T12:01:00.000","imagePaths":[]},'
          '{"id":"n3","title":"메모 셋","body":"내용 3","createdAt":"2026-11-20T12:02:00.000","updatedAt":"2026-11-20T12:02:00.000","imagePaths":[]}]',
    });

    await tester.pumpWidget(const MaterialApp(home: ForAiMacNotesScreen()));
    await tester.pumpAndSettle();

    // Enter multi-select mode
    await tester.tap(find.text('선택'));
    await tester.pumpAndSettle();
    expect(find.text('0개 선택됨'), findsAtLeastNWidgets(1));

    // Select two notes
    await tester.tap(find.text('메모 하나'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('메모 둘'));
    await tester.pumpAndSettle();
    expect(find.text('2개 선택됨'), findsAtLeastNWidgets(1));
    expect(find.text('삭제 (2)'), findsOneWidget);

    // Tap bulk delete -> confirm
    await tester.tap(find.text('삭제 (2)'));
    await tester.pumpAndSettle();
    expect(find.text('선택한 2개의 메모를 삭제하시겠습니까?'), findsOneWidget);
    await tester.tap(find.text('삭제'));
    await tester.pumpAndSettle();

    expect(find.text('메모 하나'), findsNothing);
    expect(find.text('메모 둘'), findsNothing);
    expect(find.text('메모 셋'), findsOneWidget);
  });

  testWidgets('voice notes require confirmation before deleting a note', (tester) async {
    SharedPreferences.setMockInitialValues({
      forAiVoiceNotesKey:
          '[{"id":"v1","text":"음성 메모 테스트","createdAt":"2026-11-20T12:00:00.000","status":"raw"}]',
    });

    var changedCount = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ForAiVoiceNotes(
              onUseNote: (_) {},
              onNotesChanged: () => changedCount++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('음성 메모 테스트'), findsOneWidget);

    // Open popup menu and tap delete -> cancel keeps note
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('노트 삭제'));
    await tester.pumpAndSettle();
    expect(find.text('노트 삭제'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(find.text('음성 메모 테스트'), findsOneWidget);
    expect(changedCount, 0);

    // Open popup menu and tap delete -> confirm removes note
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('노트 삭제'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('삭제'));
    await tester.pumpAndSettle();
    expect(find.text('음성 메모 테스트'), findsNothing);
    expect(changedCount, 1);
  });

  testWidgets(
    'iOS mobile editor keeps inline photos in their blocks and lets user write below each photo',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({
        'for_ai_multi_notes_v1':
            '[{"id":"ios-inline-1","title":"인라인 사진 테스트","body":"<!-- for_ai_block:b1 -->\\n첫 문단\\n![사진](p1.png)\\n![사진](p2.png)\\n\\n<!-- for_ai_block:b2 -->\\n마지막 문단","createdAt":"2026-11-20T12:00:00.000","updatedAt":"2026-11-20T12:00:00.000","imagePaths":["/tmp/p1.png","/tmp/p2.png"]}]',
      });

      await tester.pumpWidget(const MaterialApp(home: ForAiMacNotesScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('인라인 사진 테스트'));
      await tester.pumpAndSettle();

      // Inline block photos are not duplicated into a single bottom gallery pile.
      expect(find.text('📷 첨부된 사진'), findsNothing);
      expect(find.text('📷 미배치 첨부 사진'), findsNothing);
      expect(find.text('Request #1'), findsOneWidget);
      expect(find.text('Request #2'), findsOneWidget);

      // Split below the first photo so a dedicated editable block appears right under it.
      final splitButtons = find.byTooltip('이 사진 아래에 글 이어쓰기');
      expect(splitButtons, findsNWidgets(2));
      await tester.tap(splitButtons.first);
      await tester.pumpAndSettle();

      expect(find.text('Request #3'), findsOneWidget);
    },
  );

  testWidgets(
    'iOS mobile editor supports long-press dragging an attached photo onto a chosen text line',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({
        'for_ai_multi_notes_v1':
            '[{"id":"ios-drag-1","title":"사진 줄 이동 테스트","body":"<!-- for_ai_block:b1 -->\\n첫째 줄\\n둘째 줄\\n![사진](drag1.png)","createdAt":"2026-11-20T12:00:00.000","updatedAt":"2026-11-20T12:00:00.000","imagePaths":["/tmp/drag1.png"]}]',
      });

      await tester.pumpWidget(const MaterialApp(home: ForAiMacNotesScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('사진 줄 이동 테스트'));
      await tester.pumpAndSettle();

      final photoFinder = find.byKey(
        const ValueKey<String>('for-ai-block-image:0:0:drag1.png'),
      );
      expect(photoFinder, findsOneWidget);

      final startLocation = tester.getCenter(photoFinder);
      final gesture = await tester.startGesture(startLocation);
      // Hold past kLongPressTimeout so LongPressDraggable enters active drag mode.
      await tester.pump(const Duration(milliseconds: 650));

      final lineDropFinder = find.text('줄 1 아래로 드롭');
      expect(lineDropFinder, findsOneWidget);

      final dropLocation = tester.getCenter(lineDropFinder);
      await gesture.moveTo(dropLocation);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      // Splitting at line 1 moves "둘째 줄" into Request #2 below the dragged photo.
      expect(find.text('Request #1'), findsOneWidget);
      expect(find.text('Request #2'), findsOneWidget);
      expect(find.text('첫째 줄'), findsOneWidget);
      expect(find.text('둘째 줄'), findsOneWidget);
    },
  );

  testWidgets(
    'iOS mobile editor supports left-edge back swipe across AppBar and horizontal gallery without hijacking mid-screen drags',
    (tester) async {
      tester.view.physicalSize = const Size(393, 852);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      SharedPreferences.setMockInitialValues({
        'for_ai_multi_notes_v1':
            '[{"id":"ios-edge-1","title":"에지 스와이프 테스트","body":"본문 텍스트","createdAt":"2026-11-20T12:00:00.000","updatedAt":"2026-11-20T12:00:00.000","imagePaths":["/tmp/e1.png","/tmp/e2.png"]}]',
      });

      await tester.pumpWidget(const MaterialApp(home: ForAiMacNotesScreen()));
      await tester.pumpAndSettle();

      // Open editor
      await tester.tap(find.text('에지 스와이프 테스트'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey<String>('for-ai-mobile-edge-back-zone')),
        findsOneWidget,
      );

      // 1. Mid-screen rightward drag stays inside the editor.
      await tester.dragFrom(const Offset(80, 400), const Offset(150, 0));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsOneWidget);

      // 2. Left-edge swipe inside the AppBar height exits back to the list.
      await tester.dragFrom(const Offset(4, 24), const Offset(120, 0));
      await tester.pumpAndSettle();
      expect(find.text('에지 스와이프 테스트'), findsOneWidget);
      expect(find.byIcon(Icons.edit_note_rounded), findsOneWidget);

      // Re-open editor and verify edge swipe wins even over horizontal gallery area.
      await tester.tap(find.text('에지 스와이프 테스트'));
      await tester.pumpAndSettle();
      final galleryFinder = find.byKey(
        const ValueKey<String>('for-ai-image:/tmp/e1.png'),
      );
      expect(galleryFinder, findsOneWidget);
      final galleryY = tester.getCenter(galleryFinder).dy;
      await tester.dragFrom(Offset(4, galleryY), const Offset(120, 0));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.edit_note_rounded), findsOneWidget);

      // Re-open editor and verify tapping the AppBar leading button at x=10 still works.
      await tester.tap(find.text('에지 스와이프 테스트'));
      await tester.pumpAndSettle();
      await tester.tapAt(const Offset(10, 24));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.edit_note_rounded), findsOneWidget);
    },
  );
}
